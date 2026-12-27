# Plan — native screen-reader support in Aqueous

Status: implemented. Automated real-toolkit and optional real-Orca acceptance
live in [accessibility-completion-plan.md](accessibility-completion-plan.md);
manual greeter/session checklist items remain environment-dependent.

## Goal

Aqueous should support standard AT-SPI2 screen readers on Wayland, primarily
Orca, while keeping the compositor's input path fast and secure.

Aqueous owns the compositor-side pieces that GTK applications cannot provide:

- the session-bus service `org.freedesktop.a11y.Manager`;
- keyboard monitoring and grabs before normal compositor/client dispatch;
- pointer hit-testing and mapping of the pointer target to its AT-SPI
  application and toplevel;
- semantic state for compositor-owned UI (overview, switcher, pinboard) so the
  shell can expose it or announce changes through AT-SPI;
- session environment and screen-reader lifecycle integration.

Pearl's GTK accessible-tree work is a separate workstream. This plan covers the
Aqueous repository only.

## Current state

- `a11y/Manager.zig`, `DbusTransport.zig`, and the narrow `sd-bus` C boundary
  implement `org.freedesktop.a11y.Manager` on the wlroots event loop, with
  nonblocking match/name acquisition, async sender credentials and session
  lookup, bounded state, recovery, and sender disconnect cleanup.
- `a11y/KeyboardMonitor.zig` implements watchers, grabs, modifier double-press,
  toggle suppression, and press/release decisions integrated before
  `KeyboardGroup` XKB state mutation.
- `a11y/PointerLocator.zig`, `AppResolver.zig`, `Identity.zig`, and the
  asynchronous AT-SPI boundary resolve application/toplevel identity, map live
  surfaces and overview/switcher cards, and implement one-shot pointer motion
  notifications.
- `ShellManager.zig` publishes ordered overview/switcher semantic state and
  serials, and IPC/socket commands expose direct select/activate/cancel actions.
- Session wrappers and helpers establish accessibility environment variables,
  activate `org.a11y.Bus`, propagate the configured policy, and own an optional
  bounded Orca process across login/lock/logout. Compositor policy reloads are
  published to the owner without giving the compositor Orca lifecycle control.
- Pinboard state remains owned by `aqueous-pinboard-v1`; transient decoration
  overlays remain input-inert. Real-toolkit GTK/Orca acceptance is optional and
  requires Orca and speech-dispatcher in the test environment.

## Required D-Bus contract

Bus name: `org.freedesktop.a11y.Manager`
Object path: `/org/freedesktop/a11y/Manager`

### `org.freedesktop.a11y.KeyboardMonitor`

- `GrabKeyboard()`
- `UngrabKeyboard()`
- `WatchKeyboard()`
- `UnwatchKeyboard()`
- `SetKeyGrabs(au modifiers, a(uu) keystrokes)`
- Signal `KeyEvent(b released, u state, u keysym, u unichar, q keycode)`

Contract details that must be implemented:

- `WatchKeyboard` observes matching events without consuming them.
- `GrabKeyboard` consumes all key events and suppresses normal dispatch,
  including Caps Lock, Num Lock, and Scroll Lock state changes.
- `SetKeyGrabs` replaces the caller's previous grabs. `modifiers` are XKB
  keysyms; `keystrokes` are `(keysym, modifiers)` pairs.
- Grabbed keys do not update normal toggle/modifier state.
- A modifier in `modifiers` that is pressed and released alone is ignored. If
  it is pressed again within the repeat-delay window, the second press is
  handled normally.
- While a grabbed modifier is held, other keys pressed with it are also grabbed.
- `UngrabKeyboard` leaves key grabs active.
- Client disconnect clears all watches and grabs and releases pressed-key
  bookkeeping.
- Sender cleanup must be driven by D-Bus name/connection tracking, not polling.

The exact interface XML should be vendored under `compositor/protocol/` or
`compositor/aqueous/a11y/` and used to drive tests. Do not infer signatures or
key conventions from memory; verify against the at-spi2-core/Mutter reference.

### `org.freedesktop.a11y.PointerLocator`

