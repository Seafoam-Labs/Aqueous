// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Shake-to-grow cursor detection (KDE "Shake Cursor" style).
//!
//! Pure, allocation-free state machine fed with physical pointer motion.
//! Rapid direction reversals accumulate "shake"; the accumulator decays with
//! time and maps to a target sprite scale once shaking has been sustained for
//! `grow_delay_ms`. Straight or slow movement never accumulates shake, and a
//! pause breaks the chain so the delay must be earned again. Rendering and
//! easing live in Cursor.zig; the per-output hardware plane cap lives in the
//! patched wlroots cursor path.

const std = @import("std");

/// Runtime configuration, owned by the input policy and hot-reloadable.
pub const Config = struct {
    enabled: bool = true,
    /// User-facing growth cap relative to the configured cursor size. The
    /// effective cap may be lower on outputs with small hardware cursor planes.
    max_scale: f64 = 2.5,
    /// Multiplier on the shake accumulator; higher grows sooner.
    sensitivity: f64 = 1.0,
};

// Tuning constants. Distances are layout pixels, times seconds.
/// Events slower than this (layout px/s) do not count toward shake.
pub const min_speed: f64 = 600;
/// A segment's net displacement must be at least this large for its reversal
/// to count (filters in-place sensor jitter).
pub const min_segment: f64 = 12;
/// Normalized dot product below which a direction change counts as a reversal
/// (roughly a turn sharper than 120 degrees).
pub const reversal_dot: f64 = -0.5;
/// Exponential decay rate of the accumulator (~300 ms half-life).
pub const decay_rate: f64 = 2.3;
/// Accumulated shake (layout px) that adds +1.0 to the target scale.
pub const growth_divisor: f64 = 600;
/// Ceiling on the accumulator so a long shake cannot extend the settle time
/// without bound.
pub const shake_ceiling: f64 = 2000;
/// Accumulator values below this are treated as settled.
pub const shake_epsilon: f64 = 1;
/// Continuous shaking required before growth begins.
pub const grow_delay_ms: u32 = 1500;
/// Maximum gap between counted reversals for shaking to count as continuous.
/// A longer pause breaks the chain and restarts the growth delay.
pub const max_reversal_gap_ms: u32 = 500;

/// Easing rates for the rendered scale (exponential smoothing, house style).
pub const grow_rate: f64 = 14;
pub const shrink_rate: f64 = 7;
/// Snap the rendered scale to its target inside this distance.
pub const scale_epsilon: f64 = 0.01;

