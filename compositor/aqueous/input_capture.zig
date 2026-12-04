// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Pure input-capture policy: logical zone geometry, pointer-barrier
//! validation and crossing, grant restore matching and the bounded durable
//! grant serialization. No compositor, Wayland or libeis state lives here so
//! every rule is unit-testable. The manager owns lifecycle and I/O.

const std = @import("std");

pub const max_zones = 32;
pub const max_barriers = 64;
pub const max_grants = 64;
pub const max_app_id_len = 255;
pub const credential_len = 64; // 256-bit hex credential

pub const cap_keyboard: u32 = 1;
pub const cap_pointer: u32 = 2;
pub const cap_supported: u32 = cap_keyboard | cap_pointer;

pub const Point = struct { x: f64, y: f64 };

/// Logical desktop-layout rectangle. Width/height are positive; x/y may be
/// negative. Containment is half-open: [x, x+width) x [y, y+height).
pub const Zone = struct {
    width: u32,
    height: u32,
    x: i32,
    y: i32,

    pub fn contains(z: Zone, p: Point) bool {
        const x: f64 = @floatFromInt(z.x);
        const y: f64 = @floatFromInt(z.y);
        return p.x >= x and p.x < x + @as(f64, @floatFromInt(z.width)) and
            p.y >= y and p.y < y + @as(f64, @floatFromInt(z.height));
    }
};

/// Horizontal or vertical pointer barrier segment. Endpoints are inclusive;
/// x1/y1 is normalized to the lower corner by validate().
pub const Barrier = struct {
    id: u32,
    x1: i32,
    y1: i32,
    x2: i32,
    y2: i32,

    pub fn horizontal(b: Barrier) bool {
        return b.y1 == b.y2;
    }

    /// Normalized copy with x1 <= x2 and y1 <= y2.
    pub fn normalized(b: Barrier) Barrier {
        var n = b;
        if (n.x1 > n.x2) std.mem.swap(i32, &n.x1, &n.x2);
        if (n.y1 > n.y2) std.mem.swap(i32, &n.y1, &n.y2);
        return n;
    }
};

pub fn insideZones(zones: []const Zone, p: Point) bool {
    for (zones) |z| if (z.contains(p)) return true;
    return false;
}

/// A barrier is valid when it has a nonzero id, is a proper horizontal or
/// vertical segment, lies exactly on an edge of one zone within that zone's
/// extent, and is not shared with or covered by any other zone (interior
/// edges are rejected; exposed edges facing gaps or the layout exterior are
/// allowed).
pub fn validateBarrier(zones: []const Zone, raw: Barrier) bool {
    if (raw.id == 0) return false;
    const b = raw.normalized();
    const is_h = b.y1 == b.y2 and b.x1 < b.x2;
    const is_v = b.x1 == b.x2 and b.y1 < b.y2;
    if (!is_h and !is_v) return false;

    var owner: ?usize = null;
    for (zones, 0..) |z, i| {
        const zx: i64 = z.x;
        const zy: i64 = z.y;
        const zw: i64 = z.width;
        const zh: i64 = z.height;
        const on_edge = if (is_h)
            (b.y1 == zy or b.y1 == zy + zh) and b.x1 >= zx and b.x2 <= zx + zw
        else
            (b.x1 == zx or b.x1 == zx + zw) and b.y1 >= zy and b.y2 <= zy + zh;
        if (on_edge) {
            owner = i;
            break;
        }
    }
    const own = owner orelse return false;

    for (zones, 0..) |z, i| {
        if (i == own) continue;
        const zx: i64 = z.x;
        const zy: i64 = z.y;
        const zw: i64 = z.width;
        const zh: i64 = z.height;
        // Any overlap with another zone's closed extent along the barrier
        // line makes the edge shared or interior.
        const overlaps = if (is_h)
            b.y1 >= zy and b.y1 <= zy + zh and b.x1 < zx + zw and b.x2 > zx
        else
            b.x1 >= zx and b.x1 <= zx + zw and b.y1 < zy + zh and b.y2 > zy;
        if (overlaps) return false;
    }
    return true;
}

pub const Crossing = struct {
    barrier_id: u32,
    point: Point,
    /// Parametric position along the motion segment, in [0, 1].
    t: f64,
};

