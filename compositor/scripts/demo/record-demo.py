#!/usr/bin/env python3
"""Record the Aqueous feature demo GIF.

Runs a private headless Aqueous session with a scripted desktop (animated
terminals, a Cairo game and media client, wallpaper), drives layouts, effects,
workspaces, Game Mode, rules, pinboard, overview, and live accessibility
reloads, captures frames with grim, and encodes an optimized GIF.

Requirements: built aqueous/aqueousctl, ghostty, wlrctl, grim, wayland-scanner,
a C compiler, cairo, wayland-client, Python 3 with Pillow, ffmpeg, and the
Inter font family. gifsicle is optional; when available (or supplied with
--gifsicle) it runs -O3 --lossy optimization to shrink the GIF.

Usage:
    python3 compositor/scripts/demo/record-demo.py
    python3 compositor/scripts/demo/record-demo.py --output docs/aqueous-demo.gif --width 1024
"""

from __future__ import annotations

import argparse
import bisect
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[3]
DEMO_DIR = Path(__file__).resolve().parent

# ---------------------------------------------------------------------------
# Timeline: single source of truth for actions, captions, and workspace HUD.
# ---------------------------------------------------------------------------

INTRO_START = 0.0
INTRO_END = 2.4

# (start, end, section label, title, subtitle, key hint)
CAPTIONS = [
    (2.4, 3.4, "LAYOUTS · 1 / 10", "Tile", "Master + stack tiling · animated placement", "Super+T"),
    (3.4, 4.4, "LAYOUTS · 2 / 10", "Grid", "Balanced rows and columns", "Super+G"),
    (4.4, 5.4, "LAYOUTS · 3 / 10", "Rows", "Horizontal rows across the workspace", None),
    (5.4, 6.4, "LAYOUTS · 4 / 10", "Dwindle", "Recursive alternating splits", None),
    (6.4, 7.4, "LAYOUTS · 5 / 10", "Reverse dwindle", "Mirrored recursive splits", None),
    (7.4, 8.4, "LAYOUTS · 6 / 10", "Monocle", "One window fills the usable area", "Super+M"),
    (8.4, 10.8, "LAYOUTS · 7 / 10", "Scrolling", "Viewport pans while clients keep their size", "Super+← / →"),
    (10.8, 11.8, "LAYOUTS · 8 / 10", "Float", "Stacking layout with remembered geometry", None),
    (11.8, 14.4, "LAYOUTS · 9 / 10", "Composable", "Up to four independent layout regions", "Super+Alt+C"),
    (14.4, 17.8, "EFFECTS", "Rounded corners · blur · opacity", "Vulkan effects with focus-aware opacity", "wm.toml"),
    (17.8, 18.7, "MOTION", "Workspace slides", "Compositor-owned transition · no client geometry churn", "Super+1…4"),
    (18.7, 21.4, "LAYOUTS · 10 / 10", "Game Mode", "Anchor the game; tile companions around it", "Super+Alt+V"),
    (21.4, 24.6, "PINBOARD", "Pin a window anywhere", "Summon one pinned window above any workspace", "Super+F1"),
    (24.6, 27.55, "OVERVIEW", "Workspace overview", "Frozen thumbnails · Tab, arrows, Enter to select", "Super+W"),
    (27.55, 29.65, "RULES", "Rules & floating layers", "Per-app placement · opacity · backdrop blur", "rules.toml"),
    (29.65, 30.95, "STATE", "Fullscreen", "One keybinding toggles fullscreen state", "Super+Shift+F"),
    (30.95, 32.15, "ACCESSIBILITY", "Colorblind filters, live", "Tritanopia daltonization applied on reload", "Super+R"),
    (32.15, 33.45, "ACCESSIBILITY", "Colorblind filters, live", "Monochrome desaturates the entire display", "Super+R"),
    (33.45, 35.9, "ACCESSIBILITY", "Colorblind filters, live", "Back to standard color — no compositor restart", "Super+R"),
]

OUTRO_START = 35.9
OUTRO_END = 38.7
DURATION = OUTRO_END

# (time, active workspace number)
WORKSPACE_TIMELINE = [
    (0.0, 1),
    (18.0, 2),
    (27.55, 3),
]

# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

STOP = False


def find_inter_font() -> Path | None:
    for candidate in (
        "/usr/share/fonts/inter/Inter.ttc",
        "/usr/share/fonts/TTF/Inter.ttc",
        "/usr/share/fonts/opentype/inter/Inter.ttc",
        "/usr/share/fonts/inter/InterVariable.ttf",
    ):
        path = Path(candidate)
        if path.exists():
            return path
    return None


class FontBook:
    """Loads Inter weights by TTC index with a DejaVu fallback."""

    def __init__(self):
        self.inter = find_inter_font()
        self.cache: dict[tuple[str, int], ImageFont.FreeTypeFont] = {}
        self.fallback_bold = Path("/usr/share/fonts/TTF/DejaVuSans-Bold.ttf")
        self.fallback_regular = Path("/usr/share/fonts/TTF/DejaVuSans.ttf")

    def get(self, weight: str, size: float) -> ImageFont.FreeTypeFont:
        px = max(6, int(round(size)))
        key = (weight, px)
        if key in self.cache:
            return self.cache[key]
        indexes = {
            "regular": 0,
            "medium": 10,
            "semibold": 12,
            "bold": 14,
            "extrabold": 16,
        }
        font = None
        if self.inter:
            try:
                if self.inter.suffix.lower() == ".ttc":
                    font = ImageFont.truetype(str(self.inter), px, index=indexes[weight])
                else:
                    # Variable font; Pillow renders the default instance. Use
                    # the DejaVu fallback for heavier weights instead.
                    if weight in ("regular", "medium"):
                        font = ImageFont.truetype(str(self.inter), px)
            except OSError:
                font = None
        if font is None:
            path = self.fallback_bold if weight in ("semibold", "bold", "extrabold") else self.fallback_regular
            font = ImageFont.truetype(str(path), px)
        self.cache[key] = font
        return font


