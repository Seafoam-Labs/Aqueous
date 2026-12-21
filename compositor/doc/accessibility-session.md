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
back to `AQUEOUS_SCREEN_READER=auto|enabled|disabled` (default `auto`) when
the compositor has not written it. Session wrapper startup continues to use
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