pub const Detector = struct {
    /// Accumulated reversal distance, decaying over time.
    shake: f64 = 0,
    /// Net displacement and travelled distance of the current straight segment.
    seg_dx: f64 = 0,
    seg_dy: f64 = 0,
    seg_dist: f64 = 0,
    last_msec: u32 = 0,
    have_time: bool = false,
    /// Duration of the current continuous reversal chain. Growth is gated on
    /// this reaching grow_delay_ms.
    sustained_ms: u32 = 0,
    last_reversal_msec: u32 = 0,
    have_reversal: bool = false,
    since_reversal_s: f64 = 0,

    pub fn reset(d: *Detector) void {
        d.* = .{};
    }

    /// Feed one physical motion event. `time_msec` is the event timestamp
    /// (wrapping u32); `dx`/`dy` are accelerated layout deltas, matching what
    /// the pointer visually travels.
    pub fn feed(d: *Detector, time_msec: u32, dx: f64, dy: f64) void {
        const dist = @sqrt(dx * dx + dy * dy);
        defer {
            d.last_msec = time_msec;
            d.have_time = true;
        }
        if (dist == 0) return;

        const dt_ms = if (d.have_time) time_msec -% d.last_msec else 0;
        if (dt_ms > 0) {
            const dt_s = @as(f64, @floatFromInt(dt_ms)) / 1000.0;
            if (dist / dt_s < min_speed) return;
        }

        if (d.seg_dist > 0) {
            const dot = dx * d.seg_dx + dy * d.seg_dy;
            const seg_norm = @sqrt(d.seg_dx * d.seg_dx + d.seg_dy * d.seg_dy);
            // Gate on net displacement, not travelled distance: high-frequency
            // sensor jitter oscillates in place and must never count as a stroke.
            if (dot <= reversal_dot * dist * seg_norm and seg_norm >= min_segment) {
                d.shake = @min(d.shake + d.seg_dist, shake_ceiling);
                const gap = time_msec -% d.last_reversal_msec;
                if (d.have_reversal and gap <= max_reversal_gap_ms) {
                    d.sustained_ms +|= gap;
                } else {
                    d.sustained_ms = 0;
                }
                d.last_reversal_msec = time_msec;
                d.have_reversal = true;
                d.since_reversal_s = 0;
                d.seg_dx = dx;
                d.seg_dy = dy;
                d.seg_dist = dist;
                return;
            }
        }
        d.seg_dx += dx;
        d.seg_dy += dy;
        d.seg_dist += dist;
    }

    /// Advance time: decay the accumulator. Called once per frame while the
    /// effect is live.
    pub fn step(d: *Detector, dt_s: f64) void {
        if (dt_s <= 0) return;
        d.shake *= @exp(-decay_rate * dt_s);
        if (d.shake < shake_epsilon) d.shake = 0;
        // Stillness breaks the chain even before the accumulator decays, so
        // the sprite starts shrinking promptly when shaking stops.
        d.since_reversal_s += dt_s;
        if (d.since_reversal_s > @as(f64, @floatFromInt(max_reversal_gap_ms)) / 1000.0) {
            d.sustained_ms = 0;
        }
    }

    /// Target sprite scale for the current accumulator, clamped to the
    /// configured maximum. Returns 1 until shaking has been sustained for
    /// grow_delay_ms.
    pub fn targetScale(d: Detector, max_scale: f64, sensitivity: f64) f64 {
        if (d.sustained_ms < grow_delay_ms) return 1;
        const target = 1.0 + d.shake * sensitivity / growth_divisor;
        return @min(@max(target, 1.0), @max(max_scale, 1.0));
    }

    /// True while the accumulator still holds shake (the effect needs frames
    /// even when the rendered scale has not left 1 yet).
    pub fn active(d: Detector) bool {
        return d.shake > 0;
    }
};

fn feedStroke(d: *Detector, start_msec: u32, dx: f64, dy: f64, events: u32, interval_ms: u32) u32 {
    var t = start_msec;
    for (0..events) |_| {
        d.feed(t, dx, dy);
        t +%= interval_ms;
    }
    return t;
}

test "straight fast motion never accumulates shake" {
    var d: Detector = .{};
    _ = feedStroke(&d, 0, 25, 0, 40, 8);
    try std.testing.expectEqual(@as(f64, 0), d.shake);
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));
}

test "rapid back-and-forth accumulates shake and grows toward the cap" {
    var d: Detector = .{};
    var t: u32 = 0;
    // 20 px per 8 ms = 2500 px/s, well above the speed gate.
    for (0..6) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.shake > 0);
    // Under the growth delay: accumulated shake does not grow the sprite yet.
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));

    // Keep shaking past the delay.
    for (0..14) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    const target = d.targetScale(2.5, 1);
    try std.testing.expect(target > 1.5);
    try std.testing.expect(target <= 2.5);

    // Keep shaking: the cap is never exceeded.
    for (0..40) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expectEqual(@as(f64, 2.5), d.targetScale(2.5, 1));
    try std.testing.expect(d.shake <= shake_ceiling);
}

test "growth starts only after the sustained-shaking delay" {
    var d: Detector = .{};
    var t: u32 = 0;
    // One second of vigorous shaking: shake accumulates, scale stays 1.
    for (0..8) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.shake > 0);
    try std.testing.expect(d.sustained_ms < grow_delay_ms);
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));

    // Cross the delay.
    for (0..6) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.sustained_ms >= grow_delay_ms);
    try std.testing.expect(d.targetScale(2.5, 1) > 1);
}