def smoothstep(x: float) -> float:
    x = max(0.0, min(1.0, x))
    return x * x * (3.0 - 2.0 * x)


def fade_alpha(image: Image.Image, factor: float) -> Image.Image:
    factor = max(0.0, min(1.0, factor))
    if factor >= 0.999:
        return image
    alpha = image.getchannel("A").point(lambda value: int(value * factor))
    faded = image.copy()
    faded.putalpha(alpha)
    return faded


def lerp_color(a: tuple[int, int, int], b: tuple[int, int, int], t: float) -> tuple[int, int, int]:
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


GRADIENT_STOPS = [
    (0.0, (0x67, 0xE8, 0xF9)),
    (0.5, (0xA7, 0x8B, 0xFA)),
    (1.0, (0xF4, 0x72, 0xB6)),
]


def gradient_color(t: float) -> tuple[int, int, int]:
    t = max(0.0, min(1.0, t))
    for index in range(len(GRADIENT_STOPS) - 1):
        start_t, start_color = GRADIENT_STOPS[index]
        end_t, end_color = GRADIENT_STOPS[index + 1]
        if t <= end_t:
            local = (t - start_t) / max(1e-6, end_t - start_t)
            return lerp_color(start_color, end_color, local)
    return GRADIENT_STOPS[-1][1]


def draw_tracked(draw: ImageDraw.ImageDraw, x: float, y: float, text: str,
                 font: ImageFont.FreeTypeFont, fill, tracking: float) -> float:
    cursor = x
    for char in text:
        draw.text((cursor, y), char, font=font, fill=fill)
        cursor += draw.textlength(char, font=font) + tracking
    return cursor - tracking - x


def tracked_width(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont,
                  tracking: float) -> float:
    if not text:
        return 0.0
    return sum(draw.textlength(char, font=font) for char in text) + tracking * (len(text) - 1)


def gradient_text(text: str, font: ImageFont.FreeTypeFont, pad: int = 4) -> Image.Image:
    probe = ImageDraw.Draw(Image.new("L", (1, 1)))
    bbox = probe.textbbox((0, 0), text, font=font)
    width = max(1, bbox[2] - bbox[0] + pad * 2)
    height = max(1, bbox[3] - bbox[1] + pad * 2)
    mask = Image.new("L", (width, height), 0)
    ImageDraw.Draw(mask).text((pad - bbox[0], pad - bbox[1]), text, font=font, fill=255)
    row = Image.new("RGB", (width, 1))
    pixels = row.load()
    for x in range(width):
        pixels[x, 0] = gradient_color(x / max(1, width - 1))
    gradient = row.resize((width, height))
    result = gradient.convert("RGBA")
    result.putalpha(mask)
    return result


def paste_centered_text(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont,
                        fill, center_x: float, top_y: float):
    bbox = draw.textbbox((0, 0), text, font=font)
    x = center_x - (bbox[2] - bbox[0]) / 2 - bbox[0]
    draw.text((x, top_y - bbox[1]), text, font=font, fill=fill)


# ---------------------------------------------------------------------------
# Overlay rendering (captions, intro, outro)
# ---------------------------------------------------------------------------

