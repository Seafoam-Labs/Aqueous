#!/usr/bin/env bash
# Hermetic tests for accessibility environment setup and the Orca owner.
set -euo pipefail
unset LD_PRELOAD AQUEOUS_A11Y_PRODUCTION

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
base=$(mktemp -d /tmp/aqueous-a11y-test.XXXXXXXX)
trap 'rm -rf -- "$base"' EXIT
mkdir -p "$base/bin" "$base/home" "$base/config" "$base/run"
real_sleep=$(command -v sleep)
export AQUEOUS_TEST_REAL_SLEEP=$real_sleep
real_date=$(command -v date)
export AQUEOUS_A11Y_ENV="$root/packaging/aqueous-a11y-env.sh"
export PATH="$base/bin:/usr/bin:/bin"

cat > "$base/bin/busctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${AQUEOUS_TEST_BUSCTL_LOG:-/dev/null}"
if [ -n "${AQUEOUS_TEST_BUSCTL_ADDRESS:-}" ]; then
    printf 's "%s"\n' "$AQUEOUS_TEST_BUSCTL_ADDRESS"
    exit 0
fi
exit 1
EOF
cat > "$base/bin/gsettings" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${AQUEOUS_TEST_GSETTINGS_LOG:-/dev/null}"
printf '%s\n' "${AQUEOUS_TEST_GSETTINGS_VALUE:-false}"
EOF
cat > "$base/bin/orca" <<'EOF'
#!/bin/sh
printf 'start %s %s\n' "$$" "$*" >> "${AQUEOUS_TEST_ORCA_LOG:-/dev/null}"
case ${AQUEOUS_TEST_ORCA_MODE:-crash} in
    crash) exit 1 ;;
    clean) exit 0 ;;
    run)
        trap 'printf "stop %s\n" "$$" >> "$AQUEOUS_TEST_ORCA_LOG"; exit 0' TERM INT
        while :; do "$AQUEOUS_TEST_REAL_SLEEP" 1; done
        ;;
esac
EOF
cat > "$base/bin/sleep" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${AQUEOUS_TEST_SLEEP_LOG:-/dev/null}"
if [ -n "${AQUEOUS_TEST_STATUS_LOG:-}" ]; then
    cat "${XDG_RUNTIME_DIR:-/nonexistent}/aqueous/a11y-screen-reader-owner" >> "$AQUEOUS_TEST_STATUS_LOG" 2>/dev/null || true
fi
if [ "${AQUEOUS_TEST_FAST_SLEEP:-0}" = 1 ]; then
    exit 0
fi
exec "$AQUEOUS_TEST_REAL_SLEEP" "$@"
EOF
chmod 755 "$base/bin/busctl" "$base/bin/gsettings" "$base/bin/orca" "$base/bin/sleep"

# Environment defaults, overrides, bus activation, and isolated-session guards.
: > "$base/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS='unix:path=/tmp/at-spi-test,guid=test'
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_environment
    [ "$GTK_A11Y" = atspi ]
    [ "$AQUEOUS_A11Y_PRODUCTION" = 1 ]
    [ "$AT_SPI_BUS_ADDRESS" = 'unix:path=/tmp/at-spi-test,guid=test' ]
    [ -z "${NO_AT_BRIDGE+x}" ]
    grep -F 'org.a11y.Bus /org/a11y/bus org.a11y.Bus GetAddress' "$base/busctl.log" >/dev/null
)
: > "$base/busctl.log"
(
    export GTK_A11Y=none AT_SPI_BUS_ADDRESS=unix:path=override
    unset NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=must-not-be-used
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_environment
    [ "$GTK_A11Y" = none ]
    [ "$AT_SPI_BUS_ADDRESS" = unix:path=override ]
    [ ! -s "$base/busctl.log" ]
)
: > "$base/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS=
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_environment
    [ "$GTK_A11Y" = atspi ]
    [ "${AT_SPI_BUS_ADDRESS+x}" = x ]
    [ -z "$AT_SPI_BUS_ADDRESS" ]
    [ -z "${NO_AT_BRIDGE+x}" ]
)
for isolated in nested test; do
    : > "$base/busctl.log"
    (
        unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
        export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
        export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=must-not-be-used
        if [ "$isolated" = nested ]; then export AQUEOUS_NESTED=1; else export AQUEOUS_TEST_SESSION=1; fi
        export AQUEOUS_A11Y_PRODUCTION=1
        . "$AQUEOUS_A11Y_ENV"
        aq_a11y_environment
        [ "$AQUEOUS_A11Y_PRODUCTION" = 0 ]
        [ -z "${GTK_A11Y+x}" ]
        [ -z "${AT_SPI_BUS_ADDRESS+x}" ]
        [ ! -s "$base/busctl.log" ]
    )