/// Find the first barrier crossed by the unclipped motion segment from→to.
/// Capture activates only when the pointer leaves the zone set: from must be
/// inside and to outside. The smallest-t crossing wins; barrier endpoints
/// are inclusive. A zero-length segment never crosses.
pub fn findCrossing(zones: []const Zone, barriers: []const Barrier, from: Point, to: Point) ?Crossing {
    if (from.x == to.x and from.y == to.y) return null;
    if (!insideZones(zones, from) or insideZones(zones, to)) return null;
    var best: ?Crossing = null;
    for (barriers) |raw| {
        const b = raw.normalized();
        const dx = to.x - from.x;
        const dy = to.y - from.y;
        var t: f64 = undefined;
        var hit: Point = undefined;
        if (b.horizontal()) {
            if (dy == 0) continue;
            const line: f64 = @floatFromInt(b.y1);
            t = (line - from.y) / dy;
            if (t < 0 or t > 1) continue;
            const x = from.x + t * dx;
            const lo: f64 = @floatFromInt(b.x1);
            const hi: f64 = @floatFromInt(b.x2);
            if (x < lo or x > hi) continue;
            hit = .{ .x = x, .y = line };
        } else {
            if (dx == 0) continue;
            const line: f64 = @floatFromInt(b.x1);
            t = (line - from.x) / dx;
            if (t < 0 or t > 1) continue;
            const y = from.y + t * dy;
            const lo: f64 = @floatFromInt(b.y1);
            const hi: f64 = @floatFromInt(b.y2);
            if (y < lo or y > hi) continue;
            hit = .{ .x = line, .y = y };
        }
        if (best == null or t < best.?.t) {
            best = .{ .barrier_id = b.id, .point = hit, .t = t };
        }
    }
    return best;
}

/// A remembered approval. Credentials are opaque 256-bit hex secrets owned
/// by the compositor; they never leave it except through restore matching.
pub const Grant = struct {
    id: u32,
    app_id: []const u8,
    capabilities: u32,
    persist_mode: u32,
    credential: []const u8,
};

/// Restore is allowed only for the exact application identity (including the
/// empty id), a capability subset and a non-escalating persistence mode.
/// The credential must match exactly.
pub fn restoreMatches(g: Grant, app_id: []const u8, capabilities: u32, persist_mode: u32, credential: []const u8) bool {
    return std.mem.eql(u8, g.credential, credential) and
        std.mem.eql(u8, g.app_id, app_id) and
        capabilities != 0 and capabilities & ~g.capabilities == 0 and
        persist_mode <= g.persist_mode and persist_mode <= 2;
}

pub fn validCredential(credential: []const u8) bool {
    if (credential.len != credential_len) return false;
    for (credential) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!ok) return false;
    }
    return true;
}

/// Serialize grants for the durable 0600 JSON store. Deterministic order.
pub fn serializeGrants(allocator: std.mem.Allocator, grants: []const Grant) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"schema\":1,\"grants\":[");
    for (grants, 0..) |g, i| {
        if (i != 0) try aw.writer.writeByte(',');
        try aw.writer.print("{{\"id\":{d},\"app_id\":", .{g.id});
        try std.json.Stringify.value(g.app_id, .{}, &aw.writer);
        try aw.writer.print(",\"capabilities\":{d},\"persist_mode\":{d},\"credential\":", .{ g.capabilities, g.persist_mode });
        try std.json.Stringify.value(g.credential, .{}, &aw.writer);
        try aw.writer.writeByte('}');
    }
    try aw.writer.writeAll("]}");
    var list = aw.toArrayList();
    return list.toOwnedSlice(allocator);
}

pub fn freeGrants(allocator: std.mem.Allocator, grants: []Grant) void {
    for (grants) |g| {
        allocator.free(g.app_id);
        allocator.free(g.credential);
    }
    allocator.free(grants);
}