class Overlay:
    def __init__(self, width: int, height: int):
        self.width = width
        self.height = height
        self.scale = width / 1280.0
        self.bar_height = int(round(80 * self.scale))
        self.fonts = FontBook()
        self._bar_cache: dict[tuple[int, int], Image.Image] = {}
        self._intro = self._build_intro()
        self._outro = self._build_outro()

    # -- scaled helpers -----------------------------------------------------
    def s(self, value: float) -> float:
        return value * self.scale

    def font(self, weight: str, design_px: float) -> ImageFont.FreeTypeFont:
        return self.fonts.get(weight, design_px * self.scale)

    # -- caption bar --------------------------------------------------------
    def _caption_at(self, t: float):
        for index, segment in enumerate(CAPTIONS):
            if segment[0] <= t < segment[1]:
                return index, segment
        return None, None

    def _workspace_at(self, t: float) -> int:
        active = 1
        for start, number in WORKSPACE_TIMELINE:
            if t >= start:
                active = number
        return active

    def _bar_image(self, segment_index: int, segment, workspace: int) -> Image.Image:
        key = (segment_index, workspace)
        if key in self._bar_cache:
            return self._bar_cache[key]
        start, end, label, title, subtitle, key_hint = segment
        width, bar_height, s = self.width, self.bar_height, self.s
        image = Image.new("RGBA", (width, bar_height), (0, 0, 0, 0))
        draw = ImageDraw.Draw(image)
        draw.rectangle((0, 0, width, bar_height), fill=(7, 11, 22, 236))

        # Gradient hairline along the top edge of the bar.
        line_y = 0
        for x in range(width):
            r, g, b = gradient_color(x / max(1, width - 1))
            draw.point((x, line_y), fill=(r, g, b, 210))
            draw.point((x, line_y + 1), fill=(r, g, b, 70))

        left_x = s(28)
        row_y = s(10)
        label_font = self.font("semibold", 10.2)
        label_tracking = s(1.25)
        # Brand diamond + wordmark + section label
        diamond_font = self.font("bold", 10.5)
        draw.text((left_x, row_y - s(0.5)), "◆", font=diamond_font, fill=(34, 211, 238, 255))
        cursor = left_x + draw.textlength("◆", font=diamond_font) + s(9)
        cursor += draw_tracked(draw, cursor, row_y, "AQUEOUS", label_font,
                               (230, 238, 252, 235), label_tracking) + s(10)
        draw.text((cursor, row_y), "·", font=label_font, fill=(100, 116, 139, 255))
        cursor += draw.textlength("·", font=label_font) + s(10)
        draw_tracked(draw, cursor, row_y, label.upper(), label_font,
                     (103, 232, 249, 255), label_tracking)

        title_font = self.font("bold", 21.0)
        draw.text((left_x, s(26)), title, font=title_font, fill=(248, 250, 252, 255))
        subtitle_font = self.font("regular", 12.4)
        draw.text((left_x, s(54)), subtitle, font=subtitle_font, fill=(156, 173, 204, 255))

        # Right side: workspace pills
        right_x = width - s(28)
        pill_font = self.font("semibold", 10.2)
        pill_w, pill_h, pill_gap = s(23), s(18), s(5)
        count = 4
        total_w = count * pill_w + (count - 1) * pill_gap
        pill_y = s(11)
        label_right = right_x - total_w - s(10)
        ws_font = self.font("semibold", 8.4)
        ws_text = "WORKSPACE"
        ws_tracking = s(1.4)
        ws_width = tracked_width(draw, ws_text, ws_font, ws_tracking)
        draw_tracked(draw, label_right - ws_width, s(15.5), ws_text, ws_font,
                     (100, 116, 139, 255), ws_tracking)
        for index in range(count):
            number = index + 1
            x = right_x - total_w + index * (pill_w + pill_gap)
            active = number == workspace
            if active:
                draw.rounded_rectangle((x, pill_y, x + pill_w, pill_y + pill_h),
                                       radius=s(4.5), fill=(34, 211, 238, 255))
                text_color = (5, 15, 26, 255)
            else:
                draw.rounded_rectangle((x, pill_y, x + pill_w, pill_y + pill_h),
                                       radius=s(4.5), fill=(255, 255, 255, 16),
                                       outline=(148, 163, 184, 80), width=max(1, int(round(s(1)))))
                text_color = (203, 213, 225, 220)
            text = str(number)
            bbox = draw.textbbox((0, 0), text, font=pill_font)
            tx = x + (pill_w - (bbox[2] - bbox[0])) / 2 - bbox[0]
            ty = pill_y + (pill_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((tx, ty), text, font=pill_font, fill=text_color)

        # Right side, second row: key hint pill
        if key_hint:
            hint_font = self.font("medium", 11.0)
            padding_x = s(10)
            hint_h = s(22)
            text_w = draw.textlength(key_hint, font=hint_font)
            pill_width = text_w + padding_x * 2
            x0 = right_x - pill_width
            y0 = s(43)
            draw.rounded_rectangle((x0, y0, right_x, y0 + hint_h),
                                   radius=s(6), fill=(34, 211, 238, 26),
                                   outline=(34, 211, 238, 110), width=max(1, int(round(s(1)))))
            bbox = draw.textbbox((0, 0), key_hint, font=hint_font)
            ty = y0 + (hint_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((x0 + padding_x, ty), key_hint, font=hint_font, fill=(186, 230, 253, 255))

        self._bar_cache[key] = image
        return image

    # -- full-screen intro / outro -----------------------------------------
    def _veil(self, base_alpha: float, edge_alpha: float) -> Image.Image:
        import numpy as np
        width, height = self.width, self.height
        yy, xx = np.mgrid[0:height, 0:width].astype("float32")
        distance = np.sqrt(((xx - width / 2) / (width * 0.62)) ** 2
                           + ((yy - height / 2) / (height * 0.62)) ** 2)
        alpha = np.clip(base_alpha + (edge_alpha - base_alpha) * np.clip(distance, 0, 1), 0, 255)
        rgba = np.zeros((height, width, 4), dtype="uint8")
        rgba[..., 0] = 6
        rgba[..., 1] = 10
        rgba[..., 2] = 22
        rgba[..., 3] = alpha.astype("uint8")
        return Image.fromarray(rgba, "RGBA")

    def _build_intro(self) -> Image.Image:
        s = self.s
        image = self._veil(150, 235)
        draw = ImageDraw.Draw(image)
        cx = self.width / 2

        label_font = self.font("semibold", 12.0)
        label = "WAYLAND COMPOSITOR  ·  ZIG"
        tracking = s(2.6)
        width = tracked_width(draw, label, label_font, tracking)
        draw_tracked(draw, cx - width / 2, s(216), label, label_font,
                     (103, 232, 249, 235), tracking)

        title_font = self.font("extrabold", 112.0)
        title = gradient_text("AQUEOUS", title_font, pad=max(2, int(s(4))))
        image.alpha_composite(title, (int(cx - title.width / 2), int(s(246))))

        # Accent line
        line_w = int(s(260))
        line_h = max(2, int(s(3)))
        line = Image.new("RGBA", (line_w, line_h), (0, 0, 0, 0))
        ldraw = ImageDraw.Draw(line)
        for x in range(line_w):
            r, g, b = gradient_color(x / max(1, line_w - 1))
            ldraw.line((x, 0, x, line_h), fill=(r, g, b, 220))
        image.alpha_composite(line, (int(cx - line_w / 2), int(s(400))))

        tagline_font = self.font("regular", 20.5)
        paste_centered_text(draw, "Layouts, motion, effects, and policy in one Zig process.",
                            tagline_font, (226, 234, 248, 245), cx, s(430))

        # Feature pills
        pill_font = self.font("medium", 12.0)
        pill_texts = ["10 in-process layouts", "Vulkan blur & rounding",
                      "Workspace overview", "Live TOML config"]
        gap = s(10)
        pad_x, pad_y = s(14), s(7)
        widths = [draw.textlength(text, font=pill_font) + pad_x * 2 for text in pill_texts]
        total = sum(widths) + gap * (len(pill_texts) - 1)
        x = cx - total / 2
        y = s(495)
        pill_h = s(28)
        for text, pill_w in zip(pill_texts, widths):
            draw.rounded_rectangle((x, y, x + pill_w, y + pill_h), radius=s(14),
                                   fill=(255, 255, 255, 18),
                                   outline=(148, 163, 184, 90), width=max(1, int(round(s(1)))))
            bbox = draw.textbbox((0, 0), text, font=pill_font)
            tx = x + (pill_w - (bbox[2] - bbox[0])) / 2 - bbox[0]
            ty = y + (pill_h - (bbox[3] - bbox[1])) / 2 - bbox[1]
            draw.text((tx, ty), text, font=pill_font, fill=(226, 234, 248, 235))
            x += pill_w + gap

        footer_font = self.font("regular", 11.8)
        paste_centered_text(draw, "github.com/Seafoam-Labs/Aqueous", footer_font,
                            (124, 138, 165, 220), cx, s(664))
        return image

    def _build_outro(self) -> Image.Image:
        s = self.s
        image = self._veil(175, 238)
        draw = ImageDraw.Draw(image)
        cx = self.width / 2

        title_font = self.font("extrabold", 78.0)
        title = gradient_text("AQUEOUS", title_font, pad=max(2, int(s(4))))
        image.alpha_composite(title, (int(cx - title.width / 2), int(s(128))))

        line_w = int(s(200))
        line_h = max(2, int(s(3)))
        line = Image.new("RGBA", (line_w, line_h), (0, 0, 0, 0))
        ldraw = ImageDraw.Draw(line)
        for x in range(line_w):
            r, g, b = gradient_color(x / max(1, line_w - 1))
            ldraw.line((x, 0, x, line_h), fill=(r, g, b, 220))
        image.alpha_composite(line, (int(cx - line_w / 2), int(s(238))))

        tagline_font = self.font("regular", 17.5)
        paste_centered_text(draw, "One small, predictable system for the whole desktop.",
                            tagline_font, (226, 234, 248, 240), cx, s(262))

        left_items = [
            "Ten in-process layouts",
            "Compositor-owned motion",
            "Vulkan blur, rounding & opacity",
            "Workspace overview & pinboard",
            "Game Mode & composable regions",
        ]
        right_items = [
            "Typed TOML rules · hot reload",
            "Colorblind accessibility filters",
            "Multi-monitor & virtual outputs",
            "Wayland-native · practical XWayland",
            "aqueousctl inspection & shell IPC",
        ]
        item_font = self.font("medium", 14.0)
        row_h = s(36)
        check_font = self.font("bold", 13.0)
        columns = [s(322), s(694)]
        top = s(336)
        for column_x, items in zip(columns, (left_items, right_items)):
            y = top
            for text in items:
                # Accent check badge
                radius = s(8)
                draw.ellipse((column_x - radius, y + s(2) - radius + s(5),
                              column_x + radius, y + s(2) + radius + s(5)),
                             fill=(34, 211, 238, 36), outline=(34, 211, 238, 150),
                             width=max(1, int(round(s(1)))))
                draw.text((column_x - s(4.5), y - s(2)), "✓", font=check_font,
                          fill=(103, 232, 249, 255))
                draw.text((column_x + s(20), y), text, font=item_font,
                          fill=(222, 231, 246, 240))
                y += row_h

        footer_font = self.font("regular", 12.5)
        paste_centered_text(draw, "github.com/Seafoam-Labs/Aqueous", footer_font,
                            (134, 148, 176, 235), cx, s(654))
        return image

    # -- per-frame compositing ---------------------------------------------
    def apply(self, frame: Image.Image, t: float) -> Image.Image:
        base = frame.convert("RGBA")
        if t < INTRO_END:
            if t < 0.25:
                factor = smoothstep(t / 0.25)
            elif t > INTRO_END - 0.3:
                factor = 1.0 - smoothstep((t - (INTRO_END - 0.3)) / 0.3)
            else:
                factor = 1.0
            if t < 0.02 and factor == 0:
                return base.convert("RGB")
            return Image.alpha_composite(base, fade_alpha(self._intro, factor)).convert("RGB")
        if t >= OUTRO_START:
            if t < OUTRO_START + 0.25:
                factor = smoothstep((t - OUTRO_START) / 0.25)
            elif t > OUTRO_END - 0.2:
                factor = 1.0 - smoothstep((t - (OUTRO_END - 0.2)) / 0.2)
            else:
                factor = 1.0
            return Image.alpha_composite(base, fade_alpha(self._outro, factor)).convert("RGB")
        segment_index, segment = self._caption_at(t)
        if segment is not None:
            workspace = self._workspace_at(t)
            bar = self._bar_image(segment_index, segment, workspace)
            base.paste(bar, (0, self.height - self.bar_height), bar)
        return base.convert("RGB")


# ---------------------------------------------------------------------------
# Session control
# ---------------------------------------------------------------------------

def which_or_die(name: str) -> str:
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"record-demo: required tool not found: {name}")
    return path


class Scene:
    def __init__(self, work: Path, compositor: Path, ctl: Path):
        self.work = work
        self.runtime = work / "runtime"
        self.runtime.mkdir(mode=0o700, parents=True, exist_ok=True)
        (work / "config").mkdir(parents=True, exist_ok=True)
        (work / "home").mkdir(parents=True, exist_ok=True)
        self.compositor = compositor
        self.ctl_bin = ctl
        self.processes: list[tuple[str, subprocess.Popen, object]] = []

        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("AQUEOUS_", "WLR_", "DMS_"))
               and k not in ("WAYLAND_DISPLAY", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "LD_PRELOAD")}
        env.update(
            XDG_RUNTIME_DIR=str(self.runtime),
            XDG_CONFIG_HOME=str(work / "config"),
            XDG_CACHE_HOME=str(work / "cache"),
            XDG_STATE_HOME=str(work / "state"),
            HOME=str(work / "home"),
            WLR_BACKENDS="headless",
            WLR_HEADLESS_OUTPUTS="1",
            WLR_RENDERER="vulkan",
            PATH=f"{compositor.parent}:{os.environ.get('PATH', '')}",
        )
        lib_dir = ROOT / "lib" / "aqueous"
        if lib_dir.exists():
            env["LD_LIBRARY_PATH"] = f"{lib_dir}:{os.environ.get('LD_LIBRARY_PATH', '')}".rstrip(":")
        self.env = env

        # Copy the demo config into the work tree so reloads never touch the repo.
        self.config_paths = {}
        for name in ("wm", "layout", "rules"):
            source = DEMO_DIR / "config" / f"{name}.toml"
            target = work / "config" / f"{name}.toml"
            shutil.copyfile(source, target)
            self.config_paths[name] = target
        self.base_wm_text = (DEMO_DIR / "config" / "wm.toml").read_text()
        self.env.update(
            AQUEOUS_CONFIG=str(self.config_paths["wm"]),
            AQUEOUS_LAYOUT=str(self.config_paths["layout"]),
            AQUEOUS_RULES=str(self.config_paths["rules"]),
        )
        self.logs = []

    def launch(self, name: str, argv: list):
        log = open(self.work / f"{name}.log", "w")
        self.logs.append(log)
        proc = subprocess.Popen([str(a) for a in argv], env=self.env, stdout=log,
                                stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
        self.processes.append((name, proc, log))
        return proc

    def run(self, argv: list, timeout: float = 15.0, check: bool = False):
        return subprocess.run([str(a) for a in argv], env=self.env, text=True,
                              capture_output=True, timeout=timeout, check=check,
                              stdin=subprocess.DEVNULL)

    def ctl(self, *args, check: bool = False) -> str:
        result = self.run([self.ctl_bin, *args], check=False)
        if check and result.returncode != 0:
            raise RuntimeError(f"aqueousctl {' '.join(args)} failed: {result.stderr.strip()}")
        return result.stdout.strip()

    def ctl_json(self, *args):
        text = self.ctl(*args, check=True)
        return json.loads(text) if text else None

    def wlr(self, keys: str, modifiers: str | None = None):
        argv = ["wlrctl", "keyboard", "type", keys]
        if modifiers:
            argv += ["modifiers", modifiers]
        self.run(argv, check=False)

    def windows(self) -> list:
        return self.ctl_json("windows", "--json")

    def window_id(self, title: str) -> str:
        for window in self.windows():
            if window.get("title") == title:
                return window["id"]
        raise RuntimeError(f"no window titled {title!r}")

    def activate(self, title: str):
        self.ctl("window", "activate", "--id", self.window_id(title), "--json", check=True)

    def set_layout(self, name: str, output: str = "HEADLESS-1"):
        self.ctl("layout", "--output", output, "--set", name, "--json", check=True)

    def set_filter(self, mode: str):
        text = re.sub(r'(?m)^color_filter\s*=\s*"[^"]*"',
                      f'color_filter = "{mode}"', self.base_wm_text)
        self.config_paths["wm"].write_text(text)

    def stop(self):
        for _name, proc, _log in self.processes:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        deadline = time.monotonic() + 3.0
        for name, proc, _log in self.processes:
            remaining = max(0.0, deadline - time.monotonic())
            try:
                proc.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    pass
        for log in self.logs:
            try:
                log.close()
            except OSError:
                pass
        self.processes.clear()


class FrameRecorder(threading.Thread):
    def __init__(self, scene: Scene, frames_dir: Path, fps: float):
        super().__init__(daemon=True)
        self.scene = scene
        self.frames_dir = frames_dir
        self.fps = fps
        self.t0: float | None = None
        self.frames: list[tuple[int, Path, float]] = []
        self.stop_event = threading.Event()
        self.error: Exception | None = None
        self.end_t = 0.0

    def run(self):
        self.t0 = time.monotonic()
        interval = 1.0 / self.fps
        next_at = self.t0
        index = 0
        while not self.stop_event.is_set():
            now = time.monotonic()
            if now < next_at:
                self.stop_event.wait(min(0.004, next_at - now))
                continue
            if self.stop_event.is_set():
                break
            path = self.frames_dir / f"{index:05d}.png"
            start = time.monotonic()
            try:
                subprocess.run(["grim", "-l", "0", str(path)], env=self.scene.env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                               timeout=5.0, check=True, stdin=subprocess.DEVNULL)
            except Exception as error:  # noqa: BLE001 - surfaced to main thread
                self.error = error
                break
            middle = (start + time.monotonic()) / 2.0
            self.frames.append((index, path, middle - self.t0))
            index += 1
            next_at += interval
            if time.monotonic() - next_at > interval:
                next_at = time.monotonic() + interval
        self.end_t = time.monotonic() - self.t0


# ---------------------------------------------------------------------------
# Build / launch
# ---------------------------------------------------------------------------

def compile_demo_client(work: Path, scene_env: dict) -> Path:
    proto = work / "proto"
    proto.mkdir(exist_ok=True)
    pkgdatadir = subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"],
        text=True).strip()
    xdg_xml = Path(pkgdatadir) / "stable/xdg-shell/xdg-shell.xml"
    layer_xml = ROOT / "compositor/protocol/upstream/wlr-layer-shell-unstable-v1.xml"
    if not layer_xml.exists():
        raise SystemExit(f"record-demo: missing layer-shell protocol: {layer_xml}")

    def scan(xml: Path, stem: str):
        subprocess.run(["wayland-scanner", "client-header", str(xml),
                        str(proto / f"{stem}-client-protocol.h")], check=True)
        subprocess.run(["wayland-scanner", "private-code", str(xml),
                        str(proto / f"{stem}-protocol.c")], check=True)

    scan(xdg_xml, "xdg-shell")
    scan(layer_xml, "wlr-layer-shell")

    flags = subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "wayland-client", "cairo"],
        text=True).split()
    target = work / "demo-client"
    subprocess.run([
        "cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
        f"-I{proto}", str(DEMO_DIR / "demo-client.c"),
        str(proto / "xdg-shell-protocol.c"),
        str(proto / "wlr-layer-shell-protocol.c"),
        *flags, "-lm", "-o", str(target),
    ], check=True)
    return target