done
: > "$base/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=1 AQUEOUS_A11Y_SESSION=1 AQUEOUS_SCREEN_READER=enabled AQUEOUS_A11Y_PRODUCTION=1
    export AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log" AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=explicit
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_environment
    aq_a11y_screen_reader_enabled
    [ "$GTK_A11Y" = atspi ]
    [ "$AQUEOUS_A11Y_PRODUCTION" = 0 ]
    [ "$AT_SPI_BUS_ADDRESS" = unix:path=explicit ]
)
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_SESSION=1 AQUEOUS_A11Y_SESSION=1
    export AQUEOUS_SCREEN_READER=enabled AQUEOUS_A11Y_PRODUCTION=1
    export AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log" AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=test-explicit
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_environment
    aq_a11y_screen_reader_enabled
    [ "$GTK_A11Y" = atspi ]
    [ "$AQUEOUS_A11Y_PRODUCTION" = 0 ]
    [ "$AT_SPI_BUS_ADDRESS" = unix:path=test-explicit ]
)
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=auto AQUEOUS_TEST_GSETTINGS_VALUE=true
    export AQUEOUS_TEST_GSETTINGS_LOG="$base/gsettings.log"
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_screen_reader_enabled
    export AQUEOUS_TEST_GSETTINGS_VALUE=false
    if aq_a11y_screen_reader_enabled; then exit 1; fi
    export AQUEOUS_SCREEN_READER=disabled
    if aq_a11y_screen_reader_enabled; then exit 1; fi
    export AQUEOUS_SCREEN_READER=enabled
    aq_a11y_screen_reader_enabled
)

# The compositor's runtime policy file is authoritative over the startup
# environment and can change while the session owner is running.
mkdir -p "$base/run/aqueous"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=disabled
    export AQUEOUS_A11Y_RUNTIME_POLICY=1
    . "$AQUEOUS_A11Y_ENV"
    if aq_a11y_screen_reader_enabled; then exit 1; fi
    printf 'enabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    aq_a11y_screen_reader_enabled
    printf 'disabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    if aq_a11y_screen_reader_enabled; then exit 1; fi
    printf 'invalid\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    if aq_a11y_screen_reader_enabled; then exit 1; fi
    rm -f "$base/run/aqueous/a11y-screen-reader-policy"
)

# The owner-status writer is bounded, private, atomic and never follows a symlink.
mkdir -p "$base/owner-run"
(
    export XDG_RUNTIME_DIR="$base/owner-run"
    . "$AQUEOUS_A11Y_ENV"
    aq_a11y_write_owner_status running
    [ "$(cat "$base/owner-run/aqueous/a11y-screen-reader-owner")" = running ]
    [ "$(stat -c %a "$base/owner-run/aqueous/a11y-screen-reader-owner")" = 600 ]
    [ "$(stat -c %a "$base/owner-run/aqueous")" = 700 ]
    aq_a11y_write_owner_status invalid
    [ "$(cat "$base/owner-run/aqueous/a11y-screen-reader-owner")" = running ]
    for state in disabled starting running backoff gave_up unavailable stopped; do
        aq_a11y_write_owner_status "$state"
        [ "$(cat "$base/owner-run/aqueous/a11y-screen-reader-owner")" = "$state" ]
    done
    printf 'target\n' > "$base/owner-target"
    rm -f "$base/owner-run/aqueous/a11y-screen-reader-owner"
    ln -s "$base/owner-target" "$base/owner-run/aqueous/a11y-screen-reader-owner"
    aq_a11y_write_owner_status disabled
    [ "$(cat "$base/owner-target")" = target ]
    [ -f "$base/owner-run/aqueous/a11y-screen-reader-owner" ]
    [ ! -L "$base/owner-run/aqueous/a11y-screen-reader-owner" ]
    [ "$(cat "$base/owner-run/aqueous/a11y-screen-reader-owner")" = disabled ]
    XDG_RUNTIME_DIR=relative aq_a11y_write_owner_status running
    [ ! -e relative/aqueous/a11y-screen-reader-owner ]
)

