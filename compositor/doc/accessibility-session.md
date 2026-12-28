# Aqueous accessibility session

This document describes the session-environment and Orca-lifecycle part of the
screen-reader support plan. It does not change compositor configuration or the
compositor's D-Bus manager.

## Environment

The session component installs `aqueous-a11y-env.sh`, which is sourced by
`aqueous-wm`, `aqueous-init`, and the uwsm `env-aqueous` file.

- In a real session, `GTK_A11Y=atspi` is exported only when `GTK_A11Y` is
  unset. An existing value, including an empty value, `none`, or `test`, is
  preserved. `NO_AT_BRIDGE` is never set by Aqueous.
- Nested sessions (`AQUEOUS_NESTED=1`) and test sessions
  (`AQUEOUS_TEST_SESSION=1` or `AQUEOUS_TEST=1`) do not query the accessibility
  bus or change `GTK_A11Y` by default. Setting `AQUEOUS_A11Y_SESSION=1` is the
  explicit opt-in for an isolated accessibility test session.
- When `AT_SPI_BUS_ADDRESS` is unset or empty, the helper calls
  `org.a11y.Bus.GetAddress` on `/org/a11y/bus`. Calling the well-known D-Bus
  name activates `org.a11y.Bus` when its service is installed. The returned
  address is exported as `AT_SPI_BUS_ADDRESS`. Bus/query failure is non-fatal;
  when no non-empty override was supplied, an empty value is exported rather
  than leaving the variable unset. An explicitly supplied non-empty address is
  preserved.
- `aqueous-init` publishes `WAYLAND_DISPLAY`, `XDG_CURRENT_DESKTOP`,
  `AT_SPI_BUS_ADDRESS`, `GTK_A11Y`, and the screen-reader policy/session
  markers through `uwsm finalize`, through
  `dbus-update-activation-environment --systemd`, or through
  `systemctl --user import-environment`, matching the existing fallback path.
  Isolated sessions do not publish these accessibility values unless the
  explicit opt-in is present.

## Orca owner

`aqueous-a11y.service` runs `aqueous-a11y-session` as a user service. Both the
uwsm and non-uwsm branches of `aqueous-init` start this same unit; there is no
second target-based Orca launcher. The unit is `PartOf=graphical-session.target`,
so logout stops it, while locking and unlocking do not stop it.

The compositor publishes `[accessibility] screen_reader` as
`$XDG_RUNTIME_DIR/<instance>/a11y-screen-reader-policy` in a real session.
The running owner reads that file as the runtime source of truth and falls
back to `AQUEOUS_SCREEN_READER=auto|enabled|disabled` (default `disabled`)
when the compositor has not written it. Session wrapper startup continues to use
`AQUEOUS_SCREEN_READER` and the sampled GSettings value so a stale file from
an earlier compositor instance cannot alter environment propagation.

- `enabled` starts Orca in a real session regardless of the external setting.
- `disabled` never starts it.
- `auto` starts it only when the session's sampled accessibility state
  (`AQUEOUS_A11Y_ENABLED`, derived from
  `org.gnome.desktop.a11y.applications screen-reader-enabled` by the session
  wrappers) is enabled. If no sampled state is present, the owner queries
  GSettings directly; missing GSettings or schema data leaves auto mode
  disabled.

For an isolated/nested/test session, both `AQUEOUS_A11Y_SESSION=1` and an
enabled (or enabled-by-auto) policy are required. Orca is optional: if it is
not installed, the owner exits without affecting the session.

The owner starts only `orca --replace` and retains that child PID. `--replace`
provides the handoff with the greeter's optional Orca launch instead of
starting a competing reader. The owner never uses `pkill`, `killall`, or a
process-name match to stop Orca. Stopping the service terminates only its own
child/process group. A clean Orca exit is honored; crashes use backoff delays
of 1, 2, 4, 8, 16, and 30 seconds. After six restart delays, a seventh
consecutive failure stops the owner. A stable run of at least 60 seconds resets
the sequence. While the policy is enabled the owner polls the runtime policy
(and, for `auto`, its sampled state or GSettings fallback) and stops only its
own Orca process when support is disabled. While disabled it stays idle so
re-enabling the policy starts Orca without restarting the service.

The owner publishes its bounded process state at
`$XDG_RUNTIME_DIR/<instance>/a11y-screen-reader-owner` using mode `0600`,
atomic replacement and symlink rejection (an existing symlink is removed, never
followed). Valid states are `disabled`, `starting`, `running`, `backoff`,
`gave_up`, `unavailable` and `stopped`. The compositor watches the runtime
instance directory with inotify, reads the file only on relevant filesystem
events (atomic rename, in-place write or deletion), and dirties the shell state
only when the state changes, exposing it as `a11y_screen_reader_owner` in the
shell session state. The watch is gated on accessibility being allowed and
enabled, so users without accessibility enabled incur no inotify descriptor or
periodic wakeups and see `unavailable`; enabling the policy starts the watch
immediately. The file contains only the state token; it contains no PID, key
data or other unbounded metadata. A missing, unreadable or unknown value is
reported as `unavailable`.

## Acceptance

Automated acceptance on a private headless stack:

```sh
bash packaging/tests/test-a11y-session.sh
zig build test-a11y
zig build test-a11y-atspi
zig build -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-integration -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-gtk -Dinput-activity-testing=true -Doptimize=safe
zig build test-a11y-orca -Dinput-activity-testing=true -Doptimize=safe
```

`test-a11y-orca` is optional. It skips cleanly when Orca, speech-dispatcher,
GTK4 development files or AT-SPI helper tools are unavailable. Speech capture
uses Orca's line-buffered `--debug-file` transcript and the private
speech-dispatcher daemon; the transcript must show `SPEECH MANAGER: Server
initialized` and `SPEECH OUTPUT`/`SPEECH DISPATCHER: Speaking` entries for the
real GTK accessible names, while the compositor log must show Orca's
`WatchKeyboard` authorization and no accessibility-bus connection failure.
The script also drives GTK focus traversal and typing, modifier grabs, pointer
review and one-shot motion signals, overview/switcher semantic state and direct
actions, and a real lock/unlock cycle with Caps Lock/Num Lock verification.
It never attaches to the host session, accessibility bus, display or physical
input devices.

Manual environment-dependent checklist (record date, Aqueous/Orca versions and
result; no private greeter fixture is included):

- [ ] Real greeter -> login handoff starts a single Orca via `--replace` without
      a duplicate reader or a stale owner state.
- [ ] Lock/unlock and logout keep monitoring/grabs available to the session
      reader and leave Caps Lock/Num Lock and modifier state correct.
- [ ] A physical keyboard, pointer and on-screen/virtual keyboard are all
      observed through the single default-seat accessibility stream.
- [ ] Real speech synthesis announces GTK/AT-SPI focus and actions (the
      automated test relies on Orca debug output and a private
      speech-dispatcher, not audible synthesis).
- [ ] Session policy disable/enable stops and restarts only the owned Orca
      process and visible keyboard monitoring, without compositor restart.
