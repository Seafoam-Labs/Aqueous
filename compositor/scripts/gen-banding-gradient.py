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

    # Ramps at several visible brightness levels (16-bit SDR encoded). The
    # near-black end is where a linear-indexed encode LUT / 10-bit PQ bands
    # most, but pure 0..2000 is too dark to see; these span visible ranges.
    save(ramp(w, h, 65535), out / "full.png")     # whole SDR range
    save(ramp(w, h, 40000), out / "mid.png")      # ~61% encoded
    save(ramp(w, h, 20000), out / "low.png")      # ~31% encoded
    save(ramp(w, h, 12000), out / "dark.png")     # ~18% encoded, visible dark
    save(ramp(w, h, 6000), out / "shadow.png")    # ~9% encoded, deep shadow
    # Vertical dark ramp too (panel orientation can affect perceived banding).
    save(ramp(h, w, 12000).T, out / "dark-vertical.png")
    # A perceptually-spaced dark ramp (linear in gamma-2.2 lightness) so any
    # stepping is spread evenly across the visible shadow region.
    t = np.linspace(0.0, 1.0, w, dtype=np.float64)
    perceptual = np.round((t ** 2.2) * 12000).astype(np.uint16)
    save(np.tile(perceptual, (h, 1)), out / "dark-perceptual.png")

    print("\nGrade on the HDR output with color_pipeline=on; compare against the")
    print("fixture's gamma22_pq_banding metrics (ideal vs LUT, near-black step).")
    print("If banding is barely visible, the conversion is high quality; the")
    print("shadow/dark-perceptual ramps target the worst-case near-black region.")


if __name__ == "__main__":
    main()