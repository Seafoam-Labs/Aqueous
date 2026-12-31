#!/usr/bin/env bash
set -euo pipefail

# Pixel-accurate verification of cursor color inversion: opaque colors,
# premultiplied partial alpha, transparent pixels, untouched desktop, and live
# config reload. Runs against a headless output; set AQUEOUS_TEST_RENDERER to
# "vulkan" to exercise the Vulkan shader path instead of pixman.

here=$(cd "$(dirname "$0")/.." && pwd)
AQUEOUS_COMPOSITOR_BIN=${AQUEOUS_COMPOSITOR_BIN:-"$here/zig-out/bin/aqueous"}
AQUEOUSCTL_BIN=${AQUEOUSCTL_BIN:-"$here/zig-out/bin/aqueousctl"}
THEME_SOURCE="$here/scripts/fixtures/xcursor-invert-theme.c"
CLIENT_SOURCE="$here/scripts/fixtures/wayland-cursor-scale.c"
KEEP_ARTIFACTS=${AQUEOUS_CURSOR_INVERT_KEEP_ARTIFACTS:-0}

die() { echo "FAIL: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

[ -x "$AQUEOUS_COMPOSITOR_BIN" ] || die "aqueous binary not found at $AQUEOUS_COMPOSITOR_BIN"
[ -x "$AQUEOUSCTL_BIN" ] || die "aqueousctl binary not found at $AQUEOUSCTL_BIN"
for tool in cc grim jq magick nc pkg-config wayland-scanner wlrctl; do
    have "$tool" || die "$tool is required"
done
pkg-config --exists xcursor || die "Xcursor development files are required"
pkg-config --exists wayland-client wayland-protocols || \
    die "Wayland client development files and protocols are required"
[[ "$KEEP_ARTIFACTS" = 0 || "$KEEP_ARTIFACTS" = 1 ]] || \
    die "AQUEOUS_CURSOR_INVERT_KEEP_ARTIFACTS must be 0 or 1"

TEST_ROOT=$(mktemp -d /tmp/aqueous-cursor-invert.XXXXXX)
RUNTIME="$TEST_ROOT/runtime"
LOG="$TEST_ROOT/compositor.log"
WM_CONFIG="$TEST_ROOT/wm.toml"
COMPOSITOR_PID=""
CLIENT_PID=""

cleanup() {
    [ -z "$CLIENT_PID" ] || kill "$CLIENT_PID" 2>/dev/null || true
    [ -z "$CLIENT_PID" ] || wait "$CLIENT_PID" 2>/dev/null || true
    [ -z "$COMPOSITOR_PID" ] || kill "$COMPOSITOR_PID" 2>/dev/null || true
    [ -z "$COMPOSITOR_PID" ] || wait "$COMPOSITOR_PID" 2>/dev/null || true
    if [ "$KEEP_ARTIFACTS" = 1 ]; then
        echo "cursor inversion artifacts: $TEST_ROOT"
    else
        rm -rf "$TEST_ROOT"
    fi
}
trap cleanup EXIT

mkdir -p "$RUNTIME" "$TEST_ROOT/home" "$TEST_ROOT/icons/aqueous-cursor-invert/cursors"
chmod 700 "$RUNTIME"
cc -std=c11 -Wall -Wextra -Werror -O2 "$THEME_SOURCE" \
    -o "$TEST_ROOT/theme-generator" $(pkg-config --cflags --libs xcursor)
"$TEST_ROOT/theme-generator" "$TEST_ROOT/icons/aqueous-cursor-invert/cursors/default"

write_config() {
    cat >"$WM_CONFIG" <<EOF
[accessibility]
cursor_invert = $1
EOF
}
write_config false

renderer_env=()
case "${AQUEOUS_TEST_RENDERER:-pixman}" in
    pixman) renderer_env=(WLR_RENDERER=pixman) ;;
    vulkan) ;;
    *) die "AQUEOUS_TEST_RENDERER must be pixman or vulkan" ;;
esac

