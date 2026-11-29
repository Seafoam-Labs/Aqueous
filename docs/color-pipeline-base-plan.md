# Plan: base DRM color pipeline that works on AMD and NVIDIA (per spec)

Status: implemented behind the §2.6 opt-in (`auto` → off); software validation
passed, physical validation (§3) pending. Supersedes the Jay-parity plan;
deliberately **not** the robust transform. Reference for correctness: the KMS
colorop spec and [`mahkoh/jay`](https://github.com/mahkoh/jay) `metal_cm` (used
only to confirm hardware behavior, not as a feature target).

## 1. Goal and scope

Make the **standard hardware source→output transform** work on both AMD and NVIDIA
for fullscreen scanout and promoted overlays, per the KMS colorop spec, with
renderer fallback whenever the hardware cannot express it.

The base transform is exactly:

```
decode(src EOTF) → 3x4 gamut/luminance matrix → encode(dst inverse EOTF)
```

using only the three spec ops the existing recipe already emits:
**named 1D curve, 3x4 matrix (S31.32), multiplier (S31.32)** — with the PQ-125
×125 / ÷125 normalization Aqueous already implements.

Explicitly **out of scope** (the "more robust transform" — deferred, not planned here):
tone mapping, render intents, 1D/3D LUT ops, EOTF-via-LUT, matrix-via-LUT,
plane+CRTC gamma split, BT.2020 curves, codegen path tables, programming/blob caches.
No LUT op is emitted by the base path, which sidesteps AMD first-LUT and NVIDIA
low-precision-LUT problems entirely.

## 2. What actually changes (small set)

The current scanout/overlay recipe (`scene_buffer_color_pipeline`,
`wlroots/types/scene/wlr_scene.c`) is already curve+matrix+multiplier. So the base
is mostly *enabling and correcting* that path, not rebuilding it.

**Every change in this section is gated behind an explicit opt-in (§2.6): the
shipped default enables none of it while validation is in progress.**

### 2.1 Lift the NVIDIA blanket disable — `backend/drm/color_pipeline.c:71`
Remove the `nvidia-drm`/`nouveau` early return in `drm_color_pipeline_init`; enable
`DRM_CLIENT_CAP_PLANE_COLOR_PIPELINE` on both vendors. Keep the existing
legacy-interface and multi-GPU-secondary exclusions. Because the base emits no LUT
ops, NVIDIA's low-precision LUTs are never used — no special LUT policy needed.

### 2.2 AMD matrix coefficient clamp (correctness, required)
AMD clamps `3x4 Matrix` coefficients to **±3.0** (Jay `metal_cm_plane_matcher.rs`,
`MAX = 3.0`). Aqueous today only range-checks the S31.32 encoding
(`color_pipeline_fixed`), so a large gamut/luminance gain (e.g. high SDR-white on
HDR) produces a matrix AMD silently clamps → wrong colors.
Fix: in the recipe matrix step, when any coefficient exceeds the vendor bound,
scale the matrix into range and emit a compensating **multiplier** after it (Jay
`factor_after`; keep the offset column consistent). Vendor-gated to AMD; confirm the
bound from real hardware during validation. This is the one genuinely new piece of
transform logic, and it is required for AMD correctness, not robustness.