- `QueryPointer() -> (a{sv} app_data, d rel_x, d rel_y)`
- Signal `PointerPositionChanged()`

Contract details:

- `app_data` keys: `app-dbus-name` (`s`), `toplevel-object-path` (`o`), `pid`
  (`i`).
- Coordinates are relative to the toplevel/shell origin as defined by the
  interface.
- `QueryPointer` schedules exactly one `PointerPositionChanged` after the next
  pointer movement. It is a throttling mechanism: screen readers call
  `QueryPointer` again after receiving the signal.
- Return `org.freedesktop.a11y.UnknownToplevel` for a client surface whose
  application cannot be introspected. Validate the exact fallback behavior for
  compositor/shell-owned surfaces against Orca.

## 1. Manager core and D-Bus transport

Add a new module group under `compositor/aqueous/a11y/`:

| File | Responsibility |
| --- | --- |
| `Manager.zig` | Lifecycle, bus-name ownership, configuration, status, integration with `Server`. |
| `DbusTransport.zig` | `sd-bus` connection, vtables, event-loop integration, sender tracking, access checks. |
| `KeyboardMonitor.zig` | Watchers, grabs, modifier matching, pressed-key state, `KeyEvent` emission. |
| `PointerLocator.zig` | `QueryPointer`, coordinate conversion, one-shot motion notifications. |
| `AppResolver.zig` | PID/window-to-AT-SPI identity resolution and cache. |
| `types.zig` | Pure matching/state-machine logic with unit tests. |

### Lifecycle

- Add an `a11y: a11y.Manager` field to `Server.zig`.
- Initialize after the Wayland event loop exists and before `wl_server.run()`.
- Deinitialize before seat/input teardown so watchers and grabs are released
  cleanly.
- Add an `a11y` log scope in `main.zig`.
- Add a startup option such as `--no-a11y-manager` for tests and nested
  sessions.

### Event-loop integration

- Use `sd_bus_get_fd`, `sd_bus_get_events`, and `sd_bus_get_timeout` with the
  wlroots event loop (`addFd`/timer) rather than a blocking GLib loop.
- Process bus messages in bounded batches and flush queued replies/signals.
- Do not make synchronous D-Bus calls from keyboard/pointer or method
  callbacks.
- Keep signal emission bounded. If the bus cannot keep up, log and apply a
  defined backpressure policy rather than blocking input or allocating
  without bound.

### Ownership and nested sessions

- A production Aqueous session owns `org.freedesktop.a11y.Manager` on the
  session bus.
- Do not steal the name from another compositor. Match the reference
  replacement flags and log if ownership fails.
- Nested/test sessions must use a private `DBUS_SESSION_BUS_ADDRESS` or disable
  the manager. Never let a nested compositor claim the user's production bus
  name or observe the host session's keys.
- On name loss or session-bus disconnect, clear all watchers/grabs and stop
  emitting signals.

### Access policy

Keyboard observation and grabs are keylogger-equivalent capabilities.

- Require same-UID, same-session D-Bus credentials.
- Permit keyboard monitoring only when accessibility support is enabled for
  the session.
- Keep authorization policy in one module, separate from input state.
- Support a configurable allowlist for trusted screen-reader clients, or at
  minimum log the PID/executable of every client that watches or grabs keys.
- Do not emit events when no authorized watcher is present.

### Bounds and diagnostics

- Bound watchers, grab entries, and queued D-Bus output. Reject excess calls
  with D-Bus errors.
- Log manager enable/disable, name ownership changes, watcher connect/disconnect,
  grab changes, and pointer-query failures at a useful debug level.
- Expose status through the shell state stream and/or a CLI command; do not
  expose raw key data in status.

## 2. Keyboard integration

The a11y decision must happen before XKB state mutation. Because
`group.state.notifyKey()` emits `events.key` and then updates XKB state,
consuming a key inside the existing post-state `handleKey()` path is too late
for toggle suppression.

### Hook point

- Add a pre-dispatch gate in `KeyboardGroup` before calling
  `group.state.notifyKey()`.
- Build a key snapshot from the active group state without mutating it:
  hardware keycode, XKB keysym, Unicode character or `0`, current modifier
  mask, and press/release state.