env "${renderer_env[@]}" \
    WLR_BACKENDS=headless \
    WLR_HEADLESS_OUTPUTS=1 \
    XCURSOR_PATH="$TEST_ROOT/icons" \
    XCURSOR_THEME=aqueous-cursor-invert \
    XCURSOR_SIZE=24 \
    AQUEOUS_CONFIG="$WM_CONFIG" \
    XDG_RUNTIME_DIR="$RUNTIME" \
    HOME="$TEST_ROOT/home" \
    "$AQUEOUS_COMPOSITOR_BIN" -no-xwayland -policy internal -log-level debug -c true \
    >"$LOG" 2>&1 &
COMPOSITOR_PID=$!

socket=""
for _ in $(seq 1 200); do
    kill -0 "$COMPOSITOR_PID" 2>/dev/null || {
        tail -120 "$LOG" >&2
        die "compositor exited during startup"
    }
    socket=$(find "$RUNTIME" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n' | head -1)
    [ -z "$socket" ] || break
    sleep 0.05
done
[ -n "$socket" ] || die "compositor did not create a Wayland socket"

OUTPUT_SOCKET="$RUNTIME/aqueous/outputd.sock"
output_request() { printf '%s\n' "$1" | nc -U -q 1 "$OUTPUT_SOCKET" 2>/dev/null | head -1; }
output_name=""
for _ in $(seq 1 100); do
    output_name=$(output_request '{"op":"list"}' | jq -r '.outputs[0].name // empty' 2>/dev/null || true)
    [ -z "$output_name" ] || break
    sleep 0.05
done
[ -n "$output_name" ] || die "headless output did not become available"

client_env=(env XDG_RUNTIME_DIR="$RUNTIME" WAYLAND_DISPLAY="$socket")
"${client_env[@]}" wlrctl pointer move -10000 -10000
"${client_env[@]}" wlrctl pointer move 200 200
sleep 0.15

pixel() {
    magick "$1" -format "%[fx:int(255*p{$2,$3}.r)],%[fx:int(255*p{$2,$3}.g)],%[fx:int(255*p{$2,$3}.b)]" info:
}

capture() {
    "${client_env[@]}" grim -c -o "$output_name" "$TEST_ROOT/$1.png"
}

expect_pixel() {
    local file=$1 x=$2 y=$3 expected=$4 label=$5 actual
    actual=$(pixel "$file" "$x" "$y")
    [ "$actual" = "$expected" ] ||
        die "$label at ($x,$y): expected $expected, got $actual"
}

check_common() {
    local file=$1
    expect_pixel "$file" 220 214 '0,0,0' "transparent cursor pixel"
    expect_pixel "$file" 300 300 '0,0,0' "desktop background"
}

check_normal() {
    local file=$1
    expect_pixel "$file" 202 202 '255,0,0' "opaque red cursor"
    expect_pixel "$file" 214 202 '0,255,0' "opaque green cursor"
    expect_pixel "$file" 202 214 '0,0,255' "opaque blue cursor"
    check_common "$file"
}

check_inverted() {
    local file=$1
    expect_pixel "$file" 202 202 '0,255,255' "inverted red cursor"
    expect_pixel "$file" 214 202 '255,0,255' "inverted green cursor"
    expect_pixel "$file" 202 214 '255,255,0' "inverted blue cursor"
    check_common "$file"
}

capture normal
check_normal "$TEST_ROOT/normal.png"
normal_partial=$(pixel "$TEST_ROOT/normal.png" 214 214)
normal_partial_red=${normal_partial%%,*}
[ "$normal_partial_red" -gt 32 ] ||
    die "premultiplied red cursor was not visible: $normal_partial"
[ "${normal_partial#*,}" = "0,0" ] ||
    die "premultiplied red cursor had unexpected channels: $normal_partial"

write_config true
"${client_env[@]}" "$AQUEOUSCTL_BIN" session reload --json >/dev/null
reloaded=0
for _ in $(seq 1 100); do
    capture inverted
    if [ "$(pixel "$TEST_ROOT/inverted.png" 202 202)" = '0,255,255' ]; then
        reloaded=1
        break
    fi
    sleep 0.05
done
[ "$reloaded" = 1 ] || die "live reload did not invert the stationary cursor"
check_inverted "$TEST_ROOT/inverted.png"
inverted_partial=$(pixel "$TEST_ROOT/inverted.png" 214 214)
[ "${inverted_partial%%,*}" = "0" ] ||
    die "inverted premultiplied cursor retained red: $inverted_partial"
inverted_partial_green=${inverted_partial#*,}
inverted_partial_green=${inverted_partial_green%%,*}
inverted_partial_blue=${inverted_partial##*,}
[ "$inverted_partial_green" = "$inverted_partial_blue" ] ||
    die "inverted premultiplied cursor was not cyan: $inverted_partial"
difference=$(( inverted_partial_green - normal_partial_red ))
[ "$difference" -ge -2 ] && [ "$difference" -le 2 ] ||
    die "inversion changed partial-alpha coverage: $normal_partial -> $inverted_partial"

write_config false
"${client_env[@]}" "$AQUEOUSCTL_BIN" session reload --json >/dev/null
restored=0
for _ in $(seq 1 100); do
    capture restored
    if [ "$(pixel "$TEST_ROOT/restored.png" 202 202)" = '255,0,0' ]; then
        restored=1
        break
    fi
    sleep 0.05
done
[ "$restored" = 1 ] || die "live reload did not restore the stationary cursor"
check_normal "$TEST_ROOT/restored.png"

PROTOCOLS_DIR=$(pkg-config --variable=pkgdatadir wayland-protocols)
generate_protocol() {
    local xml=$1 name=$2
    wayland-scanner client-header "$xml" "$TEST_ROOT/$name-client-protocol.h"
    wayland-scanner private-code "$xml" "$TEST_ROOT/$name-protocol.c"
}
generate_protocol "$PROTOCOLS_DIR/stable/xdg-shell/xdg-shell.xml" xdg-shell
generate_protocol "$PROTOCOLS_DIR/staging/fractional-scale/fractional-scale-v1.xml" fractional-scale-v1
generate_protocol "$PROTOCOLS_DIR/stable/viewporter/viewporter.xml" viewporter
cc -std=c11 -Wall -Wextra -Werror -O2 -I"$TEST_ROOT" \
    "$CLIENT_SOURCE" \
    "$TEST_ROOT/xdg-shell-protocol.c" \
    "$TEST_ROOT/fractional-scale-v1-protocol.c" \
    "$TEST_ROOT/viewporter-protocol.c" \
    -o "$TEST_ROOT/wayland-cursor-invert" $(pkg-config --cflags --libs wayland-client)

# A client-provided cursor surface uses the same output-cursor inversion path.
"${client_env[@]}" "$TEST_ROOT/wayland-cursor-invert" 0xffff0000 \
    >"$TEST_ROOT/client.log" 2>&1 &
CLIENT_PID=$!
for _ in $(seq 1 200); do
    kill -0 "$CLIENT_PID" 2>/dev/null || {
        cat "$TEST_ROOT/client.log" >&2
        die "Wayland cursor fixture exited before mapping"
    }
    grep -Fq MAPPED "$TEST_ROOT/client.log" 2>/dev/null && break
    sleep 0.05
done
grep -Fq MAPPED "$TEST_ROOT/client.log" || die "Wayland cursor fixture did not map"
"${client_env[@]}" wlrctl pointer move -10000 -10000
"${client_env[@]}" wlrctl pointer move 200 200
for _ in $(seq 1 100); do
    grep -Fq ENTER "$TEST_ROOT/client.log" 2>/dev/null && break
    sleep 0.05
done
grep -Fq ENTER "$TEST_ROOT/client.log" || die "pointer did not enter the Wayland cursor fixture"
sleep 0.15
capture client-normal
expect_pixel "$TEST_ROOT/client-normal.png" 202 202 '255,0,0' "client-provided red cursor"

write_config true
"${client_env[@]}" "$AQUEOUSCTL_BIN" session reload --json >/dev/null
client_inverted=0
for _ in $(seq 1 100); do
    capture client-inverted
    if [ "$(pixel "$TEST_ROOT/client-inverted.png" 202 202)" = '0,255,255' ]; then
        client_inverted=1
        break
    fi
    sleep 0.05
done
[ "$client_inverted" = 1 ] || die "client-provided cursor was not inverted by live reload"
expect_pixel "$TEST_ROOT/client-inverted.png" 202 202 '0,255,255' "inverted client-provided cursor"

kill "$CLIENT_PID" 2>/dev/null || true
wait "$CLIENT_PID" 2>/dev/null || true
CLIENT_PID=""

echo "PASS: cursor color inversion preserves alpha and updates live without touching the desktop"