# The uwsm environment file uses the same defaults and isolation rules.
: > "$base/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=uwsm-atspi
    . "$root/packaging/uwsm/env-aqueous"
    [ "$GTK_A11Y" = atspi ]
    [ "$AQUEOUS_A11Y_PRODUCTION" = 1 ]
    [ "$AT_SPI_BUS_ADDRESS" = unix:path=uwsm-atspi ]
    [ -z "${NO_AT_BRIDGE+x}" ]
)
(
    export GTK_A11Y=test AT_SPI_BUS_ADDRESS=unix:path=uwsm-override
    unset NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0
    . "$root/packaging/uwsm/env-aqueous"
    [ "$GTK_A11Y" = test ]
    [ "$AT_SPI_BUS_ADDRESS" = unix:path=uwsm-override ]
)
: > "$base/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=1 AQUEOUS_TEST_BUSCTL_LOG="$base/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=must-not-be-used AQUEOUS_A11Y_PRODUCTION=1
    . "$root/packaging/uwsm/env-aqueous"
    [ "$AQUEOUS_A11Y_PRODUCTION" = 0 ]
    [ -z "${GTK_A11Y+x}" ]
    [ -z "${AT_SPI_BUS_ADDRESS+x}" ]
    [ ! -s "$base/busctl.log" ]
)

# The owner is inert in isolated sessions without the explicit opt-in.
: > "$base/orca.log"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=1 AQUEOUS_SCREEN_READER=enabled
    export XDG_RUNTIME_DIR="$base/isolated-run"
    export AQUEOUS_TEST_ORCA_LOG="$base/orca.log" AQUEOUS_TEST_ORCA_MODE=clean
    "$root/packaging/aqueous-a11y-session"
    [ ! -s "$base/orca.log" ]
    [ ! -e "$base/isolated-run/aqueous/a11y-screen-reader-owner" ]
)

# A missing Orca reports unavailable without starting a reader.
mkdir -p "$base/no-orca-bin" "$base/unavailable-run"
for tool in dirname mkdir mv rm cat; do
    ln -s "$(command -v "$tool")" "$base/no-orca-bin/$tool"
done
ln -s "$real_sleep" "$base/no-orca-bin/sleep"
ln -s "$real_date" "$base/no-orca-bin/date"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/unavailable-run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=enabled
    export PATH="$base/no-orca-bin"
    "$root/packaging/aqueous-a11y-session"
    [ "$(cat "$base/unavailable-run/aqueous/a11y-screen-reader-owner")" = unavailable ]
)

# Runtime policy updates stop and restart only the owned reader while the
# helper remains alive.
printf 'disabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
: > "$base/orca.log"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=auto
    export AQUEOUS_TEST_ORCA_LOG="$base/orca.log" AQUEOUS_TEST_ORCA_MODE=run AQUEOUS_TEST_FAST_SLEEP=0
    rm -f "$base/run/aqueous/a11y-screen-reader-owner"
    owner=
    trap 'if [ -n "$owner" ]; then kill "$owner" 2>/dev/null || true; wait "$owner" 2>/dev/null || true; fi' EXIT
    "$root/packaging/aqueous-a11y-session" &
    owner=$!
    "$AQUEOUS_TEST_REAL_SLEEP" 0.3
    [ ! -s "$base/orca.log" ]
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = disabled ]
    printf 'enabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if [ -s "$base/orca.log" ]; then break; fi
        "$AQUEOUS_TEST_REAL_SLEEP" 0.1
    done
    grep -F 'start ' "$base/orca.log" >/dev/null
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = running ]
    printf 'disabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if grep -F 'stop ' "$base/orca.log" >/dev/null; then break; fi
        "$AQUEOUS_TEST_REAL_SLEEP" 0.1
    done
    grep -F 'stop ' "$base/orca.log" >/dev/null
    kill -0 "$owner"
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = disabled ]
    printf 'enabled\n' > "$base/run/aqueous/a11y-screen-reader-policy"
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if [ "$(grep -c '^start ' "$base/orca.log")" -ge 2 ]; then break; fi
        "$AQUEOUS_TEST_REAL_SLEEP" 0.1
    done
    [ "$(grep -c '^start ' "$base/orca.log")" -ge 2 ]
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = running ]
    kill -TERM "$owner"
    wait "$owner"
    owner=
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = stopped ]
)
rm -f "$base/run/aqueous/a11y-screen-reader-policy"

