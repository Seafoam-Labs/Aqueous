// SPDX-License-Identifier: GPL-3.0-only
//! Pure per-output live refresh-rate estimation from presentation intervals.
//!
//! No wlroots/GTK ownership: feed presented-commit timestamps (and the backend's
//! reported refresh interval when available) and read a bounded, smoothed rate.
//! Under VRR the panel rate varies per commit; the mode rate alone stays pinned
//! at the mode maximum, so this tracker recovers the instantaneous figure.
//!
//! Integer-only EMA (per-mille weight) keeps the policy deterministic and
//! float-free, matching the other pure compositor policy modules.
const std = @import("std");

pub const Source = enum { mode, present_refresh, present_delta };

/// Caller-side policy for the backend-reported refresh interval. The DRM
/// backend reports the nominal mode interval even under VRR, where the panel
/// rate follows each presented frame; trusting it would pin the live figure to
/// the mode maximum. Withhold it while adaptive sync is engaged so the tracker
/// measures the real presentation delta instead.
pub fn reportedInterval(vrr_active: bool, refresh_ns: u64) u64 {
    return if (vrr_active) 0 else refresh_ns;
}

pub const Tracker = struct {
    /// Weight of the newest interval in the moving average, in per-mille.
    alpha_permille: u32 = 300,
    /// Timestamp of the previous presented commit (monotonic nanoseconds).
    last_ns: i64 = 0,
    have_last: bool = false,
    /// Smoothed refresh interval in nanoseconds; 0 until the first sample.
    interval_ns: u64 = 0,
    /// Number of intervals folded in (saturating).
    samples: u32 = 0,
    /// Timestamp of the last folded sample, for age/staleness reporting.
    last_sample_ns: i64 = 0,
    source: Source = .mode,

    /// Plausible panel interval bounds: 1 Hz floor .. 1000 Hz ceiling. Samples
    /// outside this range are rejected so a suspend/resume gap or a bogus backend
    /// value never produces an absurd rate.
    pub const min_interval_ns: u64 = 1_000_000;
    pub const max_interval_ns: u64 = 1_000_000_000;
    /// Minimum samples before a live figure is published.
    pub const min_samples: u32 = 3;

    /// Feed one *presented* commit. `refresh_ns` is the backend's reported refresh
    /// interval for this commit (0 when unknown); `when_ns` is the presentation
    /// timestamp. Non-presented/failed commits must not be fed.
    pub fn feed(self: *Tracker, when_ns: i64, refresh_ns: u64) void {
        var interval: u64 = 0;
        var src: Source = .mode;
        if (refresh_ns >= min_interval_ns and refresh_ns <= max_interval_ns) {
            interval = refresh_ns;
            src = .present_refresh;
        } else if (self.have_last and when_ns > self.last_ns) {
            const delta: u64 = @intCast(when_ns - self.last_ns);
            if (delta >= min_interval_ns and delta <= max_interval_ns) {
                interval = delta;
                src = .present_delta;
            }
        }
        self.last_ns = when_ns;
        self.have_last = true;
        if (interval == 0) return;
        self.source = src;
        self.last_sample_ns = when_ns;
        if (self.interval_ns == 0) {
            self.interval_ns = interval;
            self.samples = 1;
        } else {
            const old: i64 = @intCast(self.interval_ns);
            const target: i64 = @intCast(interval);
            const alpha: i64 = @intCast(self.alpha_permille);
            const next = old + @divTrunc((target - old) * alpha, 1000);
            self.interval_ns = @intCast(@max(1, next));
            self.samples +|= 1;
        }
    }

    /// Reset on modeset/hotplug so a stale interval never leaks across modes.
    pub fn reset(self: *Tracker) void {
        self.* = .{ .alpha_permille = self.alpha_permille };
    }

    pub fn ready(self: *const Tracker) bool {
        return self.interval_ns != 0 and self.samples >= min_samples;
    }

    /// Live rate in mHz, or 0 when not enough samples yet. mHz = 1e12 / ns.
    pub fn liveMhz(self: *const Tracker) u32 {
        if (!self.ready()) return 0;
        const mhz = @divTrunc(@as(u64, 1_000_000_000_000), self.interval_ns);
        return @intCast(@min(mhz, 1_000_000));
    }

    /// Age of the last folded sample in milliseconds at `now_ns` (0 when none).
    pub fn ageMs(self: *const Tracker, now_ns: i64) u32 {
        if (self.last_sample_ns == 0 or now_ns <= self.last_sample_ns) return 0;
        const ms = @divTrunc(now_ns - self.last_sample_ns, 1_000_000);
        return @intCast(@min(ms, 86_400_000));
    }
};