test "a pause breaks the shake chain and restarts the delay" {
    var d: Detector = .{};
    var t: u32 = 0;
    for (0..20) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.targetScale(2.5, 1) > 1);

    // Stillness longer than the reversal gap: frames reset the chain even
    // though the accumulator has not fully decayed.
    for (0..40) |_| d.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 0), d.sustained_ms);
    try std.testing.expect(d.shake > 0);
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));

    // Resuming after the pause needs a fresh delay.
    t +%= 1000;
    for (0..8) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.shake > 0);
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));
}

test "slow deliberate movement does not accumulate shake" {
    var d: Detector = .{};
    var t: u32 = 0;
    // 5 px per 50 ms = 100 px/s, below the speed gate.
    for (0..10) |_| {
        t = feedStroke(&d, t, 5, 0, 5, 50);
        t = feedStroke(&d, t, -5, 0, 5, 50);
    }
    try std.testing.expectEqual(@as(f64, 0), d.shake);
}

test "tiny jitter below the segment minimum does not count" {
    var d: Detector = .{};
    var t: u32 = 0;
    for (0..20) |_| {
        t = feedStroke(&d, t, 2, 0, 2, 1);
        t = feedStroke(&d, t, -2, 0, 2, 1);
    }
    try std.testing.expectEqual(@as(f64, 0), d.shake);
}

test "accumulator decays to rest after shaking stops" {
    var d: Detector = .{};
    var t: u32 = 0;
    for (0..6) |_| {
        t = feedStroke(&d, t, 25, 0, 8, 8);
        t = feedStroke(&d, t, -25, 0, 8, 8);
    }
    try std.testing.expect(d.active());
    // Four seconds of stillness in frame-sized steps.
    for (0..240) |_| d.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(f64, 0), d.shake);
    try std.testing.expect(!d.active());
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(2.5, 1));
}

test "sensitivity scales growth and max_scale clamps it" {
    var d: Detector = .{ .shake = 600, .sustained_ms = grow_delay_ms };
    try std.testing.expectEqual(@as(f64, 2), d.targetScale(4, 1));
    try std.testing.expectEqual(@as(f64, 3), d.targetScale(4, 2));
    try std.testing.expectEqual(@as(f64, 2.5), d.targetScale(2.5, 4));
    try std.testing.expectEqual(@as(f64, 1), d.targetScale(1, 1));
}

test "reset clears detector state" {
    var d: Detector = .{};
    _ = feedStroke(&d, 0, 25, 0, 8, 8);
    _ = feedStroke(&d, 64, -25, 0, 8, 8);
    try std.testing.expect(d.shake > 0);
    d.reset();
    try std.testing.expectEqual(@as(f64, 0), d.shake);
    try std.testing.expectEqual(@as(f64, 0), d.seg_dist);
    try std.testing.expect(!d.have_time);
    try std.testing.expectEqual(@as(u32, 0), d.sustained_ms);
    try std.testing.expect(!d.have_reversal);
}

test "timestamp wrap does not break the speed gate" {
    var d: Detector = .{};
    const near_max = std.math.maxInt(u32) - 20;
    var t = feedStroke(&d, near_max, 25, 0, 4, 8);
    t = feedStroke(&d, t, -25, 0, 8, 8);
    try std.testing.expect(d.shake > 0);
}

test "diagonal shaking accumulates like axis-aligned shaking" {
    var d: Detector = .{};
    var t: u32 = 0;
    for (0..20) |_| {
        t = feedStroke(&d, t, 18, 18, 8, 8);
        t = feedStroke(&d, t, -18, -18, 8, 8);
    }
    try std.testing.expect(d.shake > 0);
    try std.testing.expect(d.targetScale(2.5, 1) > 1.5);
}