**Implementation note (verified):** amdgpu's plane pipeline is
`degam 1D curve → multiplier → 3x4 CTM → shaper 1D curve → shaper 1D LUT →
[3D LUT] → blnd 1D curve → blnd 1D LUT` (kernel `amdgpu_dm_colorop_test.c`), so
the multiplier sits **before** the matrix, not after. Patch 0051 therefore
scales the 3×3 block into range and compensates through that pre-CTM multiplier
(Jay's `factor_before` path); the offset column is left untouched because a
pre-matrix multiplier cannot compensate it, and an over-range offset rejects the
recipe to composition. The base recipe always has a zero offset column. The
kernel multiplier property range is `[0, U64_MAX]` (full S31.32), so large
compensating factors are accepted. If a plane exposes no usable multiplier,
matching fails and the frame composes — never a silently clamped matrix.

### 2.3 Keep the recipe to curve/matrix/multiplier
Do not add LUT generation or LUT-based fallback. If a plane's pipeline cannot match
the curve/matrix/multiplier recipe (via the existing `match()` + bypass), fall back
to renderer composition. No change to `match()` is required for the base.

### 2.4 Fallback must not drop HDR to SDR (the overlay/HDR bug)
A failed hardware-color commit must fall back to **renderer composition**, not
escalate to the CPU-copy SDR presentation path. Verify the `Output.zig` retry /
`retryCopyColorState` interaction so a color-pipeline rejection never increments the
copy-failure counter toward `tryCopy`. This is what previously made "overlay planes
disable HDR."

### 2.5 NVIDIA hardware cursor dependency
HDR overlays on NVIDIA need the hardware cursor from `0049-cursor-linear-gpu-copy`
(already in the stack). With a hardware cursor present, the existing
"no hardware color while a software cursor is visible" rule does not block. No new
cursor policy is added in the base.

### 2.6 Opt-in rollout gate — default `auto` behaves as `off`
Because physical validation (§3) has not passed, shipping this update must **not**
enable the new hardware path for anyone by default. The update is opt-in until
validation completes:
- Add an explicit opt-in value **`on`** to `DrmColorPipeline` (`wm/config/wm.zig`,
  currently `{auto, off}`; default stays `.auto`) and to the
  `AQUEOUS_DRM_COLOR_PIPELINE` handling in `drm_color_pipeline_init`.
- During validation, **`auto` resolves to `off`** (no hardware color pipeline), for
  both the `wm.toml` default and the `AQUEOUS_DRM_COLOR_PIPELINE=auto` override.
  Only `color_pipeline = "on"` / `AQUEOUS_DRM_COLOR_PIPELINE=on` enables the base
  implementation on AMD + NVIDIA. Concretely, `drm_color_pipeline_init` sets the
  client capability only for `on`; `auto` and `off` both leave it disabled.
- Side effect (intended): the current experimental `auto`-on-AMD behavior is also
  off by default, so the entire feature becomes opt-in — pushing the update changes
  nothing for existing users until they opt in.
- Update the `wm.zig` config test, the `wm.toml`/config comments, and
  `color-pipeline.md` to document `on` and the temporary `auto → off`.
- **Follow-up (separate change, after §3 gates pass on both vendors):** flip `auto`
  to enable the validated base path and drop the temporary `auto → off` mapping, so
  the default becomes the validated behavior. Not part of this opt-in rollout.

## 3. Validation (physical, both vendors)

Discovery / TEST_ONLY / pre-KMS screencopy do **not** prove plane color. Use a
post-KMS capture path (DRM writeback connector if available, else capture card) and
compare against the renderer reference for:
- SDR→SDR and SDR→HDR, fullscreen scanout and promoted overlay;
- with hardware cursor active;
- AMD: a high-gain matrix that exercises the ±3.0 clamp (must not shift colors);
- NVIDIA: confirm no modeset DMA wedge across a commit soak, and that a rejected
  pipeline falls back to composition with HDR still on.

Extend `test-color-pipeline.py` with negative controls: an over-range AMD matrix must
be clamped+compensated; a pipeline lacking the needed ops must fall back, not fail the
frame.

**Capture-path probe (read-only, `compositor/scripts/probe-color-pipelines.py`):**
amdgpu (card0) exposes a writeback connector (id 426 on the reference machine),
so post-KMS capture is possible on AMD without extra hardware. nvidia-drm
(card1) exposes none; NVIDIA acceptance needs a capture card. While a compositor
holds DRM master, this kernel hides plane properties from other clients, so run
the probe without a competing master (e.g. from a TTY before starting the
session) to enumerate the real colorop chains.

## 4. Definition of done

- AMD and NVIDIA both hardware-convert the standard SDR/HDR transform post-KMS within
  tolerance, for scanout and overlay.
- AMD matrix clamp correct; NVIDIA enabled without LUT use.
- Any unsupported transform falls back to the renderer with HDR preserved (no SDR
  escalation, no wedge).
- **Opt-in gate (§2.6):** with the default `auto` (or `off`), the update leaves the
  hardware color pipeline disabled; only `on` enables it. Verified by a config test
  and a session check that `auto` produces no colorop programming.
- Everything in §1 "out of scope" remains unimplemented (tracked separately if wanted).

## 5. Effort / risk

Small relative to the parity plan: ~1 new correctness routine (2.2), one policy change
(2.1), one fallback fix (2.4), plus validation. Main risk is the **post-KMS capture
path** (§3) — confirm writeback availability on both vendors first; it is the gating
item. The AMD clamp bound and NVIDIA matrix range should be confirmed from real
property ranges, not assumed.