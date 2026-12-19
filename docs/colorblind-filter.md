# Colorblind filter

Aqueous can apply a display-wide colorblind accessibility filter
(*daltonization*) that remaps hues a colorblind user confuses into
distinguishable ones, or a `monochrome` mode that desaturates the whole
display to grayscale. It is configured in the `[accessibility]` section of
`wm.toml`, with per-output overrides in `outputs.toml`.

The daltonization modes are a correction, not a simulation: they do not show
what a colorblind viewer sees. They shift the color differences a viewer
cannot perceive onto a chromatic axis they still can. `monochrome` is neither
a correction nor a simulation — it simply removes chroma, keeping luma.

## How it works

The filter is a single 3×3 matrix applied in linear-light sRGB. The simulation
matrices are from Machado et al. 2009 (severity 1.0); the correction
redistributes the simulation error onto the intact chromatic axis:

- `protanopia` / `deuteranopia` — red-green error is redistributed into blue.
- `tritanopia` — blue error is redistributed into red/green.
- `monochrome` — every channel becomes the Rec.709 linear-light luma
  (0.2126 R + 0.7152 G + 0.0722 B). Unlike daltonization, this cannot push
  colors out of gamut.

Neutral grays are preserved: black, white, and gray are unchanged.
`color_filter_strength` interpolates the matrix toward identity, so `0.0`
means no correction and `1.0` means the full remap.

This is a simple linear approximation: it is not luminance-preserving and not
edge-aware.

## Configuration

Global keys in `wm.toml`:

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `color_filter` | string | `"off"` | One of `off`, `protanopia`, `deuteranopia`, `tritanopia`, `monochrome`. |
| `color_filter_strength` | float | `1.0` | Correction strength, 0.0–1.0. `0.0` is identity (no correction); `1.0` is full. |

```toml
# wm.toml
[accessibility]
color_filter = "deuteranopia"
color_filter_strength = 1.0
```

Per-output overrides in `outputs.toml` `[[output]]` blocks use the same keys.
Omitted keys inherit the `wm.toml` global:

```toml
# outputs.toml
[[output]]
name = "DP-1"
color_filter = "protanopia"
color_filter_strength = 0.7
```

Mirror/capture-card outputs default to unfiltered unless explicitly configured.

Both keys are live-reloadable: changes apply on config reload (for example the
`reload_config` binding, `Super+R` by default) without restarting the
compositor. This differs from `[render].color_pipeline`, which is startup-only.

## Hardware pipeline vs renderer fallback

The filter is applied at the display output, not to individual windows:

- **Hardware path (preferred).** When the DRM plane color pipeline is
  available, the matrix is programmed as a hardware CTM on the output's color
  pipeline. Direct scanout and overlay planes stay on the fast path, so the
  filter costs no GPU composition. This requires `[render].color_pipeline`
  (default `"auto"`, enabled); `"off"` disables the hardware path.
- **Renderer fallback.** Without hardware colorops — or with
  `color_pipeline = "off"` — the renderer applies the same matrix during
  composition. The result is correct, but frames are composed and pay the
  usual composition cost.

While a hardware cursor is visible, the base color pipeline disables itself
and the desktop composes (as it already does for blur and rounding). The
zero-cost hardware path holds for hidden-cursor fullscreen content such as
games and video.

## Capture behavior

The filter is display-only — like a monitor's own color mode, it changes what
you see on the panel, not the content itself.

- **Screen sharing (`ext-image-copy-capture` / PipeWire)** is always
  unfiltered: capture renders through a separate scene output that never
  receives the filter.
- **Screencopy screenshots (e.g. `grim`)** are unfiltered when the hardware
  path is used: the filter lives in the display pipeline, not in the captured
  pixels. In the renderer-fallback path, screencopy copies the filtered
  presentation buffer, so those screenshots include the filter. This is a
  documented limitation of the fallback.
- Overview thumbnails and the lock screen follow the presentation path and
  are filtered.

## Cursor

The hardware cursor is left unfiltered in v1. Because the filter preserves
neutral grays, standard black/white cursors are visually unchanged. Colored
cursors are not corrected — a documented limitation.

## HDR and color accuracy

The matrix runs in linear light before the output EOTF on every path.
Daltonization can push channels out of gamut; out-of-gamut results are clamped
downstream. The filter is a simple linear approximation — not
luminance-preserving and not edge-aware — so results are a best-effort remap
rather than a perceptually exact correction.

## Limitations

- Simple linear 3×3 approximation; not luminance-preserving, not edge-aware.
- Display-wide only: no per-window or per-application filters.
- No simulation ("preview colorblind vision") modes in v1.
- Colored hardware cursors are unfiltered.
- Screencopy captures filtered pixels in the renderer-fallback path.
- While a hardware cursor is visible, the desktop composes; the zero-cost
  hardware path applies to hidden-cursor fullscreen content.

The [design plan](plans/colorblind-filter-hardware-pipeline.md) covers the
color science, pipeline injection, and validation in detail.