- Ask `KeyboardMonitor` whether the event is watched and/or grabbed.
- Emit `KeyEvent` to matching watchers before normal routing.
- For non-grabbed events, continue through the existing `notifyKey()` path
  unchanged.
- For grabbed events, mark the event as a11y-consumed, set `update_state` so
  XKB toggle/modifier state does not change, and prevent normal routing in
  `handleKey()`:
  - no built-in bindings,
  - no policy chords,
  - no Xwayland/input-method grab,
  - no focused-client delivery.

`wlr_keyboard_notify_key()` still emits `events.key` before updating XKB state.
The plan must therefore pass the "consumed by a11y" decision into the key
handler explicitly (for example through a transient field on `KeyboardGroup`
set around the synchronous `notifyKey()` call) rather than re-deriving it after
the event.

### Consumer and release rules

Add an `.a11y_grab` consumer decision and record it for the pressed keycode.
Release behavior must follow the press decision:

- Press passed, then grab starts: release follows the original consumer and
  updates state normally. Do not leave a client or modifier stuck because a
  grab appeared while a key was held.
- Press grabbed, then ungrab: release remains consumed. The application never
  saw the press and must not receive a bare release.
- Grab starts while modifiers are held: releases of keys delivered before the
  grab remain normal so XKB cannot stay stuck with a depressed modifier.
- A grabbed modifier's first press/release is swallowed; a second press within
  the repeat-delay window is processed normally per the interface contract.
- `SetKeyGrabs` replaces the caller's grab set atomically.
- `UngrabKeyboard` only clears `GrabKeyboard`; key grabs remain active.
- Client disconnect clears state; if a key press was already swallowed, its
  release stays swallowed.

### Grouping and multi-device behavior

`KeyboardGroup.processKey()` coalesces duplicate keycodes across physical
keyboards and `group.pressed` tracks counts. Decision: `WatchKeyboard` reports
the group-coalesced logical key stream that the rest of the compositor sees.
Physical keyboards, virtual/on-screen keyboards and other accessibility input
devices on the seat are treated as one keyboard device; no per-device
observation tap is planned. This matches grabs and XKB state. Tests cover two
keyboards pressing the same key and physical/virtual keyboard combinations.

### Multi-seat behavior

`KeyboardMonitor` has no seat argument. Decision: accessibility is defined for
Aqueous's single default seat. Pointer queries use that seat, and keyboard
monitoring/grabs apply only to its shared logical keyboard stream. Additional
seats created through `aqueous_input_manager_v1` are outside accessibility
support; no seat-aware extension is planned. Document and test this boundary.

### Other edge cases

- Keymap/layout changes while keys are held.
- Caps Lock, Num Lock, and Scroll Lock suppression.
- Virtual keyboards and synthesized releases on device removal.
- Lock screen: monitoring remains available while locked, subject to access
  policy, because Orca must operate on the lock screen.
- Input-method and Xwayland grabs: a11y grabs take precedence for grabbed keys;
  non-grabbed events preserve existing behavior.
- No watchers/grabs: the input path must take a cheap fast path with no
  allocation and no behavior change.

## 3. Pointer locator and application identity

### AppResolver

`QueryPointer` needs the AT-SPI application bus name and, where possible, the
toplevel accessible object path. The compositor knows a Wayland client PID but
does not know its AT-SPI object identity.

Add `AppResolver.zig` with this design:

1. Connect lazily to the accessibility bus using the address returned by
   `org.a11y.Bus.GetAddress`.
2. Enumerate the AT-SPI registry's application roots and map process IDs to
   AT-SPI application D-Bus names.
3. Discover toplevel accessible objects by matching window title, app ID, and
   accessible extents/children. Cache per `Window.Ref`/PID.
4. Invalidate on title/app-id changes, map/unmap/destroy, client exit, and
   AT-SPI application disappearance.
5. Run registry enumeration off the input/D-Bus method path and return cached
   information. Never block `QueryPointer` on accessibility-tree traversal.
6. Keep the resolver optional: if the accessibility bus or registry is absent,
   the compositor still runs and the manager reports unavailable status.

The implemented fallback is an honest partial result:

- return a unique `app-dbus-name` + `pid` without `toplevel-object-path` when
  the toplevel is ambiguous or its tree is incomplete;
- return `pid` only when application identity is not unique;
- never return a guessed object path.

Explicit registration remains available for cooperating GTK/Pearl windows while
the bounded registry fallback handles other applications. Real-toolkit Orca
acceptance is still needed to validate heuristic coverage, not to permit a
wrong path.

### Hit-testing and coordinates

Use the current pointer position and `Scene.at()` to resolve the surface under
the pointer:

- managed windows, including subsurfaces, popups, CSD, and Xwayland windows;
- layer-shell, shell, and lock surfaces owned by Pearl or an application;
- overview/switcher deck cards, which are compositor clones rather than live
  surfaces;
- compositor-owned desktop regions with no client application.

Resolve the hit to the toplevel and convert layout coordinates into the
toplevel/shell coordinate space using existing scene/surface projection logic.
Account for output offsets, scaling, transforms, and nested surface positions.
Define the intended behavior for:

- pointer over overview/switcher cards (identify the represented window or the
  shell surface);
- pointer over the compositor's own overlay regions with no client;
- Xwayland surfaces whose AT-SPI identity is unavailable.

For a client surface whose application cannot be introspected, follow the
validated `UnknownToplevel` behavior. For compositor/shell desktop regions,
return empty `app_data` and the documented desktop-relative coordinates.

### One-shot position changes

- Track senders that called `QueryPointer`.
- On the next actual pointer movement after replying, emit
  `PointerPositionChanged` once to each requester, then remove it.
- Hook relative/absolute cursor motion and any programmatic warp that changes
  pointer position. Ignore no-op motion and events suppressed by pointer
  constraints unless testing shows Orca needs them.
- Ensure the `QueryPointer` reply is queued before the signal.
- Do not emit continuously; another `QueryPointer` is required to arm the next
  signal.

## 4. Session environment and Orca lifecycle

Aqueous must make the accessibility stack reachable by children and session
services.

### Environment

Update:

- `packaging/aqueous-wm.sh`
- `packaging/aqueous-init`
- `packaging/uwsm/env-aqueous`

Required behavior:

- Set `GTK_A11Y=atspi` by default when unset; respect an explicit override.
- Do not force `GTK_A11Y=none`.
- Do not set `NO_AT_BRIDGE`.
- Query/activate `org.a11y.Bus`, obtain its address, and export
  `AT_SPI_BUS_ADDRESS` once available. Failure must not abort session startup.
- Propagate `WAYLAND_DISPLAY`, `XDG_CURRENT_DESKTOP`, `AT_SPI_BUS_ADDRESS`,
  `GTK_A11Y`, and related variables to systemd user services and D-Bus
  activation using the existing uwsm/non-uwsm paths.
- Do not perform accessibility startup in nested/test sessions unless
  explicitly requested.

### Screen-reader process owner

Pick one owner for the session's Orca process. Recommended:

- A small session helper/service started by both uwsm and non-uwsm session
  paths.
- Starts `orca --replace` when screen-reader support is enabled.
- Stops only the instance it started.
- Leaves Orca running across lock/unlock.
- Coordinates with the greeter's existing optional Orca launch so login does
  not create duplicate processes.
- Restarts Orca with bounded backoff after a crash while enabled.
- Never auto-starts Orca in nested/test sessions.

The compositor should own the D-Bus manager name, not the Orca process
lifecycle.

### Preference source

Add an `[accessibility]` configuration policy alongside the existing color
filter keys, for example:

```toml
[accessibility]
screen_reader = "auto"  # auto | enabled | disabled
```

Proposed semantics:

- `enabled`: start in a real session regardless of external status.
- `disabled`: do not start, and reject keyboard monitoring/grab requests.
- `auto`: follow the standard accessibility status/GSetting and only start
  when enabled.

Define one source of truth before implementation. Aqueous config, Pearl
settings, and GSettings must not independently launch Orca.

### Status

Expose enough information for settings and diagnostics:

- a11y manager active/unavailable/disabled;
- keyboard monitoring enabled;
- keyboard grab active;
- watcher and pointer-requester counts;
- screen-reader policy and owned-process state.

