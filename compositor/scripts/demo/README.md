# Aqueous demo recording

`record-demo.py` produces the feature-tour GIF embedded at the top of the
top-level README (`docs/aqueous-demo-seafoam.gif`, recorded with `--wallpaper
/usr/share/backgrounds/devario-backgrounds/chel_scuba.png --max-colors 192
--lossy 110`). The gradient-wallpaper variant remains at `docs/aqueous-demo.gif`.

The script starts a private headless Vulkan Aqueous session (no host Wayland
display, XWayland disabled, its own runtime/config/home under a work
directory), launches a scripted desktop, drives the compositor through its
real keybindings and `aqueousctl` IPC, captures frames with `grim`, composites
captions with Pillow, and encodes the GIF with ffmpeg plus optional `gifsicle`
lossy optimization.

## What the tour shows

- **Ten layouts**: tile, grid, rows, dwindle, reverse-dwindle, monocle,
  scrolling (with viewport pans), float, composable regions (moving windows
  between tile/rows/scrolling regions), and Game Mode with anchored game and
  tiled companions.
- **Effects**: rounded corners, backdrop blur, focus-aware opacity on floating
  translucent windows.
- **Motion**: animated placement during layout changes and compositor-owned
  horizontal workspace slides.
- **Rules and window state**: floating media player with opacity/blur rules,
  fullscreen toggle.
- **Pinboard**: pin a window on one workspace and summon it over another.
- **Workspace overview**: frozen thumbnails, Tab selection, Enter confirm.
- **Live configuration reload**: tritanopia daltonization, monochrome, and back
  to standard color via `Super+R` without restarting the compositor.

## Files

- `record-demo.py` — scene launcher, timeline, frame capture, overlays, encode.
- `demo-client.c` — Wayland/Cairo clients: layer-shell wallpaper, animated
  game window (`Stardrift`), and animated media player (`Now Playing`).
- `term/` — animated ANSI terminal scenes shown in Ghostty: info splash,
  system monitor, `rules.toml` viewer, build/test log, and command prompt.
- `config/` — demo `wm.toml`, `layout.toml`, and `rules.toml` copied into the
  work directory (the `wm.toml` copy is edited for live filter reloads).
- `ghostty-demo.conf` — terminal theme; resize overlays are disabled so layout
  changes do not show terminal grid-size toasts.

## Requirements

- Built `aqueous` and `aqueousctl` (defaults: `bin/aqueous` +
  `bin/aqueousctl`, falling back to `compositor/zig-out/bin/`).
- `ghostty`, `wlrctl`, `grim`, `wayland-scanner`, `cc`, `pkg-config`.
- `wayland-protocols` XDG shell XML, cairo + wayland-client development files.
- Python 3 with Pillow, `ffmpeg`, and the Inter font family.
- Optional: `gifsicle` (or `--gifsicle PATH`) for `-O3 --lossy` GIF
  optimization. The checked-in 1024×576 GIF is about 9 MiB with lossy 100;
  without gifsicle the same frames encode around 11 MiB.

## Usage

```sh
python3 compositor/scripts/demo/record-demo.py
python3 compositor/scripts/demo/record-demo.py --output docs/aqueous-demo.gif \
    --width 1024 --fps 12.5 --max-colors 256 --dither bayer --bayer-scale 5 \
    --stats-mode full --gifsicle "$(command -v gifsicle)" --lossy 100
```

Useful options: `--mp4 PATH` writes an H.264 companion; `--frames-only` stops
after processed frames; `--work-dir DIR --keep-work` preserves raw frames,
processed frames, and per-process logs for inspection; `--compositor PATH` and
`--ctl PATH` select alternate binaries; `--wallpaper PATH` paints a cover-fitted
PNG on the background layer instead of the built-in animated gradient, for
example:

```sh
python3 compositor/scripts/demo/record-demo.py \
    --wallpaper /usr/share/backgrounds/devario-backgrounds/chel_scuba.png \
    --max-colors 192 --lossy 110 \
    --output docs/aqueous-demo-seafoam.gif
```

`docs/aqueous-demo-seafoam.gif` is that variant (1024×576, 38.7 s, 9.38 MiB);
the default `docs/aqueous-demo.gif` keeps the built-in animated gradient.
