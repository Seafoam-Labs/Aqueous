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
stream is the keyboard-group-coalesced stream aggregated across seats; it is
not a per-physical-device tap.

`SetKeyGrabs` replaces only the calling sender's previous lists. A grabbed
modifier's first press/release is consumed; a second press inside the repeat
delay is processed normally. While that modifier is held, matching chords are
also consumed. Press decisions are retained for the matching release across
ungrab, layout changes, and sender disconnect. `UngrabKeyboard` does not remove
per-key grabs.

Keyboard observation is keylogger-equivalent. Callers must have same-UID,
same-session credentials and the session must have accessibility monitoring
enabled. The manager logs caller PID/UID/session metadata but never logs key
payloads. Sender removal is driven by D-Bus `NameOwnerChanged`, not polling.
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

Pointer queries use the compositor's default/primary seat until a seat-aware
extension exists. The resolver never traverses AT-SPI on the input path. It lazily uses a
non-empty `AT_SPI_BUS_ADDRESS`, or asynchronously calls `org.a11y.Bus.GetAddress`
on the approved session bus. It enumerates the registry root with
`org.a11y.atspi.Accessible.GetChildren`, maps application bus names to PIDs,
and traverses a bounded accessible tree using title/app-ID metadata and exact
extents as a tie-breaker. Results are cached per window and invalidated on
metadata, lifecycle, and AT-SPI disappearance changes.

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

## Policy, sessions, and status

`[accessibility] screen_reader` accepts `auto`, `enabled`, and `disabled` in
`wm.toml`. `auto` follows the session's sampled GNOME screen-reader state;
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
`a11y_grab_active`, `a11y_watcher_count`, `a11y_pointer_requester_count`, and
`a11y_screen_reader`. These are diagnostics only and contain no raw key data.
The same state is available through the existing shell snapshot/watch IPC
stream; no separate control protocol is required.
