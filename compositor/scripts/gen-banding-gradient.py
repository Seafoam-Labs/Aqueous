#!/usr/bin/env python3
# SPDX-FileCopyrightText: © 2026 Seafoam Labs
# SPDX-License-Identifier: GPL-3.0-only
"""Generate smooth SDR gradients for visible gamma22->PQ banding grading.

Display these fullscreen on an HDR (PQ) output with `color_pipeline = "on"` so
the hardware gamma22->PQ direct-scanout conversion applies, then grade banding
by eye. The ramps are smooth in the SDR (gamma 2.2) encoding; any stepping you
see is introduced by the conversion / output quantization, not the source.

Pairs with the `gamma22_pq_banding` measurement in the color-pipeline fixture
(which reports ideal vs 1024-entry-LUT precision and the near-black step).

Usage:
    python3 compositor/scripts/gen-banding-gradient.py [-o OUTDIR] [-W WIDTH] [-H HEIGHT]
    mpv --fullscreen --no-config dark.png   # or any image viewer / compositor
"""
import argparse
import pathlib

import numpy as np
from PIL import Image


def ramp(width: int, height: int, top: int) -> np.ndarray:
    """Horizontal smooth ramp 0..top (16-bit), constant vertically."""
    x = np.linspace(0.0, top, width, dtype=np.float64)
    row = np.round(x).astype(np.uint16)
    return np.tile(row, (height, 1))


def save(arr: np.ndarray, path: pathlib.Path) -> None:
    # 16-bit grayscale PNG; I;16 keeps the full precision for grading.
    h, w = arr.shape
    Image.frombytes("I;16", (w, h), arr.tobytes()).save(path)
    print(f"wrote {path} ({w}x{h}, 16-bit)")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("-o", "--outdir", default="banding-gradients")
    ap.add_argument("-W", "--width", type=int, default=1920)
    ap.add_argument("-H", "--height", type=int, default=1080)
    args = ap.parse_args()
    out = pathlib.Path(args.outdir)
    out.mkdir(parents=True, exist_ok=True)
    w, h = args.width, args.height

    # Full SDR range: banding anywhere in the conversion.
    save(ramp(w, h, 65535), out / "full.png")
    # Near-black: the worst case for a linear-indexed encode LUT / 10-bit PQ.
    save(ramp(w, h, 2000), out / "dark.png")
    # Low-mid: SDR diffuse-white region (~25% encoded).
    save(ramp(w, h, 16000), out / "low.png")
    # Vertical dark ramp too (panel orientation can affect perceived banding).
    save(ramp(h, w, 2000).T, out / "dark-vertical.png")

    print("\nGrade on the HDR output with color_pipeline=on; compare against the")
    print("fixture's gamma22_pq_banding metrics (ideal vs LUT, near-black step).")


if __name__ == "__main__":
    main()