# A running owner uses --replace and terminates only its own child on stop.
: > "$base/orca.log"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=enabled
    rm -f "$base/run/aqueous/a11y-screen-reader-owner"
    export AQUEOUS_TEST_ORCA_LOG="$base/orca.log" AQUEOUS_TEST_ORCA_MODE=run AQUEOUS_TEST_FAST_SLEEP=0
    owner= unrelated=
    trap 'if [ -n "$owner" ]; then kill "$owner" 2>/dev/null || true; fi; if [ -n "$unrelated" ]; then kill "$unrelated" 2>/dev/null || true; fi' EXIT
    "$root/packaging/aqueous-a11y-session" &
    owner=$!
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if [ -s "$base/orca.log" ]; then break; fi
        "$AQUEOUS_TEST_REAL_SLEEP" 0.1
    done
    [ -s "$base/orca.log" ]
    "$AQUEOUS_TEST_REAL_SLEEP" 30 &
    unrelated=$!
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = running ]
    kill -TERM "$owner"
    wait "$owner"
    owner=
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = stopped ]
    kill -0 "$unrelated"
    kill "$unrelated"
    wait "$unrelated" 2>/dev/null || true
    unrelated=
    grep -F -- '--replace' "$base/orca.log" >/dev/null
    grep -F 'stop ' "$base/orca.log" >/dev/null
)

# Clean exit is honored; crashes use a finite, capped backoff sequence.
: > "$base/orca.log"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=enabled
    rm -f "$base/run/aqueous/a11y-screen-reader-owner"
    export AQUEOUS_TEST_ORCA_LOG="$base/orca.log" AQUEOUS_TEST_ORCA_MODE=clean
    "$root/packaging/aqueous-a11y-session"
    [ "$(grep -c '^start ' "$base/orca.log")" -eq 1 ]
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = stopped ]
)
: > "$base/orca.log"
: > "$base/sleep.log"
: > "$base/status.log"
(
    unset AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export XDG_RUNTIME_DIR="$base/run" AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=enabled
    rm -f "$base/run/aqueous/a11y-screen-reader-owner"
    export AQUEOUS_TEST_ORCA_LOG="$base/orca.log" AQUEOUS_TEST_ORCA_MODE=crash
    export AQUEOUS_TEST_SLEEP_LOG="$base/sleep.log" AQUEOUS_TEST_FAST_SLEEP=1
    export AQUEOUS_TEST_STATUS_LOG="$base/status.log"
    status=0
    "$root/packaging/aqueous-a11y-session" || status=$?
    [ "$status" -eq 1 ]
    [ "$(grep -c '^start ' "$base/orca.log")" -eq 7 ]
    [ "$(cat "$base/run/aqueous/a11y-screen-reader-owner")" = gave_up ]
    printf '1\n2\n4\n8\n16\n30\n' > "$base/expected-backoff"
    cmp "$base/expected-backoff" "$base/sleep.log"
    printf 'backoff\nbackoff\nbackoff\nbackoff\nbackoff\nbackoff\n' > "$base/expected-status"
    cmp "$base/expected-status" "$base/status.log"
)