/// Parse the durable store. Malformed, oversized or insecure content is
/// rejected wholesale; it must never silently create remembered permission.
pub fn parseGrants(allocator: std.mem.Allocator, bytes: []const u8) ![]Grant {
    if (bytes.len > 256 * 1024) return error.InvalidStore;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return error.InvalidStore;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidStore;
    const schema = root.object.get("schema") orelse return error.InvalidStore;
    if (schema != .integer or schema.integer != 1) return error.InvalidStore;
    const list = root.object.get("grants") orelse return error.InvalidStore;
    if (list != .array or list.array.items.len > max_grants) return error.InvalidStore;

    var grants: std.ArrayList(Grant) = .empty;
    errdefer freeGrants(allocator, grants.toOwnedSlice(allocator) catch &.{});
    var seen_ids: [max_grants]u32 = undefined;
    for (list.array.items, 0..) |item, i| {
        if (item != .object) return error.InvalidStore;
        const id = item.object.get("id") orelse return error.InvalidStore;
        const app = item.object.get("app_id") orelse return error.InvalidStore;
        const caps = item.object.get("capabilities") orelse return error.InvalidStore;
        const mode = item.object.get("persist_mode") orelse return error.InvalidStore;
        const cred = item.object.get("credential") orelse return error.InvalidStore;
        if (id != .integer or id.integer <= 0 or id.integer > std.math.maxInt(u32)) return error.InvalidStore;
        if (app != .string or app.string.len > max_app_id_len) return error.InvalidStore;
        if (caps != .integer or caps.integer <= 0 or caps.integer > cap_supported) return error.InvalidStore;
        if (mode != .integer or mode.integer < 1 or mode.integer > 2) return error.InvalidStore;
        if (cred != .string or !validCredential(cred.string)) return error.InvalidStore;
        const uid: u32 = @intCast(id.integer);
        for (seen_ids[0..i]) |prev| if (prev == uid) return error.InvalidStore;
        seen_ids[i] = uid;
        const g = Grant{
            .id = uid,
            .app_id = try allocator.dupe(u8, app.string),
            .capabilities = @intCast(caps.integer),
            .persist_mode = @intCast(mode.integer),
            .credential = try allocator.dupe(u8, cred.string),
        };
        try grants.append(allocator, g);
    }
    return grants.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const single = [_]Zone{.{ .width = 1920, .height = 1080, .x = 0, .y = 0 }};
const dual = [_]Zone{
    .{ .width = 1920, .height = 1080, .x = 0, .y = 0 },
    .{ .width = 1280, .height = 1024, .x = 1920, .y = 0 },
};

test "zone containment is half-open and supports negative offsets" {
    const z = Zone{ .width = 100, .height = 50, .x = -100, .y = -50 };
    try testing.expect(z.contains(.{ .x = -100, .y = -50 }));
    try testing.expect(z.contains(.{ .x = -0.001, .y = -0.001 }));
    try testing.expect(!z.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(!z.contains(.{ .x = -100.001, .y = -25 }));
    try testing.expect(!z.contains(.{ .x = -50, .y = 0 }));
}

test "single-pixel corner zone" {
    const z = [_]Zone{.{ .width = 1, .height = 1, .x = 5, .y = 5 }};
    try testing.expect(insideZones(&z, .{ .x = 5, .y = 5 }));
    try testing.expect(!insideZones(&z, .{ .x = 6, .y = 5 }));
    try testing.expect(validateBarrier(&z, .{ .id = 1, .x1 = 6, .y1 = 5, .x2 = 6, .y2 = 6 }));
    try testing.expect(findCrossing(&z, &.{.{ .id = 1, .x1 = 6, .y1 = 5, .x2 = 6, .y2 = 6 }}, .{ .x = 5, .y = 5 }, .{ .x = 7, .y = 5 }) != null);
}

test "barrier validation rejects diagonals, points, zero ids and off-edge segments" {
    try testing.expect(!validateBarrier(&single, .{ .id = 0, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1080 }));
    try testing.expect(!validateBarrier(&single, .{ .id = 1, .x1 = 0, .y1 = 0, .x2 = 100, .y2 = 100 }));
    try testing.expect(!validateBarrier(&single, .{ .id = 1, .x1 = 5, .y1 = 5, .x2 = 5, .y2 = 5 }));
    try testing.expect(!validateBarrier(&single, .{ .id = 1, .x1 = 1921, .y1 = 0, .x2 = 1921, .y2 = 1080 }));
    try testing.expect(!validateBarrier(&single, .{ .id = 1, .x1 = 1920, .y1 = -1, .x2 = 1920, .y2 = 1081 }));
    try testing.expect(!validateBarrier(&single, .{ .id = 1, .x1 = 100, .y1 = 540, .x2 = 200, .y2 = 540 }));
}

test "exposed exterior edges are valid on all four sides" {
    try testing.expect(validateBarrier(&single, .{ .id = 1, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1080 }));
    try testing.expect(validateBarrier(&single, .{ .id = 2, .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 1080 }));
    try testing.expect(validateBarrier(&single, .{ .id = 3, .x1 = 0, .y1 = 0, .x2 = 1920, .y2 = 0 }));
    try testing.expect(validateBarrier(&single, .{ .id = 4, .x1 = 0, .y1 = 1080, .x2 = 1920, .y2 = 1080 }));
    // Reversed endpoint order is normalized, not rejected.
    try testing.expect(validateBarrier(&single, .{ .id = 5, .x1 = 1920, .y1 = 1080, .x2 = 1920, .y2 = 0 }));
}

test "shared interior edges between adjacent zones are rejected" {
    // The edge x=1920 belongs to both zones.
    try testing.expect(!validateBarrier(&dual, .{ .id = 1, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1024 }));
    // The exterior right edge of the second zone is exposed.
    try testing.expect(validateBarrier(&dual, .{ .id = 2, .x1 = 3200, .y1 = 0, .x2 = 3200, .y2 = 1024 }));
    // A gap-facing edge is exposed even though another zone exists elsewhere.
    const gapped = [_]Zone{
        .{ .width = 100, .height = 100, .x = 0, .y = 0 },
        .{ .width = 100, .height = 100, .x = 200, .y = 0 },
    };
    try testing.expect(validateBarrier(&gapped, .{ .id = 3, .x1 = 100, .y1 = 0, .x2 = 100, .y2 = 100 }));
    // Partial overlap with a neighbor's extent still makes the edge shared.
    const stacked = [_]Zone{
        .{ .width = 100, .height = 100, .x = 0, .y = 0 },
        .{ .width = 100, .height = 100, .x = 100, .y = 50 },
    };
    try testing.expect(!validateBarrier(&stacked, .{ .id = 4, .x1 = 100, .y1 = 0, .x2 = 100, .y2 = 100 }));
    try testing.expect(validateBarrier(&stacked, .{ .id = 5, .x1 = 100, .y1 = 0, .x2 = 100, .y2 = 50 }));
}

test "crossing requires leaving the zone set" {
    const barriers = [_]Barrier{.{ .id = 7, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1080 }};
    // Inside -> outside across the barrier activates with overshoot preserved.
    const c = findCrossing(&single, &barriers, .{ .x = 1910, .y = 500 }, .{ .x = 1950, .y = 500 }).?;
    try testing.expectEqual(@as(u32, 7), c.barrier_id);
    try testing.expectApproxEqAbs(@as(f64, 1920), c.point.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.25), c.t, 1e-9);
    // Outside -> inside never activates.
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1950, .y = 500 }, .{ .x = 1910, .y = 500 }) == null);
    // Inside -> inside never activates.
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 100, .y = 500 }, .{ .x = 1900, .y = 500 }) == null);
    // Zero-length motion never activates.
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1919, .y = 500 }, .{ .x = 1919, .y = 500 }) == null);
}