test "steady backend refresh intervals converge to the panel rate" {
    var t: Tracker = .{};
    try std.testing.expectEqual(@as(u32, 0), t.liveMhz());
    try std.testing.expect(!t.ready());
    // 60 Hz reported interval ~16.667 ms.
    var when: i64 = 1_000_000_000;
    for (0..12) |_| {
        t.feed(when, 16_666_667);
        when += 16_666_667;
    }
    try std.testing.expect(t.ready());
    const mhz = t.liveMhz();
    try std.testing.expect(mhz >= 59_900 and mhz <= 60_100);
    try std.testing.expectEqual(Source.present_refresh, t.source);
}

test "presentation timestamp deltas recover the rate when refresh is unknown" {
    var t: Tracker = .{};
    var when: i64 = 5_000_000_000;
    for (0..12) |_| {
        t.feed(when, 0); // backend reports no refresh interval
        when += 6_944_444; // ~144 Hz
    }
    try std.testing.expect(t.ready());
    const mhz = t.liveMhz();
    try std.testing.expect(mhz >= 143_000 and mhz <= 145_000);
    try std.testing.expectEqual(Source.present_delta, t.source);
}

test "out-of-range intervals and gaps are rejected, not averaged" {
    var t: Tracker = .{};
    t.feed(1_000_000_000, 16_666_667);
    t.feed(1_016_666_667, 16_666_667);
    t.feed(1_033_333_334, 16_666_667);
    try std.testing.expect(t.ready());
    const before = t.liveMhz();
    // A 5 s suspend gap must not fold into the average.
    t.feed(6_033_333_334, 0);
    try std.testing.expectEqual(before, t.liveMhz());
    // A bogus sub-millisecond backend value with a sub-minimum delta is ignored.
    t.feed(6_033_833_334, 100);
    try std.testing.expectEqual(before, t.liveMhz());
}

test "VRR policy withholds the backend's nominal mode interval" {
    try std.testing.expectEqual(@as(u64, 0), reportedInterval(true, 16_666_667));
    try std.testing.expectEqual(@as(u64, 16_666_667), reportedInterval(false, 16_666_667));
    try std.testing.expectEqual(@as(u64, 0), reportedInterval(false, 0));
}

test "under VRR the tracker follows presentation deltas, not the static mode interval" {
    var t: Tracker = .{};
    var when: i64 = 1_000_000_000;
    // The backend keeps reporting the 144 Hz mode interval while the panel
    // actually presents at ~60 Hz under VRR.
    for (0..12) |_| {
        t.feed(when, reportedInterval(true, 6_944_444));
        when += 16_666_667;
    }
    try std.testing.expect(t.ready());
    const mhz = t.liveMhz();
    try std.testing.expect(mhz >= 59_900 and mhz <= 60_100);
    try std.testing.expectEqual(Source.present_delta, t.source);
}

test "without VRR the backend interval still pins the rate" {
    var t: Tracker = .{};
    var when: i64 = 1_000_000_000;
    for (0..12) |_| {
        t.feed(when, reportedInterval(false, 6_944_444));
        when += 16_666_667;
    }
    try std.testing.expect(t.ready());
    const mhz = t.liveMhz();
    try std.testing.expect(mhz >= 143_000 and mhz <= 145_000);
    try std.testing.expectEqual(Source.present_refresh, t.source);
}

test "reset clears samples and age reports staleness for idle outputs" {
    var t: Tracker = .{};
    var when: i64 = 1_000_000_000;
    for (0..6) |_| {
        t.feed(when, 16_666_667);
        when += 16_666_667;
    }
    try std.testing.expect(t.ready());
    const last = when - 16_666_667;
    try std.testing.expectEqual(@as(u32, 0), t.ageMs(last));
    try std.testing.expectEqual(@as(u32, 1500), t.ageMs(last + 1_500_000_000));
    t.reset();
    try std.testing.expect(!t.ready());
    try std.testing.expectEqual(@as(u32, 0), t.liveMhz());
    try std.testing.expectEqual(Source.mode, t.source);
}