def launch_scene(scene: Scene, demo_client: Path, wallpaper: Path | None = None) -> None:
    scene.launch("compositor", [
        scene.compositor, "-no-xwayland", "-log-level", "info", "-c", "true",
    ])
    socket = None
    deadline = time.monotonic() + 25.0
    compositor_proc = scene.processes[0][1]
    while time.monotonic() < deadline:
        if compositor_proc.poll() is not None:
            log_path = scene.work / "compositor.log"
            tail = log_path.read_text()[-4000:] if log_path.exists() else ""
            raise RuntimeError(f"compositor exited during startup\n{tail}")
        socket = next((p for p in scene.runtime.glob("wayland-*") if p.is_socket()), None)
        if socket:
            break
        time.sleep(0.05)
    if socket is None:
        raise RuntimeError("compositor did not create a Wayland socket")
    scene.env["WAYLAND_DISPLAY"] = socket.name

    background = [demo_client, "background"]
    if wallpaper is not None:
        background.append(str(wallpaper))
    scene.launch("background", background)
    time.sleep(0.25)

    conf = DEMO_DIR / "ghostty-demo.conf"
    term_dir = DEMO_DIR / "term"

    def ghostty(name: str, script: str):
        scene.launch(f"term-{name}", [
            "ghostty",
            f"--config-file={conf}",
            "--config-default-files=false",
            "--gtk-single-instance=false",
            "--window-decoration=false",
            f"--class=aqueous.demo.{name}",
            f"--title={name}",
            "-e", "python3", str(term_dir / script),
        ])

    for name, script in (
        ("monitor", "term_monitor.py"),
        ("info", "term_info.py"),
        ("code", "term_code.py"),
        ("logs", "term_logs.py"),
    ):
        ghostty(name, script)

    scene.launch("game", [demo_client, "game"])
    for name, script in (
        ("left1", "term_monitor.py"),
        ("left2", "term_code.py"),
        ("right1", "term_logs.py"),
        ("right2", "term_info.py"),
    ):
        ghostty(name, script)

    scene.launch("media", [demo_client, "media"])
    ghostty("shell", "term_shell.py")

    expected = {"monitor", "info", "code", "logs", "left1", "left2",
                "right1", "right2", "shell", "Stardrift", "Now Playing"}
    deadline = time.monotonic() + 35.0
    while time.monotonic() < deadline:
        try:
            titles = {window.get("title") for window in scene.windows()}
        except Exception:
            titles = set()
        if expected <= titles:
            break
        time.sleep(0.1)
    else:
        raise RuntimeError(f"windows did not map in time: {sorted(expected - titles)}")

    time.sleep(1.3)
    scene.set_layout("tile")
    time.sleep(0.5)


