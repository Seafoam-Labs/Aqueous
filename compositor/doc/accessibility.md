# Native accessibility support

Aqueous exposes `org.freedesktop.a11y.Manager` at
`/org/freedesktop/a11y/Manager` on the session bus. The vendored contract is
`protocol/org.freedesktop.a11y.xml`, verified against GNOME Mutter's
`data/dbus-interfaces/org.freedesktop.a11y.xml`.

## Keyboard monitor

`org.freedesktop.a11y.KeyboardMonitor` implements `WatchKeyboard`,
`UnwatchKeyboard`, `GrabKeyboard`, `UngrabKeyboard`, and `SetKeyGrabs`.
Watchers receive targeted `KeyEvent(b released, u state, u keysym, u unichar,
q keycode)` signals without consuming input. Grab-all and matching key grabs
suppress normal compositor/client routing and XKB state updates. The input
stream is the default seat's keyboard-group-coalesced logical stream: physical
keyboards, virtual/on-screen keyboards and other accessibility input devices
on that seat are treated as the same keyboard device. It is not a
per-physical-device tap, and events from other protocol-created seats are not
delivered to accessibility watchers or grabbed by the accessibility manager.

`SetKeyGrabs` replaces only the calling sender's previous lists. A grabbed
modifier's first press/release is consumed; a second press inside the repeat
delay is processed normally. While that modifier is held, matching chords are
also consumed. Press decisions are retained for the matching release across
ungrab, layout changes, sender disconnect and device teardown. Removing a
keyboard while a key is held emits the corresponding logical release.
`UngrabKeyboard` does not remove per-key grabs. Two physical keyboards sharing
a group coalesce duplicate keycodes into one logical press/release; virtual
keyboards retain independent keymaps and modifier state by design, while their
events and grabs flow through the same default-seat accessibility stream.
Protocol-created seats other than the default seat are ignored by the
accessibility monitor.

Keyboard observation is keylogger-equivalent. Callers must have same-UID,
same-session credentials and the session must have accessibility monitoring
enabled. Decision: keep this policy and do not add a configurable executable
allowlist until a concrete requirement emerges. The manager logs bounded caller
PID/UID/session metadata and the resolved `/proc/<pid>/exe` (up to 511 bytes,
otherwise `exe=unknown`) when readable, but never logs key payloads. Sender
removal is driven by D-Bus `NameOwnerChanged`, not polling.
There are bounded sender, grab, pressed-key, pointer-requester, and queued
signal limits; signals are dropped with a diagnostic under backpressure rather
than blocking input.

## Pointer locator

`org.freedesktop.a11y.PointerLocator.QueryPointer` returns `a{sv}` application
data plus relative x/y doubles. Supported keys are `app-dbus-name` (`s`),
`toplevel-object-path` (`o`), and `pid` (`i`). A successful query arms exactly
one `PointerPositionChanged` signal for the next actual pointer position change;
the caller must query again to arm another. No-op motion and constrained
movement do not emit it.

Pointer queries use the single/default seat; no seat-aware extension is
planned, and additional protocol-created seats are outside accessibility
support. The resolver never traverses AT-SPI on the input path. It lazily uses a
non-empty `AT_SPI_BUS_ADDRESS`, or asynchronously calls `org.a11y.Bus.GetAddress`
on the approved session bus. It enumerates the registry root with
`org.a11y.atspi.Accessible.GetChildren`, maps application bus names to PIDs,
and traverses a bounded accessible tree using title/app-ID metadata and exact
extents as a tie-breaker. Results are cached per window and invalidated on
metadata, lifecycle, and AT-SPI disappearance changes. The hermetic suite also
holds a resolver reply open to verify a stalled AT-SPI tree never blocks input.

`QueryPointer` only reads that cache. An ambiguous or incomplete toplevel match
returns `app-dbus-name` plus `pid` without `toplevel-object-path`; if application
identity itself is not unique, it returns only `pid`. Explicit registration by
cooperating clients remains available. If a client surface has neither a usable
PID nor registered identity, it returns
`org.freedesktop.a11y.UnknownToplevel`. Compositor-only desktop regions return
empty application data and layout-relative coordinates. Overview/switcher
cards map the pointer through the card's visual rectangle into the represented
window's geometry and resolve that window's identity; if its identity is
unavailable the result follows the same `UnknownToplevel` behavior as the live
window. The overview backdrop and other compositor-only regions use the
shell/desktop fallback rather than inventing an object path.

## Application-resolver coverage and limitations

`scripts/test-a11y-gtk.py` exercises real accessibility trees against a private
headless session and private AT-SPI bus:

- GTK4: toplevel identity (`app-dbus-name`, `pid`, `toplevel-object-path`),
  distinct modal dialog path, GTK CSD, popover reporting application+PID with
  popup-root-relative coordinates and no guessed toplevel path, title metadata
  changes, no-bridge PID-only fallback, output scales `1`, `1.25`, `1.5`, `2`,
  rotations, two outputs, minimize/restore, workspace moves, registry loss
  invalidation and registry restart for new clients. Existing GTK clients do
  not re-register themselves after the accessibility registry disappears; they
  remain on the conservative fallback until recreated.