test "crossing between two local zones does not activate" {
    const barriers = [_]Barrier{.{ .id = 1, .x1 = 3200, .y1 = 0, .x2 = 3200, .y2 = 1024 }};
    try testing.expect(findCrossing(&dual, &barriers, .{ .x = 1000, .y = 500 }, .{ .x = 2500, .y = 500 }) == null);
}

test "one-event motion across outputs hits the far exterior barrier" {
    const barriers = [_]Barrier{.{ .id = 9, .x1 = 3200, .y1 = 0, .x2 = 3200, .y2 = 1024 }};
    const c = findCrossing(&dual, &barriers, .{ .x = 100, .y = 500 }, .{ .x = 3300, .y = 500 }).?;
    try testing.expectEqual(@as(u32, 9), c.barrier_id);
    try testing.expectApproxEqAbs(@as(f64, 3200), c.point.x, 1e-9);
}

test "barrier endpoints are inclusive and misses outside the segment pass" {
    const barriers = [_]Barrier{.{ .id = 3, .x1 = 1920, .y1 = 100, .x2 = 1920, .y2 = 200 }};
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1900, .y = 100 }, .{ .x = 1940, .y = 100 }) != null);
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1900, .y = 200 }, .{ .x = 1940, .y = 200 }) != null);
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1900, .y = 99 }, .{ .x = 1940, .y = 99 }) == null);
    try testing.expect(findCrossing(&single, &barriers, .{ .x = 1900, .y = 201 }, .{ .x = 1940, .y = 201 }) == null);
}

test "resting exactly on the barrier line and moving outward activates" {
    const barriers = [_]Barrier{.{ .id = 4, .x1 = 0, .y1 = 0, .x2 = 1920, .y2 = 0 }};
    const c = findCrossing(&single, &barriers, .{ .x = 500, .y = 0 }, .{ .x = 500, .y = -10 }).?;
    try testing.expectEqual(@as(u32, 4), c.barrier_id);
    try testing.expectApproxEqAbs(@as(f64, 0), c.t, 1e-9);
}