def at(scene: Scene, recorder: FrameRecorder, t: float):
    target = recorder.t0 + t
    while True:
        remaining = target - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(0.25, remaining))


def run_timeline(scene: Scene, recorder: FrameRecorder) -> None:
    at(scene, recorder, 3.4)
    scene.set_layout("grid")
    at(scene, recorder, 4.4)
    scene.set_layout("rows")
    at(scene, recorder, 5.4)
    scene.set_layout("dwindle")
    at(scene, recorder, 6.4)
    scene.set_layout("reverse-dwindle")
    at(scene, recorder, 7.4)
    scene.set_layout("monocle")
    at(scene, recorder, 8.4)
    scene.set_layout("scrolling")
    at(scene, recorder, 9.1)
    scene.wlr("l", "SUPER")
    at(scene, recorder, 9.75)
    scene.wlr("l", "SUPER")
    at(scene, recorder, 10.4)
    scene.wlr("h", "SUPER")
    at(scene, recorder, 10.8)
    scene.set_layout("float")
    at(scene, recorder, 11.8)
    scene.set_layout("composable")
    at(scene, recorder, 12.45)
    scene.activate("info")
    at(scene, recorder, 12.65)
    scene.wlr("2", "SUPER,ALT")
    at(scene, recorder, 13.1)
    scene.activate("logs")
    at(scene, recorder, 13.3)
    scene.wlr("3", "SUPER,ALT")
    # Effects showcase: floating translucent windows with changing focus.
    at(scene, recorder, 14.4)
    scene.set_layout("float")
    at(scene, recorder, 14.7)
    scene.activate("monitor")
    at(scene, recorder, 15.4)
    scene.activate("code")
    at(scene, recorder, 16.1)
    scene.activate("info")
    at(scene, recorder, 16.8)
    scene.activate("logs")
    # Pin monitor to the pinboard, then slide to the game workspace.
    at(scene, recorder, 17.85)
    scene.ctl("pinboard", "pin", "--id", scene.window_id("monitor"), "--json", check=True)
    at(scene, recorder, 18.0)
    scene.wlr("2", "SUPER")
    at(scene, recorder, 18.8)
    scene.activate("Stardrift")
    at(scene, recorder, 20.1)
    scene.activate("left1")
    at(scene, recorder, 20.7)
    scene.activate("Stardrift")
    # Summon the pinned monitor above Game Mode.
    at(scene, recorder, 21.5)
    scene.ctl("pinboard", "show", "--json", check=True)
    at(scene, recorder, 23.8)
    scene.ctl("pinboard", "hide", "--json", check=True)
    at(scene, recorder, 23.95)
    scene.ctl("pinboard", "unpin", "--json", check=True)
    # Overview on the five-window game workspace.
    at(scene, recorder, 24.6)
    scene.wlr("w", "SUPER")
    at(scene, recorder, 25.55)
    scene.wlr("\t")
    at(scene, recorder, 25.95)
    scene.wlr("\t")
    at(scene, recorder, 26.4)
    scene.wlr("\t")
    at(scene, recorder, 27.35)
    scene.wlr("\n")
    # Slide to the floating media workspace, fullscreen toggle, then filters.
    at(scene, recorder, 27.55)
    scene.wlr("3", "SUPER")
    at(scene, recorder, 28.4)
    scene.activate("shell")
    at(scene, recorder, 28.95)
    scene.activate("Now Playing")
    at(scene, recorder, 29.75)
    scene.wlr("f", "SUPER,SHIFT")
    at(scene, recorder, 30.45)
    scene.wlr("f", "SUPER,SHIFT")
    at(scene, recorder, 30.95)
    scene.set_filter("tritanopia")
    scene.wlr("r", "SUPER")
    at(scene, recorder, 32.15)
    scene.set_filter("monochrome")
    scene.wlr("r", "SUPER")
    at(scene, recorder, 33.45)
    scene.set_filter("off")
    scene.wlr("r", "SUPER")
    at(scene, recorder, DURATION)
    # Let the final frame capture catch up with the timeline end.
    time.sleep(0.12)


