#!/usr/bin/env bash
# Regression test for #209: aqueous-wm must forward caller-supplied arguments
# verbatim and keep logging to $XDG_RUNTIME_DIR/aqueous-wm.log. The wrapper
# must not filter or second-guess them; validation is the compositor's job.
set -euo pipefail
unset LD_PRELOAD AQUEOUS_A11Y_PRODUCTION

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
test_root=$(mktemp -d /tmp/aqueous-wm-test.XXXXXX)
trap 'rm -rf "$test_root"' EXIT

mkdir -p "$test_root/bin" "$test_root/home" "$test_root/config" "$test_root/runtime"

# Stub compositor: record argv (one argument per line) and exit with a
# configurable status. Stub systemctl so the real user session is never touched.
cat > "$test_root/bin/aqueous" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$AQUEOUS_TEST_ARGV"
printf '%s\n' "${GTK_A11Y-unset}" "${AT_SPI_BUS_ADDRESS-unset}" "${NO_AT_BRIDGE-unset}" "${AQUEOUS_A11Y_PRODUCTION-unset}" > "$AQUEOUS_TEST_ENV"
echo "stub-aqueous ran"
exit "${AQUEOUS_TEST_STATUS:-0}"
EOF
cat > "$test_root/bin/systemctl" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$test_root/bin/busctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${AQUEOUS_TEST_BUSCTL_LOG:-/dev/null}"
if [ -n "${AQUEOUS_TEST_BUSCTL_ADDRESS:-}" ]; then
    printf 's "%s"\n' "$AQUEOUS_TEST_BUSCTL_ADDRESS"
    exit 0
fi
exit 1
EOF
chmod 755 "$test_root/bin/aqueous" "$test_root/bin/systemctl" "$test_root/bin/busctl"

# Relocate the absolute packaged paths exactly like packaging/stage-component.sh
# does, pointing the compositor at the stub. Everything else runs unmodified.
sed -e "s|/usr/bin/aqueous-init|$test_root/bin/aqueous-init|g" \
    -e "s|/usr/bin/aqueous |$test_root/bin/aqueous |g" \
    "$repo_root/packaging/aqueous-wm.sh" > "$test_root/aqueous-wm"

run_wm() (
    export HOME="$test_root/home"
    export XDG_CONFIG_HOME="$test_root/config"
    export XDG_RUNTIME_DIR="$test_root/runtime"
    export AQUEOUS_SESSION_RUNTIME="$test_root/no-session-runtime"
    export AQUEOUS_TEST_ARGV="$test_root/argv"
    export AQUEOUS_TEST_ENV="$test_root/env"
    export AQUEOUS_A11Y_ENV="$repo_root/packaging/aqueous-a11y-env.sh"
    export AQUEOUS_NESTED="${AQUEOUS_NESTED:-0}"
    export PATH="$test_root/bin:/usr/bin:/bin"
    sh "$test_root/aqueous-wm" "$@"
)

log="$test_root/runtime/aqueous-wm.log"

# No caller arguments: the packaged invocation is unchanged.
run_wm > "$test_root/stdout"
printf '%s\n' -c "$test_root/bin/aqueous-init" > "$test_root/expected"
cmp "$test_root/argv" "$test_root/expected"
test ! -s "$test_root/stdout"
grep -F 'stub-aqueous ran' "$log" >/dev/null
grep -F 'aqueous exited status=0' "$log" >/dev/null

# Recognized flags (with and without values) are forwarded in order, after the
# packaged -c so an explicit user flag wins inside the compositor's parser.
run_wm -log-level debug -no-xwayland -policy internal
printf '%s\n' -c "$test_root/bin/aqueous-init" -log-level debug -no-xwayland -policy internal \
    > "$test_root/expected"
cmp "$test_root/argv" "$test_root/expected"

