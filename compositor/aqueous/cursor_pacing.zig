// SPDX-License-Identifier: GPL-3.0-only
//! Cursor-driven VRR refresh pacing.
//!
//! When VRR is active, hardware-cursor motion alone can spike the panel to the
//! mode maximum: every cursor move marks the output needs-frame and commits a
//! cursor-only frame. jay caps that rate with `vrr.cursor-hz`: cursor-only
//! commits are deferred to at most `hz` per second, measured from the last
//! present, while application-driven frames still latch the cursor immediately
//! ("or faster if the application is already driving updates above that rate").
//!
//! This module is the pure decision logic. The compositor hooks it into the
//! frame loop: a cursor-only frame (output needs-frame but no scene content
//! damage) is deferred by `cursorOnlyDelayMs`; a content frame commits at once
//! and `notePresent` re-anchors the interval, so the cursor rides along.
const std = @import("std");

/// Port of jay `map_cursor_hz`. Returns the minimum cursor-only commit interval
/// in nanoseconds, or null to disable the limiter (unbounded cursor updates).
///   hz <= 0        -> maxInt(u64): cursor-only commits effectively never fire,
///                     the cursor only updates alongside application frames.
///   hz > 0         -> floor(1e9 / hz).
///   delta 0 / overflow / non-finite -> null (limiter disabled).
pub fn mapCursorHz(hz: f64) ?u64 {
    if (hz <= 0.0) return std.math.maxInt(u64);
    const delta = 1_000_000_000.0 / hz;
    if (!std.math.isFinite(delta) or delta < 1.0) return null;
    if (delta > @as(f64, @floatFromInt(std.math.maxInt(u64)))) return null;
    return @intFromFloat(delta);
}

pub const State = struct {
    /// Minimum cursor-only commit interval; null disables the limiter.
    cursor_delta_ns: ?u64 = null,
    /// Monotonic timestamp of the last presented frame (the pacing anchor).
    last_present_ns: i64 = 0,

    pub fn setCursorHz(self: *State, hz: ?f64) void {
        self.cursor_delta_ns = if (hz) |h| mapCursorHz(h) else null;
    }

    /// jay `defer_cursor_updates`: only pace cursor-only commits while VRR is
    /// actually engaged and a limit is configured.
    pub fn deferring(self: *const State, vrr_active: bool) bool {
        return vrr_active and self.cursor_delta_ns != null;
    }

    /// jay `latched`: a frame presented, so the cursor rode along. Re-anchor the
    /// interval to this present so the next cursor-only commit is measured from it.
    pub fn notePresent(self: *State, when_ns: i64) void {
        self.last_present_ns = when_ns;
    }

    /// Milliseconds to wait before a cursor-only commit may proceed, or null when
    /// it is due now. jay waits until `last_present + delta`; a present that
    /// arrives first (application frame) re-anchors via notePresent.
    pub fn cursorOnlyDelayMs(self: *const State, now_ns: i64) ?u32 {
        const delta = self.cursor_delta_ns orelse return null;
        const delta_i64: i64 = @intCast(@min(delta, std.math.maxInt(i64)));
        const next = self.last_present_ns +| delta_i64;
        if (now_ns >= next) return null;
        const remaining: u64 = @intCast(next - now_ns);
        const ms = (remaining + 999_999) / 1_000_000;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }
};

test "mapCursorHz mirrors jay map_cursor_hz" {
    try std.testing.expectEqual(@as(?u64, 16_666_666), mapCursorHz(60.0));
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), mapCursorHz(1.0));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), mapCursorHz(0.0));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), mapCursorHz(-5.0));
    // Sub-nanosecond interval (hz > 1e9) floors to 0 -> disabled.
    try std.testing.expectEqual(@as(?u64, null), mapCursorHz(2_000_000_000.0));
    // Overflowing interval (tiny hz) -> disabled.
    try std.testing.expectEqual(@as(?u64, null), mapCursorHz(1e-300));
    try std.testing.expectEqual(@as(?u64, null), mapCursorHz(std.math.inf(f64)));
    try std.testing.expectEqual(@as(?u64, null), mapCursorHz(std.math.nan(f64)));
}

test "deferring requires VRR active and a configured limit" {
    var s: State = .{};
    try std.testing.expect(!s.deferring(true)); // no limit
    s.setCursorHz(90.0);
    try std.testing.expect(s.deferring(true));
    try std.testing.expect(!s.deferring(false)); // VRR off
    s.setCursorHz(null);
    try std.testing.expect(!s.deferring(true)); // unbounded
}

test "cursor-only commits are paced from the last present" {
    var s: State = .{};
    s.setCursorHz(10.0); // 100 ms interval
    s.notePresent(1_000_000_000);
    // 50 ms after the present: ~50 ms remaining (rounded up to whole ms).
    try std.testing.expectEqual(@as(?u32, 50), s.cursorOnlyDelayMs(1_050_000_000));
    // At/after the interval: due now.
    try std.testing.expectEqual(@as(?u32, null), s.cursorOnlyDelayMs(1_100_000_000));
    try std.testing.expectEqual(@as(?u32, null), s.cursorOnlyDelayMs(1_200_000_000));
}

test "an application present re-anchors the interval (cursor rides along)" {
    var s: State = .{};
    s.setCursorHz(10.0); // 100 ms
    s.notePresent(1_000_000_000);
    try std.testing.expectEqual(@as(?u32, 50), s.cursorOnlyDelayMs(1_050_000_000));
    // Application drives a frame at +60 ms; cursor latches with it. The next
    // cursor-only commit is now measured from +60 ms, not the old anchor.
    s.notePresent(1_060_000_000);
    try std.testing.expectEqual(@as(?u32, 100), s.cursorOnlyDelayMs(1_060_000_000));
    try std.testing.expectEqual(@as(?u32, null), s.cursorOnlyDelayMs(1_160_000_000));
}

test "no limit means cursor-only commits are never deferred" {
    var s: State = .{};
    s.notePresent(1_000_000_000);
    try std.testing.expectEqual(@as(?u32, null), s.cursorOnlyDelayMs(1_000_000_000));
}