# ---------------------------------------------------------------------------
# Post-processing / encoding
# ---------------------------------------------------------------------------

def build_frame_index(recorder: FrameRecorder, fps: float, duration: float):
    stamps = [frame[2] for frame in recorder.frames]
    paths = [frame[1] for frame in recorder.frames]
    total = int(round(duration * fps))
    picks = []
    for index in range(total):
        target = index / fps
        position = bisect.bisect_left(stamps, target)
        if position <= 0:
            chosen = 0
        elif position >= len(stamps):
            chosen = len(stamps) - 1
        else:
            before = position - 1
            after = position
            chosen = after if (stamps[after] - target) < (target - stamps[before]) else before
        picks.append(paths[chosen])
    return picks


def render_processed_frames(recorder: FrameRecorder, overlay: Overlay, width: int,
                            height: int, fps: float, duration: float,
                            processed_dir: Path) -> list[Path]:
    processed_dir.mkdir(parents=True, exist_ok=True)
    picks = build_frame_index(recorder, fps, duration)
    outputs: list[Path] = []
    total = len(picks)
    for index, raw_path in enumerate(picks):
        t = index / fps
        with Image.open(raw_path) as raw:
            frame = raw.convert("RGB").resize((width, height), Image.Resampling.LANCZOS)
        frame = overlay.apply(frame, t)
        out_path = processed_dir / f"{index:05d}.png"
        frame.save(out_path, compress_level=4)
        outputs.append(out_path)
        if index % 90 == 0:
            print(f"  overlay frame {index + 1}/{total}", flush=True)
    return outputs