# Capture both service-manager branches without touching the host session.
run_init_capture() (
    mode=$1
    capture=$2
    init_script=${3:-$root/packaging/aqueous-init}
    a11y_env=${4:-$root/packaging/aqueous-a11y-env.sh}
    export HOME="$base/home" XDG_CONFIG_HOME="$base/config" XDG_RUNTIME_DIR="$base/run"
    export AQUEOUS_SHARE_DIR="$base/no-share" AQUEOUS_SESSION_RUNTIME="$base/no-runtime"
    export AQUEOUS_A11Y_ENV="$a11y_env"
    export PATH=/nonexistent WAYLAND_DISPLAY=wayland-test XDG_CURRENT_DESKTOP=Aqueous
    export AQUEOUS_NESTED=0 AQUEOUS_SOCKET=test-socket
    unset DISPLAY UWSM_FINALIZE_SOCK GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_A11Y_PRODUCTION AQUEOUS_SCREEN_READER AQUEOUS_TEST AQUEOUS_TEST_SESSION
    record() { printf '%s production=%s\n' "$*" "${AQUEOUS_A11Y_PRODUCTION:-unset}" >> "$capture"; }
    busctl() {
        record busctl "$@"
        if [ "$mode" = bus-failure ]; then return 1; fi
        printf 's "%s"\n' 'unix:path=/tmp/at-spi-init'
    }
    systemctl() { record systemctl "$@" "policy=${AQUEOUS_SCREEN_READER:-unset}" "optin=${AQUEOUS_A11Y_SESSION:-unset}"; }
    case $mode in
        uwsm|bus-failure) uwsm() { record uwsm "$@"; } ;;
        dbus|nested-explicit|test-explicit) dbus-update-activation-environment() { record dbus "$@"; } ;;
    esac
    case $mode in
        nested) export AQUEOUS_NESTED=1 ;;
        test) export AQUEOUS_TEST_SESSION=1 AQUEOUS_A11Y_PRODUCTION=1 ;;
        nested-explicit) export AQUEOUS_NESTED=1 AQUEOUS_A11Y_SESSION=1 AQUEOUS_SCREEN_READER=enabled AQUEOUS_A11Y_PRODUCTION=1 ;;
        test-explicit) export AQUEOUS_NESTED=0 AQUEOUS_TEST_SESSION=1 AQUEOUS_A11Y_SESSION=1 AQUEOUS_SCREEN_READER=enabled AQUEOUS_A11Y_PRODUCTION=1 ;;
    esac
    source "$init_script"
)
for mode in uwsm dbus systemctl; do
    capture="$base/init-$mode"
    : > "$capture"
    run_init_capture "$mode" "$capture"
    for key in WAYLAND_DISPLAY XDG_CURRENT_DESKTOP AT_SPI_BUS_ADDRESS GTK_A11Y \
        AQUEOUS_SCREEN_READER AQUEOUS_A11Y_SESSION AQUEOUS_A11Y_PRODUCTION AQUEOUS_NESTED AQUEOUS_TEST_SESSION AQUEOUS_TEST; do
        grep -F "$key" "$capture" >/dev/null
    done
    grep -F 'policy=disabled' "$capture" >/dev/null
    grep -F 'optin=0' "$capture" >/dev/null
    grep -F 'production=1' "$capture" >/dev/null
    grep -F 'aqueous-a11y.service' "$capture" >/dev/null
    ! grep -F 'NO_AT_BRIDGE' "$capture" >/dev/null
