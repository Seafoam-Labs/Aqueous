#!/usr/bin/env bash
set -euo pipefail

# Real-DRM tier for the cursor-plane-only commit fast path (wlroots patch 0058,
# Seafoam-Labs/Aqueous#224). Targets an already-running Aqueous session built
# with the patched wlroots. commit_seq is read from the ungated cursor_state
# diagnostic (like test-hardware-cursor-scaling.sh), so no special build flag is
# needed. Headless and nested backends have no DRM cursor plane, so this SKIPs
# without a real output.
#
# It asserts the core fix: hardware-cursor motion no longer drives full output
# commits. With the fast path enabled, commit_seq stays flat while the pointer
# moves (motion delta ~= idle delta); with AQUEOUS_CURSOR_PLANE_COMMIT=0 the old
# coupling returns (motion delta >> idle delta).
#
# Usage:
#   AQUEOUS_HARDWARE_CURSOR_OUTPUT=DP-1 ./test-cursor-plane-commit.sh
# Run once with the default (fast path on), then restart the compositor with
# AQUEOUS_CURSOR_PLANE_COMMIT=0 and run again to compare the two cadences.
#
# Manual checklist beyond this script (see docs/cursor-plane-only-commit-plan.md):
#   - output crossing both directions: no ghost cursor left behind, no invisible
#     cursor on entry, with static content on both outputs;
#   - stop mid-flick: the plane converges to the logical position within ~1 refresh;
#   - VRR: client FPS no longer drops to the polling rate AND the cursor's own
#     update rate does not regress on an idle VRR desktop;
#   - capture/mirror: software-cursor path unchanged;
#   - no EBUSY / "Atomic commit failed" / retry / CPU-copy-fallback log spam.

OUTPUT_NAME=${AQUEOUS_HARDWARE_CURSOR_OUTPUT:-}
RUNTIME=${XDG_RUNTIME_DIR:-}

die() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

if [ -z "$OUTPUT_NAME" ]; then
    echo "SKIP: set AQUEOUS_HARDWARE_CURSOR_OUTPUT to the real DRM output currently under the pointer"
    exit 0
fi
[ -n "$RUNTIME" ] || die "XDG_RUNTIME_DIR is not set"
for tool in jq nc; do have "$tool" || die "$tool is required"; done

OUTPUT_SOCKET="$RUNTIME/aqueous/outputd.sock"
[ -S "$OUTPUT_SOCKET" ] || die "no running Aqueous output service at $OUTPUT_SOCKET"
output_request() { printf '%s\n' "$1" | nc -U -q 1 "$OUTPUT_SOCKET" 2>/dev/null | head -1; }

state=$(output_request '{"op":"cursor_state"}')
jq -e '.ok == true' >/dev/null <<<"$state" ||
    die "running compositor lacks the cursor_state interface; rebuild and restart Aqueous"
jq -e --arg name "$OUTPUT_NAME" \
    'any(.outputs[]; .name == $name and .hardware_active == true and .software_cursor_locks == 0)' \
    >/dev/null <<<"$state" ||
    die "no active hardware cursor on '$OUTPUT_NAME'; keep the pointer on that output and ensure capture/mirror is inactive"

commit_seq() {
    output_request '{"op":"cursor_state"}' |
        jq -r --arg name "$OUTPUT_NAME" '.outputs[] | select(.name == $name) | .commit_seq // empty'
}
seq0=$(commit_seq)
[ -n "$seq0" ] ||
    die "commit_seq unavailable; rebuild and restart Aqueous with the cursor-plane patch (exposed via cursor_state)"

# Detect the fast-path mode from the running compositor's environment.
mode="enabled"
pid=$(pgrep -x aqueous | head -1 || true)
if [ -n "$pid" ] && [ -r "/proc/$pid/environ" ]; then
    envval=$(tr '\0' '\n' <"/proc/$pid/environ" | sed -n 's/^AQUEOUS_CURSOR_PLANE_COMMIT=//p' | head -1)
    [ "$envval" = "0" ] && mode="disabled"
fi
echo "fast path: $mode (output '$OUTPUT_NAME')"

sample_delta() {
    local a b
    a=$(commit_seq); sleep "$1"; b=$(commit_seq)
    echo $(( b - a ))
}

echo "Keep the pointer STILL on '$OUTPUT_NAME'; measuring idle commit cadence (3s)..."
idle_delta=$(sample_delta 3)
echo "idle commit_seq delta: $idle_delta"

read -rp "Press Enter, then immediately move the mouse CONTINUOUSLY on '$OUTPUT_NAME' for 5 seconds..." _
motion_delta=$(sample_delta 5)
echo "motion commit_seq delta: $motion_delta"

drift=$(( motion_delta - idle_delta ))
if [ "$mode" = "enabled" ]; then
    # Decoupled: motion must not add full commits beyond background damage.
    [ "$drift" -le 3 ] ||
        die "fast path ON but motion added $drift full commits (idle=$idle_delta motion=$motion_delta); cursor is still clocking the frame loop"
    pass "cursor motion decoupled from full commits (idle=$idle_delta motion=$motion_delta drift=$drift)"
else
    # Coupled (kill switch): motion drives a commit per move batch.
    [ "$drift" -ge 10 ] ||
        die "fast path OFF but motion added only $drift commits; expected the old per-move coupling (idle=$idle_delta motion=$motion_delta)"
    pass "kill switch restores per-move commit coupling (idle=$idle_delta motion=$motion_delta drift=$drift)"
fi
echo "ALL CURSOR-PLANE COMMIT CHECKS PASSED ($mode mode)"