test "simultaneous corner crossing picks the first barrier in set order" {
    const corner = [_]Zone{.{ .width = 100, .height = 100, .x = 0, .y = 0 }};
    const barriers = [_]Barrier{
        .{ .id = 2, .x1 = 0, .y1 = 100, .x2 = 100, .y2 = 100 },
        .{ .id = 1, .x1 = 100, .y1 = 0, .x2 = 100, .y2 = 100 },
    };
    const c = findCrossing(&corner, &barriers, .{ .x = 90, .y = 90 }, .{ .x = 130, .y = 130 }).?;
    try testing.expectEqual(@as(u32, 2), c.barrier_id);
    // A segment that only crosses the right edge reports that barrier.
    const d = findCrossing(&corner, &barriers, .{ .x = 95, .y = 90 }, .{ .x = 125, .y = 130 }).?;
    try testing.expectEqual(@as(u32, 1), d.barrier_id);
}

test "negative layout coordinates cross correctly" {
    const zones = [_]Zone{.{ .width = 1920, .height = 1080, .x = -1920, .y = -540 }};
    const barriers = [_]Barrier{.{ .id = 5, .x1 = -1920, .y1 = -540, .x2 = -1920, .y2 = 540 }};
    const c = findCrossing(&zones, &barriers, .{ .x = -1900, .y = 0 }, .{ .x = -1950, .y = 0 }).?;
    try testing.expectEqual(@as(u32, 5), c.barrier_id);
    try testing.expectApproxEqAbs(@as(f64, -1920), c.point.x, 1e-9);
}

fn repeated(comptime c: u8) [64]u8 {
    var out: [64]u8 = undefined;
    for (&out) |*b| b.* = c;
    return out;
}
const cred_a = repeated('a');
const cred_b = repeated('b');
const cred_c = repeated('c');
const cred_A = repeated('A');
const cred_hex: [64]u8 = ("0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef").*;

test "grant restore matching enforces identity, subset and no escalation" {
    const g = Grant{ .id = 1, .app_id = "org.example.App", .capabilities = 3, .persist_mode = 2, .credential = &cred_a };
    try testing.expect(restoreMatches(g, "org.example.App", 2, 1, &cred_a));
    try testing.expect(restoreMatches(g, "org.example.App", 3, 2, &cred_a));
    try testing.expect(!restoreMatches(g, "org.example.Other", 2, 1, &cred_a));
    try testing.expect(!restoreMatches(g, "org.example.App", 2, 1, &cred_b));
    try testing.expect(!restoreMatches(g, "org.example.App", 4, 1, &cred_a));
    try testing.expect(!restoreMatches(g, "org.example.App", 0, 1, &cred_a));
    const once = Grant{ .id = 2, .app_id = "", .capabilities = 2, .persist_mode = 1, .credential = &cred_c };
    try testing.expect(restoreMatches(once, "", 2, 0, &cred_c));
    try testing.expect(!restoreMatches(once, "", 2, 2, &cred_c));
    try testing.expect(!restoreMatches(once, "x", 2, 0, &cred_c));
}

test "grant store round trip and rejection of malformed content" {
    const a = testing.allocator;
    const grants = [_]Grant{
        .{ .id = 1, .app_id = "org.example.App", .capabilities = 3, .persist_mode = 2, .credential = &cred_a },
        .{ .id = 2, .app_id = "", .capabilities = 1, .persist_mode = 1, .credential = &cred_hex },
    };
    const bytes = try serializeGrants(a, &grants);
    defer a.free(bytes);
    const parsed = try parseGrants(a, bytes);
    defer freeGrants(a, parsed);
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("org.example.App", parsed[0].app_id);
    try testing.expectEqual(@as(u32, 3), parsed[0].capabilities);
    try testing.expectEqualStrings("", parsed[1].app_id);

    try testing.expectError(error.InvalidStore, parseGrants(a, "{}"));
    try testing.expectError(error.InvalidStore, parseGrants(a, "{\"schema\":2,\"grants\":[]}"));
    try testing.expectError(error.InvalidStore, parseGrants(a, "{\"schema\":1,\"grants\":[{\"id\":1,\"app_id\":\"a\",\"capabilities\":3,\"persist_mode\":2,\"credential\":\"short\"}]}"));
    try testing.expectError(error.InvalidStore, parseGrants(a, comptime std.fmt.comptimePrint("{{\"schema\":1,\"grants\":[{{\"id\":1,\"app_id\":\"a\",\"capabilities\":3,\"persist_mode\":0,\"credential\":\"{s}\"}}]}}", .{cred_a})));
    try testing.expectError(error.InvalidStore, parseGrants(a, comptime std.fmt.comptimePrint("{{\"schema\":1,\"grants\":[{{\"id\":1,\"app_id\":\"a\",\"capabilities\":3,\"persist_mode\":2,\"credential\":\"{s}\"}}]}}", .{cred_A})));
}