Prefer additive shell-state fields and/or `aqueousctl accessibility status`
over a new ad hoc control protocol.

## 5. Semantic state for compositor-owned UI

Overview and switcher are drawn by Aqueous and are not GTK widgets. Publish
enough ordered semantic state for Pearl to build an accessible representation
or issue live announcements.

### Overview

Add to the shell state:

- ordered card window IDs in visual/navigation order;
- selected window/index;
- presentation kind (`overview` or switcher deck);
- a selection serial that advances on every selection change.

Existing `session.overview_output` and `session.overview_window` remain
authoritative. Every keyboard, pointer-hover, command, timeout, or validation
change that alters selection must dirty `ShellManager` and produce a delta.

### Window switcher

Add:

- ordered ring window IDs for the active workspace/global switcher;
- selected index (existing position/total remain);
- ensure `switcher_serial` advances for every selection change.

Export the current ring from `WindowSwitcher.reconcile()`/`step()` rather than
reconstructing order from window lists.

### Pinboard and transient overlays

- Pinboard: expose pinned window and per-seat shown state if Pearl needs to
  represent it. The pinned window itself is already a normal accessible client
  while shown.
- Snap overlay, drag overlay, and bell/visual effects are input-inert
  decorations. They should not take focus or appear as interactive accessible
  objects; resulting focus/workspace changes are reported through normal shell
  state.
- Compositor border decorations are non-interactive. Shell-drawn decorations
  are owned by Pearl and remain part of Pearl's accessibility work. If Aqueous
  ever draws interactive titlebar controls, they need their own semantic bridge.

### Direct actions

If an accessible list needs direct activation rather than announcement only,
add typed commands such as:

- `overview.select` by window ID;
- `switcher.select` by window ID;
- `overview.activate` / `overview.cancel` aliases if needed.

Preserve existing `window.activate` and `overview.hide` behavior and apply the
same lock/policy restrictions. Update:

- `ShellCommand.zig`
- `ShellCommands.zig`
- `IpcProtocol.zig`
- `IpcServer.zig`
- `protocol/aqueous-shell-v1.md`
- `protocol/aqueous-shell-v1.schema.json`
- `protocol/aqueous-ipc-v1.md` and schema if the socket transport exposes the
  new commands/fields.

The shell schema is additive within schema 1; advertise the new capability
explicitly if consumers must feature-detect it.

## 6. Configuration, CLI, and documentation

- Extend `compositor/aqueous/wm/config/wm.zig` with accessibility policy
  fields, validation, and reload tests.
- Apply runtime policy changes to the a11y manager and session helper.
  Disabling accessibility must release grabs immediately.
- Add status/commands to `aqueousctl` and the IPC protocol if the shell state
  stream alone is insufficient.
- Document the D-Bus interfaces, security model, nested-session behavior,
  app-identity limitations, and shell state fields under `compositor/doc/`.
- Update `aqueous.1.scd` for any new startup options or configuration keys.
- Update the shell protocol documentation and JSON schema for state additions.

## 7. Tests

### Unit tests

Test the pure a11y state machine without a running compositor:

- watch without grab;
- `GrabKeyboard` all-key suppression;
- `SetKeyGrabs` replacement;
- modifier and keystroke matching;
- modifier double-press timing;
- toggle-state suppression;
- release after ungrab;
- release after client disconnect;
- grab starting while a key is held;
- keymap/layout changes;
- multiple devices and multiple seats;
- no-watcher fast path.

### Private-bus integration tests

Start a private session bus and accessibility bus, run Aqueous with the manager
enabled, and connect a test client that exercises the D-Bus interfaces:

- verify method replies, errors, and exact signal payloads;
- verify watch vs. grab behavior for keys and modifiers;
- verify Caps Lock/Num Lock state changes are suppressed when required;
- verify sender disconnect cleans up grabs;
- verify `QueryPointer` data and one-shot `PointerPositionChanged` timing;
- verify nested sessions cannot claim the production bus name.

### AT-SPI/GTK integration

Run a small GTK4 test application with a known accessible tree, expose it
through the accessibility bus, and verify:

- PID-to-application mapping;
- toplevel object-path resolution;
- pointer coordinates under scaling, rotation, and multiple outputs;
- popup/subsurface/CSD cases;
- behavior when the application has no AT-SPI bridge.

### Compositor UI state

- Overview selection changes emit deltas with ordered cards and serial.
- Switcher selection changes emit deltas with ordered ring and serial.
- Direct select/activate commands obey lock/policy rules.
- Announcement-relevant state ordering is stable and deduplicated.

### Real Orca acceptance

Add an optional acceptance script that runs Orca and speech-dispatcher if
installed (skip cleanly otherwise). Verify:

- focus changes are read in Pearl and a GTK test application;
- Orca keyboard commands and grabs work;
- typing and modifier state are not corrupted;
- pointer review queries the compositor and follows pointer movement;
- overview/switcher selection is announced through the shell;
- lock/unlock and greeter/session handoff work;
- Caps Lock/Num Lock state remains correct.

### Regression

- With no accessibility client, existing input behavior and latency are
  unchanged.
- Existing focus, overview, switcher, lock, input-method, Xwayland grab, and
  keyboard tests still pass.
- Nested/test sessions remain isolated.

## 8. Suggested sequencing

1. **Contract spike**
   - Vendor the interface XML/reference contract.
   - Validate keycode, keysym, Unicode, modifier-mask, grab, and pointer
     semantics with a fake client and, if available, Orca.
   - Confirm the AppResolver fallback and the single-seat group-level keyboard
     reporting.
2. **Manager core and session environment**
   - D-Bus transport, name ownership, event-loop integration.
   - Access policy, sender cleanup, status.
   - Accessibility environment in session wrappers.
3. **Keyboard monitor**
   - Watches, grabs, modifier double-press, toggle suppression.
   - Pre-`notifyKey()` integration and release rules.
   - Unit/private-bus tests.
4. **Pointer locator**
   - Scene hit-testing, coordinate conversion, one-shot motion signals.
   - AppResolver and cancellation/invalidation.
5. **Shell semantic state**
   - Ordered overview/switcher state, selection serials, direct commands.
   - Schema/docs/tests; Pearl can then expose/announce the state.
6. **Orca lifecycle and settings**
   - Session helper/service, single-owner startup, config, status, greeter
     handoff.
7. **Hardening and acceptance**
   - Lock screen, single-seat boundary, nested sessions, scaled/rotated outputs,
     real-Orca acceptance, documentation.

## 9. Open decisions and risks

- **Application/toplevel identity (decided):** lazy PID/app/toplevel resolution
  and the conservative ambiguous-result fallback are implemented. Real GTK4
  and optional Qt6 probes exercise the resolver; Qt's depth-one filler role and
  application-level `AccessibleId` precedence are supported. Electron and
  other bridges use the same conservative fallback and remain unmeasured.
- **Access control (decided):** keep same-UID, same-session,
  monitoring-enabled access with bounded caller PID/UID/session/executable
  logging; no configurable allowlist is added until a concrete requirement
  exists.
- **Key reporting granularity (decided):** all keyboards on the single seat are
  treated as one logical keyboard device using the group-coalesced stream; no
  per-device event tap is planned.
- **Grab edge cases (decided):** XOR of pre-grab held keys, modifier
  double-press, swallowed releases, sender disconnect and device teardown are
  covered by unit and private-bus tests.
- **Multi-seat (decided):** accessibility targets the single default seat;
  additional protocol seats are outside the accessibility contract. See
  [accessibility-completion-plan.md](accessibility-completion-plan.md).
- **Session ownership (decided):** `aqueous-a11y-session` owns only the Orca
  process it starts, follows the runtime policy file, publishes bounded owner
  state, uses `--replace` for greeter handoff and survives lock/unlock. The
  compositor never manages Orca.
- **Compositor UI coordinates (decided):** overview/switcher cards map through
  the card rectangle into the represented window; compositor-only regions use
  the desktop fallback. Pinboard remains owned by `aqueous-pinboard-v1`.
- **Preference synchronization (decided):** the compositor's runtime policy
  file is authoritative during a real session; the owner falls back to wrapper
  environment/GSettings only for startup before the file exists.