done
: > "$base/init-bus-failure"
run_init_capture bus-failure "$base/init-bus-failure"
grep -F 'GTK_A11Y' "$base/init-bus-failure" >/dev/null
grep -F 'policy=disabled' "$base/init-bus-failure" >/dev/null
grep -F 'production=1' "$base/init-bus-failure" >/dev/null
grep -F 'aqueous-a11y.service' "$base/init-bus-failure" >/dev/null
: > "$base/init-nested"
run_init_capture nested "$base/init-nested"
[ ! -s "$base/init-nested" ]
: > "$base/init-test"
run_init_capture test "$base/init-test"
! grep -E 'busctl|AT_SPI_BUS_ADDRESS|GTK_A11Y|AQUEOUS_SCREEN_READER|AQUEOUS_A11Y_SESSION|AQUEOUS_A11Y_PRODUCTION|AQUEOUS_NESTED|AQUEOUS_TEST_SESSION|AQUEOUS_TEST|aqueous-a11y.service' "$base/init-test" >/dev/null
! grep -F 'production=1' "$base/init-test" >/dev/null
grep -F 'production=0' "$base/init-test" >/dev/null
: > "$base/init-nested-explicit"
run_init_capture nested-explicit "$base/init-nested-explicit"
grep -F 'AT_SPI_BUS_ADDRESS GTK_A11Y' "$base/init-nested-explicit" >/dev/null
grep -F 'policy=enabled' "$base/init-nested-explicit" >/dev/null
grep -F 'optin=1' "$base/init-nested-explicit" >/dev/null
grep -F 'production=0' "$base/init-nested-explicit" >/dev/null
! grep -F 'production=1' "$base/init-nested-explicit" >/dev/null
grep -F 'aqueous-a11y.service' "$base/init-nested-explicit" >/dev/null
: > "$base/init-test-explicit"
run_init_capture test-explicit "$base/init-test-explicit"
grep -F 'AT_SPI_BUS_ADDRESS GTK_A11Y' "$base/init-test-explicit" >/dev/null
grep -F 'policy=enabled' "$base/init-test-explicit" >/dev/null
grep -F 'optin=1' "$base/init-test-explicit" >/dev/null
grep -F 'production=0' "$base/init-test-explicit" >/dev/null
! grep -F 'production=1' "$base/init-test-explicit" >/dev/null
grep -F 'aqueous-a11y.service' "$base/init-test-explicit" >/dev/null

# Stable and Git staging both carry the helper and its relocated unit/path.
DESTDIR="$base/stable" PREFIX=/usr "$root/packaging/stage-component.sh" session
test -x "$base/stable/usr/lib/aqueous/aqueous-a11y-session"
test -f "$base/stable/usr/lib/aqueous/aqueous-a11y-env.sh"
grep -Fx 'ExecStart=/usr/lib/aqueous/aqueous-a11y-session' "$base/stable/usr/lib/systemd/user/aqueous-a11y.service" >/dev/null
DESTDIR="$base/git" "$root/packaging/git/desktop-stage.sh" git session
test -x "$base/git/usr/lib/aqueous-git/aqueous-git-a11y-session"
test -f "$base/git/usr/lib/aqueous-git/aqueous-git-a11y-env.sh"
grep -Fx 'ExecStart=/usr/lib/aqueous-git/aqueous-git-a11y-session' "$base/git/usr/lib/systemd/user/aqueous-git-a11y.service" >/dev/null
grep -F 'aqueous-git-a11y.service' "$base/git/usr/bin/aqueous-init-git" >/dev/null
grep -F 'AQUEOUS_A11Y_PRODUCTION' "$base/git/usr/bin/aqueous-init-git" >/dev/null
: > "$base/init-git"
run_init_capture git "$base/init-git" "$base/git/usr/bin/aqueous-init-git" "$base/git/usr/lib/aqueous-git/aqueous-git-a11y-env.sh"
grep -F 'AT_SPI_BUS_ADDRESS' "$base/init-git" >/dev/null
grep -F 'GTK_A11Y' "$base/init-git" >/dev/null
grep -F 'AQUEOUS_A11Y_PRODUCTION' "$base/init-git" >/dev/null
grep -F 'production=1' "$base/init-git" >/dev/null
grep -F 'aqueous-git-a11y.service' "$base/init-git" >/dev/null
(
    export AQUEOUS_A11Y_ENV="$base/git/usr/lib/aqueous-git/aqueous-git-a11y-env.sh"
    export AQUEOUS_NESTED=0 AQUEOUS_SCREEN_READER=enabled AQUEOUS_TEST_ORCA_MODE=clean
    export AQUEOUS_TEST_ORCA_LOG="$base/git-orca.log"
    "$base/git/usr/lib/aqueous-git/aqueous-git-a11y-session"
    grep -F -- '--replace' "$base/git-orca.log" >/dev/null
)

printf '%s\n' 'PASS: accessibility environment, Orca lifecycle, session propagation, and staging'
