# Decoupled VRR and tearing (jay-style presentation policy)

Status: proposed. Pure policy layers are unit-testable in this environment; the
compositor link and physical-panel acceptance need the pinned `libwlroots-0.20.so`
and real hardware (see [Open gates](#open-gates)).

Spec-first plan to make adaptive sync (VRR) and tearing **orthogonal per-output
policies** in Aqueous, mirroring `mahkoh/jay`, and to add the cursor-driven
refresh-spike suppression that jay (`vrr.cursor-hz`) and smithay
(`FrameFlags::SKIP_CURSOR_ONLY_UPDATES`) both implement.

## Outcome

- VRR and tearing are configured independently per output. A user can run
  `adaptive_sync = true` with `tearing = "never"` (VRR tracks content, no async
  flips) or `tearing = "requested"` with VRR off (low-latency tearing at a fixed
  rate). Today tearing is silently gated on VRR, so this combination is impossible.
- Tearing gains a jay-style mode taxonomy: `never`, `always`, `fullscreen`,
  `fullscreen_single`, `requested` (default `requested`, jay's `variant3`).
- Cursor-only updates no longer spike an active VRR output to the mode maximum
  (configurable `vrr_cursor_hz`, jay-style).
- `aqueousctl outputs --json` and the native display model report the configured
  tearing mode and the runtime tearing state, alongside the existing VRR fields.
- External WM clients keep ownership of presentation mode via
  `aqueous_output_v1.set_presentation_mode`; the internal policy only resolves it
  when no external WM is bound.

This is a presentation-policy change. It does not alter the refresh-rate
*measurement* (`output_refresh.zig`, already fixed by `feb3248`) and does not change
VRR hardware commitment (`prepareAdaptiveSync` / `commitAdaptiveSync`).

## Verified starting point

Facts inspected in the local checkout and the pinned wlroots 0.20.2; they anchor
the design.

### Aqueous today

- VRR policy is a pure module `compositor/aqueous/adaptive_sync_policy.zig`:
  `target(master, fullscreen_only, Context) bool` plus a `State` that suppresses
  retry after a rejected commit (`unsupported` / `commit_failed`). Context carries
  `enabled, mirror, session_active, unlocked, overview, fullscreen`.
- VRR is stored as two fields on `Output.State` (`Output.zig:96-98`):
  `adaptive_sync: bool` (master) and `fullscreen_only_adaptive_sync: bool`. This
  already expresses jay's `never` / `always` / `variant1` (≥1 fullscreen). It does
  not distinguish `variant2` (exactly one) or `variant3` (content-type).
- VRR runtime: `Output.adaptiveSyncTarget` (`Output.zig:3107`) resolves the target;
  `prepareAdaptiveSync` (`:3140`) / `commitAdaptiveSync` (`:3155`) commit it;
  `State.applyModeset` (`:194`) calls `setAdaptiveSyncEnabled`. Rejection recovery
  lives in `OutputManager.retainAdaptiveSync` (`:1281`).
- **Tearing has no independent policy or config.** It is resolved by
  `wm/Aqueous.zig:applyPresentationMode` (`:371`), added in `7186332 fixed vrr`:

  ```zig
  output.rendering_requested.tearing = blk: {
      if (!output.adaptiveSyncTarget(output.current)) break :blk false; // <-- coupling
      ... first visible fullscreen window ...
      break :blk window.presentationHint() == .async;
  };
  ```

  It is called from `WindowManager.renderFinish` (`:761`) only when
  `wm.object == null` (internal policy). The result flows
  `rendering_requested → rendering_current` (`OutputManager.zig:879`) into
  `Output.renderAndCommit` (`:2592`), which sets `state.tearing_page_flip = true`
  (with a `testState` fallback to vsync). Tearing is suppressed while a FIFO barrier
  is pending (`!fifo_pending`).
- The per-window tearing hint comes from `Window.presentationHint`
  (`Window.zig:1986`) → `tearing_control_manager.hintFromSurface` (wp_tearing_control_v1).
- External WM owns presentation mode via `Output.handleRequest`
  `.set_presentation_mode` (`Output.zig:2258`).
- Config schema: `wm/output/config.zig` `Spec` (`:34`), `applySpec` (`:252`),
  `hasDisplayField` (`:66`), `knownSpecKey` (`:678`); folding/persistence via
  `configuredSpecs` (`:129`). `OutputManager.applySpecToState` (`:408`) applies
  specs to `Output.State`. The fullscreen modifier test (`config.zig:700`) is the
  template for inherit/override/alone participation and invalid-value rejection.
- Observability: `DisplayModel.write` (`:75-89`) and `wm/output/Service.zig`
  `writeOutputs` (`:992`) emit `actual_vrr`, `effective_adaptive_sync`,
  `adaptive_sync_error`, `live_refresh_mhz`, `refresh_source`, `refresh_age_ms`.
- Cursor: hardware cursor plane is owned by wlroots; `Cursor.zig` drives shake and
  frame events (`feedShake` schedules a frame, `:391`). The normal cursor→plane
  commit path is internal to wlroots (relevant to Stage 3 feasibility).

### Reference compositors (researched)

- **jay** (`mahkoh/jay`): `vrr.mode` and `tearing.mode` are independent, each
  `never/always/variant1/variant2/variant3`; defaults `vrr=never`,
  `tearing=variant3` (single fullscreen app that requested tearing). Docs
  explicitly note cursor movement spikes VRR to max and add `vrr.cursor-hz` to cap
  cursor-triggered updates. Flips carry both flags (`ScheduledFlip { vrr, tearing }`)
  with `flip_margin_ns` / `render_margin_ns` pacing.
- **smithay / cosmic-comp**: VRR is an independent CRTC property
  (`DrmCompositor::use_vrr` → `VRR_ENABLED`); cosmic exposes `AdaptiveSync
  {Enabled,Disabled,Force}`. The render loop is damage-gated (`EmptyFrame` +
  ~retrace reschedule) and `FrameFlags::SKIP_CURSOR_ONLY_UPDATES` drops cursor-only
  frames "for vrr". Tearing is a separate presentation concern, never a
  precondition for VRR.

### Pinned wlroots behavior (why the coupling misbehaves)

- `backend/drm/atomic.c` sets CRTC `VRR_ENABLED` purely from the requested state and
  re-applies it every commit; `adaptive_sync_status` honestly reflects it.
- `backend/drm/drm.c:1002` turns `tearing_page_flip` into `DRM_MODE_PAGE_FLIP_ASYNC`;
  `handle_page_flip` (`:2019`) drops `WLR_OUTPUT_PRESENT_VSYNC` for async flips and
  fires `frame` immediately. Async flips bypass vblank pacing; on amdgpu they force
  immediate refresh, so frequent async flips can hold the panel at the mode max
  while `VRR_ENABLED` stays set ("VRR on but OSD stuck"). This is the leading
  hypothesis for the reported bug; the vsync-toggle test confirms it per machine.

## Key decisions

1. **Mirror the VRR policy shape for tearing, but simpler.** Tearing is a per-frame
   presentation choice, not a committed CRTC property, so it needs no
   commit/retry/failure state. A pure `tearing_policy.zig` with a `Mode` enum and a
   `target(mode, Context) bool` is sufficient; the existing `testState` fallback in
   `renderAndCommit` already handles unsupported async flips.
2. **Default `tearing = "requested"` (jay variant3), independent of VRR.** This
   preserves the current "fullscreen game that asks for async tears" intent while
   removing the VRR gate. Behavior change: tearing now also applies when VRR is off
   (jay-faithful). Documented in [Risks](#risks-and-open-questions).
3. **Do not expand VRR modes in this change.** `adaptive_sync` +
   `fullscreen_only_adaptive_sync` already cover never/always/variant1. jay's
   variant2/variant3 (exactly-one / content-type) for VRR are optional follow-up,
   out of scope here to keep the change surgical.
4. **Keep external WM ownership.** `applyPresentationMode` stays guarded by
   `mode.runsInternal()`; external clients continue to set presentation mode via the
   protocol. The new policy only changes how the *internal* target is resolved.
5. **Cursor spike suppression is a separate, higher-risk stage.** With wlroots
   owning the cursor plane, a jay/smithay-style cursor-only skip likely needs a
   wlroots DRM patch (consistent with `compositor/patches/wlroots/`). Stage 1 alone
   already gives users the control to fix the reported symptom (`tearing = "never"`
   + VRR on), so Stage 3 can land independently after a research spike.

## Payload / schema contract

New per-output fields (all optional in `Spec`, inheriting like the VRR fields):

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `tearing` | enum `never/always/fullscreen/fullscreen_single/requested` | `requested` | Independent tearing policy (jay `tearing.mode`). |
| `vrr_cursor_hz` | `?f64` (Hz, `> 0`; `null`/omitted = unbounded) | unbounded | Cap cursor-triggered updates while VRR active (jay `vrr.cursor-hz`). Stage 3. |

Runtime observation additions (mirroring the VRR fields):

| Field | Meaning |
| --- | --- |
| `tearing` | configured mode name |
| `effective_tearing` | resolved runtime target for the current state |
| `tearing_active` | whether the last committed frame used an async flip |

## Implementation stages

### Stage 1 — Independent tearing policy (core decoupling)

- New `compositor/aqueous/tearing_policy.zig`:
  - `pub const Mode = enum { never, always, fullscreen, fullscreen_single, requested };`
    with `parse`/`name` helpers (mirror `color_filter.Mode` / `HdrLevelChoice`).
  - `pub const Context = struct { enabled, mirror, session_active, unlocked, overview, fullscreen, fullscreen_single, requested_async };`
  - `pub fn target(mode: Mode, ctx: Context) bool`:
    - `never` → false; gate all others on `enabled and !mirror and session_active
      and unlocked and !overview`.
    - `always` → true; `fullscreen` → ctx.fullscreen; `fullscreen_single` →
      ctx.fullscreen_single; `requested` → ctx.fullscreen_single and
      ctx.requested_async.
- `Output.State`: add `tearing: tearing_policy.Mode = .requested` (near
  `adaptive_sync`, `Output.zig:96`). Add a resolver `Output.tearingTarget(state)`
  that computes the context (count visible mapped fullscreen windows on the active
  workspace; capture the single window's `presentationHint() == .async`) and calls
  `tearing_policy.target`. Reuse the visibility predicate from `adaptiveSyncTarget`.
- `wm/Aqueous.zig:applyPresentationMode`: replace the `adaptiveSyncTarget` gate with
  `output.tearingTarget(output.current)`. Keep the `runsInternal()` guard and the
  per-output loop. (Tearing now resolves independently of VRR.)
- `renderAndCommit` (`Output.zig:2592`): unchanged — still consumes
  `rendering_current.tearing` and keeps the `testState` fallback and `!fifo_pending`
  suppression.
- Config: add `tearing: ?Mode = null` to `Spec` (`config.zig:48` area), parse in
  `applySpec`, include in `hasDisplayField` and `knownSpecKey`; apply in
  `OutputManager.applySpecToState` (`:408`). Folding/persistence/profiles follow the
  existing `fullscreen_only_adaptive_sync` path automatically once the field exists.
- `Output.State.fromHeadState` / head-state round-trip: carry the tearing mode the
  same way `fullscreen_only_adaptive_sync` is preserved across
  `handleManagerApply` (`OutputManager.zig:569`).

### Stage 2 — Observability

- `DisplayModel.write` and `wm/output/Service.zig:writeOutputs`: emit `tearing`
  (mode name), `effective_tearing` (`tearingTarget(current)`), `tearing_active`
  (track whether the last successful commit set `tearing_page_flip`; store a bool on
  `Output` updated in `renderAndCommit`).
- `aqueousctl` projection (`compositor/aqueousctl/main.zig`, the outputs mapper near
  `:1144`): forward the new fields (issue #208 is the precedent for projection gaps).
- Native display model: expose configured tearing separately from runtime, mirroring
  the VRR policy/actual split.

### Stage 3 — Cursor-driven VRR spike suppression (research spike first)

- Spike: trace how cursor motion reaches the DRM cursor plane commit in the pinned
  wlroots and whether it drives output refresh under VRR with a hardware cursor.
  Determine the cheapest correct hook:
  - (a) wlroots DRM patch adding a cursor-only-frame skip / cursor-update rate limit
    under VRR (smithay `SKIP_CURSOR_ONLY_UPDATES` analogue), following the existing
    `compositor/patches/wlroots/` pattern; or
  - (b) throttle cursor-driven `scheduleFrame`/cursor commits at the Aqueous layer
    if the plane commit is reachable without a patch.
- Pure `cursor_pacing.zig` policy: given `vrr_cursor_hz`, last cursor update time,
  and whether the application is already driving updates faster, decide whether a
  cursor-only update may commit now (jay: "at that rate, or faster if the app already
  drives updates above it"). Deadline/token-bucket, integer-only, unit-tested.
- Config `vrr_cursor_hz: ?f64` (Spec + State + parse + apply + persistence), gated to
  apply only while VRR is the effective target.
- Wire the policy into the chosen hook; expose `vrr_cursor_hz` in observations.

### Stage 4 — Tests

- Pure unit tests (`zig test`): `tearing_policy.zig` mode matrix + gates (mirror
  `adaptive_sync_policy.zig` tests); `cursor_pacing.zig` (Stage 3).
- Config parsing test mirroring `config.zig:700`: tearing inherits/overrides/
  participates alone; invalid mode values rejected; profile participation.
- Integration: extend `compositor/scripts/test-fullscreen-adaptive-sync.py` (or a
  sibling `test-tearing.py`) using the virtual VRR backend
  (`-Doutput-retry-testing=true -Dxwayland=true`). Assert:
  - `tearing = "never"` + `adaptive_sync = true` → no async flips, VRR target on.
  - `tearing = "requested"` + `adaptive_sync = false` → async flips for a requesting
    fullscreen client (decoupling proven).
  - mode transitions, persistence, preview Keep/revert preserve tearing policy.
  - Xwayland fullscreen coverage.
- Register a `test-tearing-policy` build step (mirror `test-output-refresh`).

### Stage 5 — Docs and packaging

- `compositor/README.md`: add a Tearing section; update the adaptive-sync section to
  state VRR and tearing are independent; document the default and the behavior change.
- `outputs.toml.example`: `tearing` and `vrr_cursor_hz` examples.
- `docs/aqueousctl-command-reference.md`: new output fields.
- Note the interaction with the Refresh Tracker overlay (overlay over fullscreen
  blocks direct scan-out; `pearl/docs/AQUEOUS_PLUGIN_REFRESH.md`).

## Risks and open questions

- **Behavior change (default).** Tearing now applies with VRR off for a requesting
  fullscreen client. Jay-faithful, but a change from current Aqueous behavior. Call
  it out in release notes; users who want the old gate can set `tearing = "never"`.
- **Root cause not yet hardware-confirmed.** The tearing↔VRR async-flip hypothesis
  is grounded in the pinned wlroots but the amdgpu async+VRR panel semantics need the
  vsync-toggle test on the affected machine. Stage 1 gives the user control
  (`tearing = "never"` + VRR on) regardless of whether tearing is the sole trigger.
- **Cursor suppression feasibility.** wlroots owns the cursor plane; Stage 3 may
  require a wlroots patch. Treat as a spike; do not block Stage 1/2 on it.
- **FIFO interaction.** Tearing remains suppressed while a FIFO barrier is pending;
  verify the decoupled policy does not reintroduce the #226 vsync-toggle stranding.
- **External WM parity.** Ensure external `set_presentation_mode` still wins and the
  internal policy does not fight it; add a regression check.
- **Preview/transaction surface.** `DisplayPreview` carries `adaptive_sync_target`
  per item; decide whether tearing needs an analogous preview field or is purely
  runtime (likely runtime-only, since it is not a committed property).

## Acceptance criteria

- `tearing` is configurable per output and resolves independently of `adaptive_sync`
  in internal mode; `tearing = "never"` + VRR on yields no async flips while VRR
  tracks content.
- Modes `never/always/fullscreen/fullscreen_single/requested` behave per the matrix
  and the session/lock/overview/mirror gates.
- Persistence, profiles, partial edits and preview Keep/revert preserve tearing.
- `aqueousctl outputs --json` and the native model report configured + runtime tearing.
- External WM presentation ownership unchanged.
- Pure policy tests and the integration script pass; cursor-hz caps cursor-driven
  VRR spikes (Stage 3).

## Implementation record

### Landed and verified

- **Stage 1 — independent tearing policy.** New pure
  `compositor/aqueous/tearing_policy.zig` (`Mode` never/always/fullscreen/
  fullscreen_single/requested, `Context`, `target`, unit-tested). `Output.State`
  gained `tearing` (default `requested`); `Output.tearingTarget` resolves the
  context (fullscreen count + single-window async hint) independently of VRR.
  `wm/Aqueous.zig:applyPresentationMode` now calls `tearingTarget` instead of
  gating on `adaptiveSyncTarget`. Config `Spec.tearing` + parse/`hasDisplayField`/
  `knownSpecKey`; `OutputManager.applySpecToState` applies it and
  `handleManagerApply` preserves it across the head-state round-trip.
- **Stage 2 — observability.** `Output.tearing_active` tracks the last committed
  async flip (set in `renderAndCommit`). `DisplayModel.write`/`writeState`/
  `writeEffective`, `DisplayConfig.writeSpec`, `Service.writeOutputs`/
  `specFromJson`/`persistProfile`/`outputFingerprint`, and the `aqueousctl`
  projection all carry `tearing`, `effective_tearing`, `tearing_active`.
- **Stage 4 (pure) — tests.** `tearing_policy.zig` mode/gate/parse tests;
  `config.zig` tearing inherit/override/alone/invalid test; `test-tearing-policy`
  build step registered.
- **Stage 5 — docs.** `compositor/README.md` Tearing section + independence note.
- **Stage 3 — cursor-hz / cursor-only suppression.** Implemented at the compositor
  level (no wlroots patch needed): cursor motion marks the output needs-frame via
  wlroots, and a cursor-only frame (needs-frame but empty scene content damage) is
  deferred in `renderAndCommit` by the pure `cursor_pacing.zig` policy (a port of
  jay `OutputSchedule`: `mapCursorHz`, `deferring`, `cursorOnlyDelayMs`,
  `notePresent`). A per-output `cursor_timer` re-arms the frame at the paced
  deadline; `processPresent` re-anchors the interval so content frames latch the
  cursor immediately ("or faster if the application drives updates"). Config
  `vrr_cursor_hz` is wired through State/Spec/parse/apply/persist/JSON/fingerprint/
  aqueousctl. `test-cursor-pacing` build step registered.

Validation here: `zig test tearing_policy.zig` (3/3), `zig test cursor_pacing.zig`
(5/5) and the output-config suite via a temporary `aqueous/`-level root wiring
`scaling`+`tablet` (56/56, including the new tearing and vrr_cursor_hz config tests)
pass. `zig ast-check` is clean on every edited file. The full compositor link and
the headless integration script could not run here (pinned `libwlroots-0.20.so`
absent; `zig build` fatally requires it at configure time).

### Deferred

- **Stage 3 hardware acceptance.** The compositor-level pacing is implemented and
  unit-tested; verifying the panel OSD actually stops spiking to max needs real
  hardware. Software cursors (composited into the scene) are not paced separately.
- **Stage 4 integration** (`test-fullscreen-adaptive-sync.py` / `test-tearing.py`
  tearing assertions) and **physical-panel acceptance** — need the pinned library
  and real hardware.
- `outputs.toml.example` does not exist in this checkout (only the live
  `outputs.toml`); the README carries the example instead.

## Open gates

- Compositor link / integration — needs the pinned `libwlroots-0.20.so`.
- Physical VRR + tearing panel acceptance (OSD ground truth, async+VRR semantics,
  cursor-hz effect) — open; run the vsync-toggle test first.
- wlroots cursor-plane patch (if Stage 3 chooses option (a)) — needs the pinned
  wlroots source/patch toolchain.