def encode_gif(frames_dir: Path, fps: float, output: Path, width: int, height: int,
               dither: str, bayer_scale: int, stats_mode: str, max_colors: int):
    output.parent.mkdir(parents=True, exist_ok=True)
    dither_expr = f"bayer:bayer_scale={bayer_scale}" if dither == "bayer" else dither
    palette_filter = (
        f"[0:v]split[a][b];"
        f"[a]palettegen=max_colors={max_colors}:stats_mode={stats_mode}:reserve_transparent=0[p];"
        f"[b][p]paletteuse=dither={dither_expr}:diff_mode=rectangle"
    )
    command = [
        "ffmpeg", "-y", "-loglevel", "error",
        "-framerate", f"{fps}", "-i", str(frames_dir / "%05d.png"),
        "-filter_complex", palette_filter,
        "-loop", "0", str(output),
    ]
    subprocess.run(command, check=True)
    return output


def optimize_gif(gifsicle: str, lossy: int, gif_path: Path):
    optimized = gif_path.with_name(gif_path.stem + ".opt.gif")
    subprocess.run([gifsicle, "-O3", f"--lossy={lossy}", str(gif_path), "-o", str(optimized)],
                   check=True)
    os.replace(optimized, gif_path)
    return gif_path


def encode_mp4(frames_dir: Path, fps: float, output: Path, width: int, height: int):
    output.parent.mkdir(parents=True, exist_ok=True)
    command = [
        "ffmpeg", "-y", "-loglevel", "error",
        "-framerate", f"{fps}", "-i", str(frames_dir / "%05d.png"),
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18",
        "-preset", "slow", "-movflags", "+faststart", str(output),
    ]
    subprocess.run(command, check=True)
    return output


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, default=ROOT / "docs/aqueous-demo.gif")
    parser.add_argument("--mp4", type=Path, default=None,
                        help="optional H.264 companion video output")
    parser.add_argument("--width", type=int, default=1024, help="GIF width (default 1024)")
    parser.add_argument("--fps", type=float, default=12.5, help="GIF frame rate (default 12.5)")
    parser.add_argument("--capture-fps", type=float, default=30.0)
    parser.add_argument("--max-colors", type=int, default=256)
    parser.add_argument("--dither", default="bayer")
    parser.add_argument("--bayer-scale", type=int, default=5)
    parser.add_argument("--stats-mode", default="full")
    parser.add_argument("--gifsicle", default=None,
                        help="optional gifsicle path for -O3 --lossy optimization")
    parser.add_argument("--no-gifsicle", action="store_true")
    parser.add_argument("--lossy", type=int, default=100)
    parser.add_argument("--wallpaper", type=Path, default=None,
                        help="optional PNG wallpaper for the background layer "
                             "(default: the built-in animated gradient)")
    parser.add_argument("--compositor", type=Path, default=None)
    parser.add_argument("--ctl", type=Path, default=None)
    parser.add_argument("--work-dir", type=Path, default=None)
    parser.add_argument("--keep-work", action="store_true")
    parser.add_argument("--frames-only", action="store_true",
                        help="stop after generating processed frames")
    args = parser.parse_args()

    for tool in ("grim", "wlrctl", "ghostty", "cc", "pkg-config", "ffmpeg", "wayland-scanner"):
        which_or_die(tool)

    compositor = args.compositor
    if compositor is None:
        for candidate in (ROOT / "bin/aqueous", ROOT / "compositor/zig-out/bin/aqueous"):
            if candidate.exists():
                compositor = candidate
                break
    if compositor is None or not compositor.exists():
        raise SystemExit("record-demo: no aqueous binary found (build it or pass --compositor)")
    compositor = compositor.resolve()
    ctl = args.ctl
    if ctl is None:
        for candidate in (compositor.parent / "aqueousctl",
                          ROOT / "bin/aqueousctl",
                          ROOT / "compositor/zig-out/bin/aqueousctl"):
            if candidate.exists():
                ctl = candidate
                break
    if ctl is None or not ctl.exists():
        raise SystemExit("record-demo: no aqueousctl binary found (pass --ctl)")
    ctl = ctl.resolve()

    if args.work_dir:
        work = args.work_dir.resolve()
        if work.exists():
            for child in ("frames", "processed", "runtime", "config", "home", "proto"):
                target = work / child
                if target.is_dir():
                    shutil.rmtree(target)
    else:
        work = Path(tempfile.mkdtemp(prefix="aqueous-demo-"))
    work.mkdir(parents=True, exist_ok=True)
    frames_dir = work / "frames"
    processed_dir = work / "processed"
    frames_dir.mkdir(parents=True, exist_ok=True)
    processed_dir.mkdir(parents=True, exist_ok=True)

    height = int(round(args.width * 9 / 16))
    if height % 2:
        height += 1

    wallpaper = args.wallpaper.resolve() if args.wallpaper else None
    if wallpaper is not None and not wallpaper.is_file():
        raise SystemExit(f"record-demo: wallpaper not found: {wallpaper}")

    scene = Scene(work, compositor, ctl)
    recorder: FrameRecorder | None = None
    try:
        print("[demo] building visual clients...", flush=True)
        demo_client = compile_demo_client(work, scene.env)
        print("[demo] launching nested headless session...", flush=True)
        launch_scene(scene, demo_client, wallpaper)
        print("[demo] recording...", flush=True)
        recorder = FrameRecorder(scene, frames_dir, args.capture_fps)
        recorder.start()
        deadline = time.monotonic() + 5.0
        while recorder.t0 is None and time.monotonic() < deadline:
            time.sleep(0.002)
        if recorder.t0 is None:
            raise RuntimeError("frame recorder did not start")
        run_timeline(scene, recorder)
        recorder.stop_event.set()
        recorder.join(timeout=10.0)
        if recorder.error:
            raise RuntimeError(f"frame capture failed: {recorder.error}")
        print(f"[demo] captured {len(recorder.frames)} raw frames", flush=True)
    finally:
        scene.stop()

    if not recorder or not recorder.frames:
        raise RuntimeError("no frames captured")

    print("[demo] compositing captions and overlays...", flush=True)
    overlay = Overlay(args.width, height)
    render_processed_frames(recorder, overlay, args.width, height, args.fps,
                            DURATION, processed_dir)
    if args.frames_only:
        print(f"[demo] processed frames: {processed_dir}")
        if not args.keep_work:
            print(f"[demo] work directory: {work}")
        return 0

    print("[demo] encoding GIF...", flush=True)
    encode_gif(processed_dir, args.fps, args.output, args.width, height,
               args.dither, args.bayer_scale, args.stats_mode, args.max_colors)
    gifsicle = None
    if not args.no_gifsicle:
        gifsicle = args.gifsicle or shutil.which("gifsicle")
        if gifsicle:
            print(f"[demo] optimizing with gifsicle (lossy {args.lossy})...", flush=True)
            optimize_gif(gifsicle, args.lossy, args.output)
        else:
            print("[demo] gifsicle not found; skipping lossy optimization", flush=True)
    size_mb = args.output.stat().st_size / (1024 * 1024)
    print(f"[demo] wrote {args.output} ({size_mb:.2f} MiB)", flush=True)

    if args.mp4:
        encode_mp4(processed_dir, args.fps, args.mp4, args.width, height)
        print(f"[demo] wrote {args.mp4}", flush=True)

    if args.keep_work:
        print(f"[demo] work directory kept at {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n[demo] interrupted", file=sys.stderr)
        sys.exit(130)