# Unknown arguments are forwarded verbatim, not filtered by the wrapper;
# the compositor validates them (and rejects unknown options with usage).
run_wm -bogus stray -log-level debug > "$test_root/stdout"
printf '%s\n' -c "$test_root/bin/aqueous-init" -bogus stray -log-level debug > "$test_root/expected"
cmp "$test_root/argv" "$test_root/expected"
test ! -s "$test_root/stdout"

# A value-taking flag with no value is also forwarded as-is.
run_wm -log-level
printf '%s\n' -c "$test_root/bin/aqueous-init" -log-level > "$test_root/expected"
cmp "$test_root/argv" "$test_root/expected"

# An explicit -c is forwarded last (documented override semantics).
run_wm -c true
printf '%s\n' -c "$test_root/bin/aqueous-init" -c true > "$test_root/expected"
cmp "$test_root/argv" "$test_root/expected"

# The compositor's exit status still propagates through the wrapper.
status=0
(
    export AQUEOUS_TEST_STATUS=7
    run_wm
) || status=$?
test "$status" = 7
grep -F 'aqueous exited status=7' "$log" >/dev/null

echo "Aqueous wrapper argument forwarding tests passed"

# Accessibility defaults and overrides reach the compositor without touching
# NO_AT_BRIDGE or querying a bus in a nested session.
: > "$test_root/busctl.log"
(
    unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$test_root/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS='unix:path=/tmp/wm-atspi'
    run_wm
    printf '%s\n' atspi 'unix:path=/tmp/wm-atspi' unset 1 > "$test_root/expected-env"
    cmp "$test_root/expected-env" "$test_root/env"
    grep -F 'org.a11y.Bus' "$test_root/busctl.log" >/dev/null
)
: > "$test_root/busctl.log"
(
    export GTK_A11Y=none AT_SPI_BUS_ADDRESS=unix:path=override
    unset NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
    export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$test_root/busctl.log"
    export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=must-not-be-used
    run_wm
    printf '%s\n' none unix:path=override unset 1 > "$test_root/expected-env"
    cmp "$test_root/expected-env" "$test_root/env"
    [ ! -s "$test_root/busctl.log" ]
)
for isolated in nested test; do
    : > "$test_root/busctl.log"
    (
        unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
        export AQUEOUS_NESTED=0 AQUEOUS_TEST_BUSCTL_LOG="$test_root/busctl.log"
        export AQUEOUS_TEST_BUSCTL_ADDRESS=unix:path=must-not-be-used AQUEOUS_A11Y_PRODUCTION=1
        if [ "$isolated" = nested ]; then export AQUEOUS_NESTED=1; else export AQUEOUS_TEST_SESSION=1; fi
        run_wm
        printf '%s\n' unset unset unset 0 > "$test_root/expected-env"
        cmp "$test_root/expected-env" "$test_root/env"
        [ ! -s "$test_root/busctl.log" ]
    )
done
for isolated in nested test; do
    : > "$test_root/busctl.log"
    (
        unset GTK_A11Y AT_SPI_BUS_ADDRESS NO_AT_BRIDGE AQUEOUS_A11Y_SESSION AQUEOUS_TEST AQUEOUS_TEST_SESSION
        export AQUEOUS_NESTED=0 AQUEOUS_A11Y_SESSION=1 AQUEOUS_SCREEN_READER=enabled AQUEOUS_A11Y_PRODUCTION=1
        export AQUEOUS_TEST_BUSCTL_LOG="$test_root/busctl.log"
        export AQUEOUS_TEST_BUSCTL_ADDRESS="unix:path=/tmp/wm-$isolated-optin"
        if [ "$isolated" = nested ]; then export AQUEOUS_NESTED=1; else export AQUEOUS_TEST_SESSION=1; fi
        run_wm
        printf '%s\n' atspi "unix:path=/tmp/wm-$isolated-optin" unset 0 > "$test_root/expected-env"
        cmp "$test_root/expected-env" "$test_root/env"
        grep -F 'org.a11y.Bus' "$test_root/busctl.log" >/dev/null
    )
done
echo "Aqueous wrapper accessibility environment tests passed"