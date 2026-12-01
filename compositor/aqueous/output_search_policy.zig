// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
//! Pure ordering/enumeration policy for the sway-style startup output fallback.
//!
//! This module deliberately has no wlroots or compositor dependencies so the
//! candidate ordering can be unit-tested in isolation. The wlroots-facing search
//! lives in output_search.zig and consumes these helpers.

/// Minimal description of an advertised mode, independent of wlr.Output.Mode.
pub const ModeDesc = struct {
    width: i32,
    height: i32,
    refresh: i32,
    preferred: bool,
};

/// Best-first ordering: the preferred mode first, then largest area, then
/// highest refresh. This makes the search settle on the best mode that the
/// backend will actually accept, rather than the first one in EDID order.
pub fn modeLess(a: ModeDesc, b: ModeDesc) bool {
    if (a.preferred != b.preferred) return a.preferred;
    const area_a = @as(i64, a.width) * a.height;
    const area_b = @as(i64, b.width) * b.height;
    if (area_a != area_b) return area_a > area_b;
    return a.refresh > b.refresh;
}

/// Index of the advertised mode matching the requested configuration, if any.
/// Moving it to the front of the best-first order makes the search honor the
/// declared mode (degrading HDR/VRR within it) before falling back to the
/// EDID preferred mode.
pub fn requestedIndex(modes: []const ModeDesc, requested: ?ModeDesc) ?usize {
    const req = requested orelse return null;
    for (modes, 0..) |m, i| {
        if (m.width == req.width and m.height == req.height and m.refresh == req.refresh) return i;
    }
    return null;
}

/// Per-output feature fallback options. The requested value is tried first and
/// the degraded (false) value second; a request that is already false yields a
/// single option so we do not test the same candidate twice.
pub const Features = struct {
    hdr: [2]bool,
    hdr_len: usize,
    vrr: [2]bool,
    vrr_len: usize,
};

pub fn features(hdr_enabled: bool, adaptive_sync: bool) Features {
    return .{
        .hdr = .{ hdr_enabled, false },
        .hdr_len = if (hdr_enabled) 2 else 1,
        .vrr = .{ adaptive_sync, false },
        .vrr_len = if (adaptive_sync) 2 else 1,
    };
}

/// Total number of (mode, hdr, vrr) candidates for a mode count.
pub fn candidateCount(mode_count: usize, f: Features) usize {
    return mode_count * f.hdr_len * f.vrr_len;
}

pub const CandidateIndex = struct { mode: usize, hdr: usize, vrr: usize };

/// Map a linear candidate index to (mode, hdr, vrr). Mode is the outermost
/// dimension so the search keeps the highest-resolution mode that works and
/// degrades HDR/VRR within a mode before dropping to a smaller mode.
pub fn candidateAt(linear: usize, f: Features) CandidateIndex {
    const vrr = linear % f.vrr_len;
    const hdr = (linear / f.vrr_len) % f.hdr_len;
    const mode = linear / (f.vrr_len * f.hdr_len);
    return .{ .mode = mode, .hdr = hdr, .vrr = vrr };
}

const std = @import("std");
const testing = std.testing;

test "modeLess prefers preferred, then area, then refresh" {
    const preferred = ModeDesc{ .width = 1920, .height = 1080, .refresh = 60000, .preferred = true };
    const big = ModeDesc{ .width = 7680, .height = 2160, .refresh = 240000, .preferred = false };
    try testing.expect(modeLess(preferred, big));
    try testing.expect(!modeLess(big, preferred));

    const wide = ModeDesc{ .width = 3840, .height = 2160, .refresh = 60000, .preferred = false };
    const tall = ModeDesc{ .width = 2560, .height = 1440, .refresh = 144000, .preferred = false };
    try testing.expect(modeLess(wide, tall)); // larger area wins over refresh

    const fast = ModeDesc{ .width = 3840, .height = 2160, .refresh = 120000, .preferred = false };
    const slow = ModeDesc{ .width = 3840, .height = 2160, .refresh = 60000, .preferred = false };
    try testing.expect(modeLess(fast, slow));
}

test "requestedIndex finds the configured mode regardless of preferred ordering" {
    const modes = [_]ModeDesc{
        .{ .width = 3440, .height = 1440, .refresh = 59973, .preferred = true },
        .{ .width = 3440, .height = 1440, .refresh = 179989, .preferred = false },
        .{ .width = 3440, .height = 1440, .refresh = 143975, .preferred = false },
    };
    try testing.expectEqual(@as(?usize, 1), requestedIndex(&modes, .{ .width = 3440, .height = 1440, .refresh = 179989, .preferred = false }));
    try testing.expectEqual(@as(?usize, 0), requestedIndex(&modes, .{ .width = 3440, .height = 1440, .refresh = 59973, .preferred = true }));
    try testing.expectEqual(@as(?usize, null), requestedIndex(&modes, .{ .width = 1920, .height = 1080, .refresh = 60000, .preferred = false }));
    try testing.expectEqual(@as(?usize, null), requestedIndex(&modes, null));
}

test "features deduplicates already-false requests" {
    const both = features(true, true);
    try testing.expectEqual(@as(usize, 2), both.hdr_len);
    try testing.expectEqual(@as(usize, 2), both.vrr_len);
    try testing.expect(both.hdr[0] and !both.hdr[1]);

    const neither = features(false, false);
    try testing.expectEqual(@as(usize, 1), neither.hdr_len);
    try testing.expectEqual(@as(usize, 1), neither.vrr_len);
    try testing.expect(!neither.hdr[0]);
}

test "candidateAt enumerates mode-major with features innermost" {
    const f = features(true, true); // 2 hdr x 2 vrr
    try testing.expectEqual(@as(usize, 4), candidateCount(1, f));
    try testing.expectEqual(@as(usize, 12), candidateCount(3, f));

    // First four candidates all belong to mode 0.
    for (0..4) |i| {
        try testing.expectEqual(@as(usize, 0), candidateAt(i, f).mode);
    }
    // Candidate 4 moves to mode 1, requested features first.
    const c4 = candidateAt(4, f);
    try testing.expectEqual(@as(usize, 1), c4.mode);
    try testing.expectEqual(@as(usize, 0), c4.hdr);
    try testing.expectEqual(@as(usize, 0), c4.vrr);

    // Within a mode the requested (true) feature values come first.
    const c0 = candidateAt(0, f);
    try testing.expect(f.hdr[c0.hdr] and f.vrr[c0.vrr]);
}

test "candidateAt with single-option features collapses to mode count" {
    const f = features(false, false);
    try testing.expectEqual(@as(usize, 3), candidateCount(3, f));
    for (0..3) |i| {
        const c = candidateAt(i, f);
        try testing.expectEqual(i, c.mode);
        try testing.expectEqual(@as(usize, 0), c.hdr);
        try testing.expectEqual(@as(usize, 0), c.vrr);
    }
}