- Optional Qt6 Widgets probe: a real Qt top-level QWidget reports AT-SPI role
  `filler` (20) at depth one and a widget `AccessibleId` such as
  `QApplication.QWidget`. The resolver accepts a depth-one filler as a toplevel
  candidate and prefers the matching application-level `AccessibleId`; nested
  fillers remain ordinary containers. The probe skips cleanly when Qt6 Widgets
  development files are unavailable.
- Conservative fallbacks: ambiguous or incomplete trees return
  application+PID or PID only; unknown roles never become path evidence;
  popup surfaces do not inherit their parent's toplevel path; X11
  override-redirect surfaces return `UnknownToplevel`; subsurfaces share the
  toplevel root and resolve through their owning window.
- Electron and other AT-SPI bridges are not part of the measured automated
  matrix. They use the same bounded matching and conservative fallback.

## Pinboard semantic state

Pinboard state remains owned by `aqueous-pinboard-v1`. Pearl's shell consumes
that protocol for dock/bar accessible names and commands, so no additional
shell semantic-state fields are published; snap, drag and bell overlays remain
input-inert and absent from accessible semantics.

## Cursor color inversion

`[accessibility] cursor_invert = true` in `wm.toml` inverts the cursor sprite's
own straight RGB colors while preserving its alpha, shape and hotspot. It
applies to XCursor theme images, animated frames, client cursor surfaces and
buffer cursors on every seat and tablet tool, and changes live on config
reload. Transparent pixels and the desktop behind the cursor are unchanged.
The hardware cursor path stays enabled: inversion is baked into the rendered
cursor buffer, with the same operation applied by the software cursor path.

## Policy, sessions, and status

`[accessibility] screen_reader` accepts `auto`, `enabled`, and `disabled` in
`wm.toml`; the default is `disabled`. `auto` follows the session's sampled
GNOME screen-reader state;
`enabled` permits monitoring; `disabled` immediately clears watches, grabs,
and pointer requesters. In a real session the compositor also publishes the
policy at `$XDG_RUNTIME_DIR/<instance>/a11y-screen-reader-policy`; the session
owner follows that file at runtime so disabling stops only its own Orca
process, and re-enabling can start it again without restarting the unit. The
session wrappers default `GTK_A11Y=atspi` only when it is unset, preserve
explicit overrides, do not set `NO_AT_BRIDGE`, and nonfatally activate
`org.a11y.Bus` to obtain `AT_SPI_BUS_ADDRESS`.

Nested and test sessions never claim the production manager name or observe
the host keyboard by default. An explicit `AQUEOUS_A11Y_SESSION=1` opt-in also
requires `AQUEOUS_A11Y_BUS_ADDRESS` naming a private bus. A non-nested manager
may use `DBUS_SESSION_BUS_ADDRESS` only when `AQUEOUS_A11Y_PRODUCTION=1`;
otherwise it requires an explicit `AQUEOUS_A11Y_BUS_ADDRESS`. There is no
implicit user-bus fallback. `-no-a11y-manager` disables the integration
completely. The optional session service owns only the Orca process it starts;
the compositor does not manage Orca itself.

The shell session entity exposes `a11y_manager`, `a11y_monitoring_enabled`,
`a11y_grab_active`, `a11y_watcher_count`, `a11y_pointer_requester_count`,
`a11y_screen_reader` and `a11y_screen_reader_owner`. These are diagnostics only
and contain no raw key data. `a11y_screen_reader_owner` reports the session
owner's last bounded state (`disabled`, `starting`, `running`, `backoff`,
`gave_up`, `unavailable`, or `stopped`) from
`$XDG_RUNTIME_DIR/<instance>/a11y-screen-reader-owner`; a missing or invalid
file is reported as `unavailable`. The compositor watches the runtime instance
directory with inotify, reads the file only when it changes, and dirties the
shell state only on a transition. The watch is gated: it exists only while
accessibility monitoring is allowed and enabled (policy `enabled`, or `auto`
with session opt-in). When accessibility is disabled or `-no-a11y-manager` is
used, no inotify descriptor or watch is held and the state stays `unavailable`.
There is no periodic owner poll. The same state is available through the
existing shell snapshot/watch IPC stream; no separate control protocol is
required.

## Verification

The accessibility tests use private headless sessions and private D-Bus /
AT-SPI/speech buses; they never regard the host session bus, display or
physical input devices:

```sh
zig build test-a11y
zig build test-a11y-atspi
zig build -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-integration -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-gtk -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-orca -Dinput-activity-testing=true -Doptimize=safe
bash packaging/tests/test-a11y-session.sh
```

`test-a11y-gtk` skips cleanly without GTK4 development files or AT-SPI helper
tools, and runs its Qt6 probe only when Qt6 Widgets development files exist.
`test-a11y-orca` skips cleanly without Orca, speech-dispatcher or GTK4; see
[session acceptance](accessibility-session.md#acceptance) for its speech
capture mechanism and manual checklist.
