// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const wm = @import("../config/wm.zig");
const scaling = @import("scaling");
const color_filter = @import("../../color_filter.zig");
pub const tearing_policy = @import("../../tearing_policy.zig");

pub const max_outputs = 64;
pub const max_profiles = 16;
pub const max_profile_outputs = 32;
pub const Text = wm.Text;
pub const Transform = enum { normal, rotate_90, rotate_180, rotate_270, flipped, flipped_90, flipped_180, flipped_270 };

pub fn rotateClockwise(transform: Transform) Transform {
    return switch (transform) {
        .normal => .rotate_90,
        .rotate_90 => .rotate_180,
        .rotate_180 => .rotate_270,
        .rotate_270 => .normal,
        .flipped => .flipped_90,
        .flipped_90 => .flipped_180,
        .flipped_180 => .flipped_270,
        .flipped_270 => .flipped,
    };
}

pub const Mode = struct { width: i32, height: i32, refresh_mhz: ?i32 = null };

/// Requested HDR peak-luminance preset. `auto` resolves against the EDID
/// CTA-861 desired-content luminances when the output applies.
pub const HdrLevelChoice = enum { auto, l100, l400, l600, l1000 };

pub const Spec = struct {
    /// Source table ordinal; scoped to this configuration generation.
    declaration: usize = 0,
    valid: bool = true,
    name: Text = .{},
    edid: Text = .{},
    /// null inherits; an empty name explicitly restores extended mode.
    mirror_of: ?Text = null,
    enabled: ?bool = null,
    mode: ?Mode = null,
    scale: ?f32 = null,
    transform: ?Transform = null,
    x: ?i32 = null,
    y: ?i32 = null,
    adaptive_sync: ?bool = null,
    fullscreen_only_adaptive_sync: ?bool = null,
    /// Independent per-output tearing policy (jay-style). null inherits.
    tearing: ?tearing_policy.Mode = null,
    /// Cursor-only VRR refresh cap in Hz (jay `vrr.cursor-hz`). null inherits/unbounded.
    vrr_cursor_hz: ?f64 = null,
    hdr: ?bool = null,
    hdr_level: ?HdrLevelChoice = null,
    /// SDR diffuse white luminance on the HDR output, in cd/m². Mirrors the
    /// 80–1000 range enforced by the compositor's output_hdr module.
    sdr_white_level: ?f64 = null,
    auto_hdr: ?bool = null,
    auto_hdr_boost: ?f64 = null,
    /// Per-output colorblind daltonization filter override. When null, the
    /// global wm.toml [accessibility] default applies.
    color_filter: ?color_filter.Mode = null,
    color_filter_strength: ?f64 = null,
    /// Preferred output for compositor actions which do not yet have an
    /// explicitly selected output. Optional so later matching specs can clear
    /// a wildcard/default declaration with `primary = false`.
    primary: ?bool = null,

    pub fn hasDisplayField(spec: *const Spec) bool {
        return spec.mirror_of != null or spec.enabled != null or spec.mode != null or spec.scale != null or spec.transform != null or spec.x != null or spec.adaptive_sync != null or spec.fullscreen_only_adaptive_sync != null or spec.tearing != null or spec.vrr_cursor_hz != null or spec.hdr != null or spec.hdr_level != null or spec.sdr_white_level != null or spec.auto_hdr != null or spec.auto_hdr_boost != null or spec.color_filter != null or spec.color_filter_strength != null or spec.primary != null;
    }
};

pub const Profile = struct {
    declaration: usize = 0,
    name: Text = .{},
    outputs: [max_profile_outputs]Spec = undefined,
    output_count: u8 = 0,
};

pub const Snapshot = struct {
    unknown_fields: usize = 0,
    rejected_declarations: usize = 0,
    apply_on_start: bool = true,
    apply_on_start_set: bool = false,
    apply_on_reload: bool = true,
    apply_on_reload_set: bool = false,
    fallback_profile: Text = .{},
    fallback_profile_set: bool = false,
    identify_by: Text = defaultIdentifyBy(),
    identify_by_set: bool = false,
    rollback_seconds: u16 = 0,
    rollback_seconds_set: bool = false,
    /// True only when this source contains explicit top-level declarative
    /// output policy. Profiles alone are persisted state and intentionally do
    /// not opt a legacy wm.toml configuration into outputs.toml precedence.
    declarative: bool = false,
    outputs: [max_outputs]Spec = undefined,
    output_count: u8 = 0,
    profiles: [max_profiles]Profile = undefined,
    profile_count: u8 = 0,

    pub fn profile(snapshot: *const Snapshot, name: []const u8) ?*const Profile {
        for (snapshot.profiles[0..snapshot.profile_count]) |*entry| if (std.mem.eql(u8, entry.name.slice(), name)) return entry;
        return null;
    }
};

pub fn effectiveApplyOnStart(legacy: *const Snapshot, preferred: *const Snapshot) bool {
    if (preferred.declarative and preferred.apply_on_start_set) return preferred.apply_on_start;
    return legacy.apply_on_start;
}

pub fn effectiveApplyOnReload(legacy: *const Snapshot, preferred: *const Snapshot) bool {
    if (preferred.declarative and preferred.apply_on_reload_set) return preferred.apply_on_reload;
    return legacy.apply_on_reload;
}

pub fn effectiveFallbackProfile(legacy: *const Snapshot, preferred: *const Snapshot) []const u8 {
    if (preferred.declarative and preferred.fallback_profile_set) return preferred.fallback_profile.slice();
    return legacy.fallback_profile.slice();
}

pub fn effectiveProfile(legacy: *const Snapshot, preferred: *const Snapshot, name: []const u8) ?*const Profile {
    if (preferred.declarative) return preferred.profile(name) orelse legacy.profile(name);
    return legacy.profile(name) orelse preferred.profile(name);
}

/// Populate the specs in their fold order. In legacy mode this exactly retains
/// the previous all-or-nothing wm.toml fallback. After outputs.toml opts in,
/// wm.toml is the base and outputs.toml entries are later overrides.
pub fn configuredSpecs(legacy: *const Snapshot, preferred: *const Snapshot, destination: []Spec) []const Spec {
    var count: usize = 0;
    for (legacy.outputs[0..legacy.output_count]) |entry| if (entry.hasDisplayField()) {
        if (count == destination.len) return destination[0..count];
        destination[count] = entry;
        count += 1;
    };
    if (preferred.declarative) {
        for (preferred.outputs[0..preferred.output_count]) |entry| if (entry.hasDisplayField()) {
            if (count == destination.len) return destination[0..count];
            destination[count] = entry;
            count += 1;
        };
    } else if (count == 0) {
        for (preferred.outputs[0..preferred.output_count]) |entry| {
            if (count == destination.len) return destination[0..count];
            destination[count] = entry;
            count += 1;
        }
    }
    return destination[0..count];
}

/// True when a declaration changes output state (as opposed to only selecting
/// the preferred primary output, which is resolved dynamically from config).
pub fn hasStateField(spec: *const Spec) bool {
    return spec.mirror_of != null or spec.enabled != null or spec.mode != null or spec.scale != null or spec.transform != null or spec.x != null or spec.adaptive_sync != null or spec.fullscreen_only_adaptive_sync != null or spec.tearing != null or spec.vrr_cursor_hz != null or spec.hdr != null or spec.hdr_level != null or spec.sdr_white_level != null or spec.auto_hdr != null or spec.auto_hdr_boost != null or spec.color_filter != null or spec.color_filter_strength != null;
}

const state_fields = .{
    "enabled",
    "mode",
    "scale",
    "transform",
    "adaptive_sync",
    "fullscreen_only_adaptive_sync",
    "tearing",
    "vrr_cursor_hz",
    "hdr",
    "hdr_level",
    "sdr_white_level",
    "auto_hdr",
    "auto_hdr_boost",
    "color_filter",
    "color_filter_strength",
};

/// Fold one matching declaration into the accumulated per-output policy.
/// Later matching declarations override earlier ones, preserving the
/// configuredSpecs wildcard-then-specific order.
pub fn mergeResolved(resolved: *Spec, spec: *const Spec) void {
    if (spec.mirror_of) |value| resolved.mirror_of = value;
    inline for (state_fields) |field| {
        if (@field(spec, field)) |value| @field(resolved, field) = value;
    }
    if (spec.x) |x| {
        resolved.x = x;
        resolved.y = spec.y;
    }
}

fn optionalTextEql(a: ?Text, b: ?Text) bool {
    if ((a == null) != (b == null)) return false;
    const left = a orelse return true;
    const right = b.?;
    if (left.len != right.len) return false;
    if (left.len == 0) return true;
    return std.mem.eql(u8, left.bytes[0..left.len], right.bytes[0..right.len]);
}

/// Return only the fields a reload changed from `previous` to `next`.
/// Removed declarations return null fields (runtime state is retained); an
/// explicit new value wins. Primary selection is handled dynamically and is
/// intentionally not part of the state diff.
pub fn changedSpec(previous: ?Spec, next: ?Spec) ?Spec {
    var old: Spec = .{};
    if (previous) |value| old = value;
    const new = next orelse return null;
    var diff: Spec = .{};
    var changed = false;
    if (!optionalTextEql(old.mirror_of, new.mirror_of)) {
        if (new.mirror_of) |value| {
            diff.mirror_of = value;
            changed = true;
        }
    }
    inline for (state_fields) |field| {
        if (!std.meta.eql(@field(old, field), @field(new, field))) {
            if (@field(new, field)) |value| {
                @field(diff, field) = value;
                changed = true;
            }
        }
    }
    if (old.x != new.x or old.y != new.y) {
        if (new.x) |x| {
            diff.x = x;
            diff.y = new.y;
            changed = true;
        }
    }
    return if (changed) diff else null;
}

fn defaultIdentifyBy() Text {
    var value: Text = .{};
    _ = value.set("edid");
    return value;
}

const Section = enum { none, display, output, profile, profile_output };

pub fn parse(source: []const u8) Snapshot {
    var snapshot: Snapshot = .{};
    var section: Section = .none;
    var output: ?Spec = null;
    var profile: ?Profile = null;
    var profile_output: ?Spec = null;
    var declaration: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = wm.cleanLine(raw);
        if (line.len == 0) continue;
        if (line[0] == '[') {
            declaration += 1;
            flushOutput(&snapshot, &output);
            flushProfileOutput(&snapshot, &profile, &profile_output);
            if (!std.mem.eql(u8, line, "[[display.profile.output]]")) flushProfile(&snapshot, &profile);
            if (std.mem.eql(u8, line, "[display]")) section = .display else if (std.mem.eql(u8, line, "[[output]]")) {
                section = .output;
                output = .{ .declaration = declaration };
            } else if (std.mem.eql(u8, line, "[[display.profile]]")) {
                section = .profile;
                profile = .{ .declaration = declaration };
            } else if (std.mem.eql(u8, line, "[[display.profile.output]]")) {
                section = .profile_output;
                profile_output = .{ .declaration = declaration };
            } else section = .none;
            continue;
        }
        const equal = wm.indexUnquoted(line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equal], " \t");
        const raw_value = std.mem.trim(u8, line[equal + 1 ..], " \t");
        const value = wm.unquote(raw_value);
        switch (section) {
            .display => {
                if (!knownPolicyKey(key)) snapshot.unknown_fields += 1;
                if ((std.mem.eql(u8, key, "apply_on_start") or std.mem.eql(u8, key, "apply_on_reload")) and parseBool(value) == null) snapshot.rejected_declarations += 1;
                if (std.mem.eql(u8, key, "rollback_seconds")) _ = std.fmt.parseInt(u16, value, 10) catch blk: {
                    snapshot.rejected_declarations += 1;
                    break :blk 0;
                };
                if (std.mem.eql(u8, key, "fallback_profile") or std.mem.eql(u8, key, "identify_by")) {
                    var text: Text = .{};
                    if (!text.set(value)) snapshot.rejected_declarations += 1;
                }
                applyDisplay(&snapshot, key, value);
            },
            .output => if (output) |*entry| {
                if (!knownSpecKey(key)) snapshot.unknown_fields += 1;
                applySpec(entry, key, raw_value);
            },
            .profile => if (profile) |*entry| {
                if (std.mem.eql(u8, key, "name")) {
                    _ = entry.name.set(value);
                } else snapshot.unknown_fields += 1;
            },
            .profile_output => if (profile_output) |*entry| {
                if (!knownSpecKey(key)) snapshot.unknown_fields += 1;
                applySpec(entry, key, raw_value);
            },
            .none => {},
        }
    }
    flushOutput(&snapshot, &output);
    flushProfileOutput(&snapshot, &profile, &profile_output);
    flushProfile(&snapshot, &profile);
    return snapshot;
}

fn applyDisplay(snapshot: *Snapshot, key: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, key, "apply_on_start")) if (parseBool(value)) |parsed| {
        snapshot.apply_on_start = parsed;
        snapshot.apply_on_start_set = true;
        snapshot.declarative = true;
    };
    if (std.mem.eql(u8, key, "apply_on_reload")) if (parseBool(value)) |parsed| {
        snapshot.apply_on_reload = parsed;
        snapshot.apply_on_reload_set = true;
        snapshot.declarative = true;
    };
    if (std.mem.eql(u8, key, "fallback_profile")) if (snapshot.fallback_profile.set(value)) {
        snapshot.fallback_profile_set = true;
        snapshot.declarative = true;
    };
    if (std.mem.eql(u8, key, "identify_by")) if (snapshot.identify_by.set(value)) {
        snapshot.identify_by_set = true;
    };
    if (std.mem.eql(u8, key, "rollback_seconds")) if (std.fmt.parseInt(u16, value, 10)) |parsed| {
        snapshot.rollback_seconds = parsed;
        snapshot.rollback_seconds_set = true;
    } else |_| {};
}

fn applySpec(spec: *Spec, key: []const u8, raw_value: []const u8) void {
    const value = wm.unquote(raw_value);
    if (std.mem.eql(u8, key, "name")) _ = spec.name.set(value);
    if (std.mem.eql(u8, key, "mirror_of")) {
        var name: Text = .{};
        if (!name.set(value) or std.mem.indexOfAny(u8, value, "*?\n\r") != null) {
            spec.valid = false;
            return;
        }
        spec.mirror_of = name;
    }
    if (std.mem.eql(u8, key, "edid")) _ = spec.edid.set(value);
    if (std.mem.eql(u8, key, "enabled")) spec.enabled = parseBool(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "mode")) spec.mode = parseMode(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "scale")) spec.scale = parseScale(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "transform")) spec.transform = parseTransform(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "position")) {
        const position = parsePosition(raw_value) orelse {
            spec.valid = false;
            return;
        };
        spec.x = position[0];
        spec.y = position[1];
    }
    if (std.mem.eql(u8, key, "adaptive_sync")) spec.adaptive_sync = parseBool(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "fullscreen_only_adaptive_sync")) spec.fullscreen_only_adaptive_sync = parseBool(raw_value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "tearing")) spec.tearing = tearing_policy.Mode.parse(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "vrr_cursor_hz")) spec.vrr_cursor_hz = parseVrrCursorHz(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "hdr")) spec.hdr = parseBool(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "hdr_level")) spec.hdr_level = parseHdrLevelChoice(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "sdr_white_level")) spec.sdr_white_level = parseSdrWhiteLevel(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "auto_hdr")) spec.auto_hdr = parseBool(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "auto_hdr_boost")) spec.auto_hdr_boost = parseAutoHdrBoost(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "color_filter")) spec.color_filter = color_filter.Mode.parse(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "color_filter_strength")) spec.color_filter_strength = parseAutoHdrBoost(value) orelse {
        spec.valid = false;
        return;
    };
    if (std.mem.eql(u8, key, "primary")) spec.primary = parseBool(value) orelse {
        spec.valid = false;
        return;
    };
}

pub fn parseMode(value: []const u8) ?Mode {
    const x = std.mem.indexOfScalar(u8, value, 'x') orelse return null;
    const at = std.mem.indexOfScalarPos(u8, value, x + 1, '@');
    const width = std.fmt.parseInt(i32, value[0..x], 10) catch return null;
    const height = std.fmt.parseInt(i32, value[x + 1 .. at orelse value.len], 10) catch return null;
    if (width <= 0 or height <= 0) return null;
    var mode: Mode = .{ .width = width, .height = height };
    if (at) |index| {
        const hz = std.fmt.parseFloat(f64, value[index + 1 ..]) catch return null;
        if (!std.math.isFinite(hz) or hz <= 0) return null;
        const mhz = @round(hz * 1000.0);
        if (mhz < 1 or mhz > std.math.maxInt(i32)) return null;
        mode.refresh_mhz = @intFromFloat(mhz);
    }
    return mode;
}

fn parseScale(value: []const u8) ?f32 {
    const scale = std.fmt.parseFloat(f32, value) catch return null;
    if (!std.math.isFinite(scale)) return null;
    if (scaling.clampScale(scale) != scale) return null;
    return scaling.normalizeScale(scale);
}

pub fn parseHdrLevelChoice(value: []const u8) ?HdrLevelChoice {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "100")) return .l100;
    if (std.mem.eql(u8, value, "400")) return .l400;
    if (std.mem.eql(u8, value, "600")) return .l600;
    if (std.mem.eql(u8, value, "1000")) return .l1000;
    return null;
}

pub fn hdrLevelChoiceName(choice: HdrLevelChoice) []const u8 {
    return switch (choice) {
        .auto => "auto",
        .l100 => "100",
        .l400 => "400",
        .l600 => "600",
        .l1000 => "1000",
    };
}

fn parseSdrWhiteLevel(value: []const u8) ?f64 {
    const white = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(white) and white >= 80.0 and white <= 1000.0) white else null;
}

fn parseAutoHdrBoost(value: []const u8) ?f64 {
    const boost = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(boost) and boost >= 0.0 and boost <= 1.0) boost else null;
}

fn parseVrrCursorHz(value: []const u8) ?f64 {
    const hz = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(hz) and hz > 0.0) hz else null;
}

pub fn parseTransform(value: []const u8) ?Transform {
    if (std.mem.eql(u8, value, "normal")) return .normal;
    if (std.mem.eql(u8, value, "90")) return .rotate_90;
    if (std.mem.eql(u8, value, "180")) return .rotate_180;
    if (std.mem.eql(u8, value, "270")) return .rotate_270;
    if (std.mem.eql(u8, value, "flipped")) return .flipped;
    if (std.mem.eql(u8, value, "flipped-90")) return .flipped_90;
    if (std.mem.eql(u8, value, "flipped-180")) return .flipped_180;
    if (std.mem.eql(u8, value, "flipped-270")) return .flipped_270;
    return null;
}

fn parsePosition(value: []const u8) ?[2]i32 {
    if (value.len < 5 or value[0] != '[' or value[value.len - 1] != ']') return null;
    const comma = std.mem.indexOfScalar(u8, value, ',') orelse return null;
    return .{
        std.fmt.parseInt(i32, std.mem.trim(u8, value[1..comma], " \t"), 10) catch return null,
        std.fmt.parseInt(i32, std.mem.trim(u8, value[comma + 1 .. value.len - 1], " \t"), 10) catch return null,
    };
}

fn parseBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

fn flushOutput(snapshot: *Snapshot, pending: *?Spec) void {
    defer pending.* = null;
    const entry = pending.* orelse return;
    if (!entry.valid or (entry.name.empty() and entry.edid.empty()) or snapshot.output_count == max_outputs) {
        snapshot.rejected_declarations += 1;
        return;
    }
    snapshot.outputs[snapshot.output_count] = entry;
    snapshot.output_count += 1;
    if (entry.hasDisplayField() or entry.primary != null) snapshot.declarative = true;
}
fn flushProfileOutput(snapshot: *Snapshot, profile: *?Profile, pending: *?Spec) void {
    defer pending.* = null;
    const entry = pending.* orelse return;
    const target = if (profile.*) |*p| p else {
        snapshot.rejected_declarations += 1;
        return;
    };
    if (!entry.valid or (entry.name.empty() and entry.edid.empty()) or target.output_count == max_profile_outputs) {
        snapshot.rejected_declarations += 1;
        return;
    }
    target.outputs[target.output_count] = entry;
    target.output_count += 1;
}
fn flushProfile(snapshot: *Snapshot, pending: *?Profile) void {
    defer pending.* = null;
    const entry = pending.* orelse return;
    if (entry.name.empty() or snapshot.profile_count == max_profiles) {
        snapshot.rejected_declarations += 1;
        return;
    }
    snapshot.profiles[snapshot.profile_count] = entry;
    snapshot.profile_count += 1;
}

test "output config parses display specs and profiles" {
    const snapshot = parse(
        \\[display]
        \\fallback_profile = "safe"
        \\rollback_seconds = 12
        \\[[output]]
        \\name = "DP-*"
        \\mode = "2560x1440@143.999"
        \\scale = 1.25
        \\transform = "flipped-90"
        \\adaptive_sync = true
        \\hdr = true
        \\hdr_level = 400
        \\sdr_white_level = 180
        \\auto_hdr = true
        \\auto_hdr_boost = 0.7
        \\primary = true
        \\[[display.profile]]
        \\name = "safe"
        \\[[display.profile.output]]
        \\name = "eDP-1"
        \\position = [0, 0]
    );
    try std.testing.expectEqual(@as(u8, 1), snapshot.output_count);
    try std.testing.expectEqual(@as(i32, 143999), snapshot.outputs[0].mode.?.refresh_mhz.?);
    try std.testing.expectEqual(Transform.flipped_90, snapshot.outputs[0].transform.?);
    try std.testing.expectEqual(true, snapshot.outputs[0].hdr.?);
    try std.testing.expectEqual(HdrLevelChoice.l400, snapshot.outputs[0].hdr_level.?);
    try std.testing.expectEqual(@as(f64, 180.0), snapshot.outputs[0].sdr_white_level.?);
    try std.testing.expectEqual(true, snapshot.outputs[0].auto_hdr.?);
    try std.testing.expectEqual(@as(f64, 0.7), snapshot.outputs[0].auto_hdr_boost.?);
    try std.testing.expectEqual(true, snapshot.outputs[0].primary.?);
    try std.testing.expectEqual(@as(u8, 1), snapshot.profile_count);
    try std.testing.expectEqual(@as(u8, 1), snapshot.profiles[0].output_count);
    try std.testing.expectEqual(@as(i32, 0), snapshot.profiles[0].outputs[0].x.?);
}

test "primary preserves an explicit false override" {
    const snapshot = parse(
        \\[[output]]
        \\name = "*"
        \\primary = true
        \\[[output]]
        \\name = "HDMI-A-1"
        \\primary = false
    );
    try std.testing.expectEqual(@as(u8, 2), snapshot.output_count);
    try std.testing.expectEqual(true, snapshot.outputs[0].primary.?);
    try std.testing.expectEqual(false, snapshot.outputs[1].primary.?);
    var destination: [max_outputs * 2]Spec = undefined;
    const empty: Snapshot = .{};
    const folded = configuredSpecs(&empty, &snapshot, &destination);
    try std.testing.expectEqual(@as(usize, 2), folded.len);
    try std.testing.expectEqual(false, folded[1].primary.?);
}

test "mode scale and transform validation matches outputd contract" {
    try std.testing.expect(parseMode("1920x1080@60") != null);
    try std.testing.expect(parseMode("1920-by-1080") == null);
    try std.testing.expect(parseScale("0.49") == null);
    try std.testing.expect(parseScale("3.0") != null);
    try std.testing.expect(parseTransform("45") == null);
}

test "clockwise output rotation cycles normal and reflected transforms" {
    try std.testing.expectEqual(Transform.rotate_90, rotateClockwise(.normal));
    try std.testing.expectEqual(Transform.rotate_180, rotateClockwise(.rotate_90));
    try std.testing.expectEqual(Transform.rotate_270, rotateClockwise(.rotate_180));
    try std.testing.expectEqual(Transform.normal, rotateClockwise(.rotate_270));
    try std.testing.expectEqual(Transform.flipped_90, rotateClockwise(.flipped));
    try std.testing.expectEqual(Transform.flipped_180, rotateClockwise(.flipped_90));
    try std.testing.expectEqual(Transform.flipped_270, rotateClockwise(.flipped_180));
    try std.testing.expectEqual(Transform.flipped, rotateClockwise(.flipped_270));
}

test "hdr level and sdr white level reject unsupported values" {
    try std.testing.expect(parseMode("1920x1080@1e300") == null);
    try std.testing.expect(parseMode("1920x1080@0.00001") == null);
    try std.testing.expectEqual(HdrLevelChoice.auto, parseHdrLevelChoice("auto").?);
    try std.testing.expectEqual(HdrLevelChoice.l600, parseHdrLevelChoice("600").?);
    try std.testing.expectEqual(HdrLevelChoice.l1000, parseHdrLevelChoice("1000").?);
    try std.testing.expect(parseHdrLevelChoice("500") == null);
    try std.testing.expect(parseSdrWhiteLevel("79") == null);
    try std.testing.expect(parseSdrWhiteLevel("1000") != null);
    try std.testing.expect(parseSdrWhiteLevel("1000.5") == null);
    const snapshot = parse(
        \\[[output]]
        \\name = "DP-1"
        \\hdr_level = 600
    );
    try std.testing.expectEqual(@as(u8, 1), snapshot.output_count);
    try std.testing.expectEqual(HdrLevelChoice.l600, snapshot.outputs[0].hdr_level.?);
    const unsupported = parse(
        \\[[output]]
        \\name = "DP-1"
        \\hdr_level = 500
    );
    try std.testing.expectEqual(@as(u8, 0), unsupported.output_count);
    const out_of_range = parse(
        \\[[output]]
        \\name = "DP-1"
        \\auto_hdr_boost = 1.5
    );
    try std.testing.expectEqual(@as(u8, 0), out_of_range.output_count);
}

test "output color filter spec parses modes and strength, rejects invalid" {
    const snapshot = parse(
        \\[[output]]
        \\name = "DP-1"
        \\color_filter = "deuteranopia"
        \\color_filter_strength = 0.6
    );
    try std.testing.expectEqual(@as(u8, 1), snapshot.output_count);
    try std.testing.expectEqual(color_filter.Mode.deuteranopia, snapshot.outputs[0].color_filter.?);
    try std.testing.expectEqual(@as(f64, 0.6), snapshot.outputs[0].color_filter_strength.?);
    try std.testing.expect(snapshot.outputs[0].hasDisplayField());
    const bad_mode = parse(
        \\[[output]]
        \\name = "DP-1"
        \\color_filter = "bogus"
    );
    try std.testing.expectEqual(@as(u8, 0), bad_mode.output_count);
    const bad_strength = parse(
        \\[[output]]
        \\name = "DP-1"
        \\color_filter_strength = 1.5
    );
    try std.testing.expectEqual(@as(u8, 0), bad_strength.output_count);
}

test "declarative presence distinguishes policy from persisted profiles" {
    const persisted_only = parse(
        \\[[display.profile]]
        \\name = "dock"
        \\[[display.profile.output]]
        \\name = "DP-1"
        \\scale = 1.25
    );
    try std.testing.expect(!persisted_only.declarative);

    const compatibility_only = parse(
        \\[display]
        \\identify_by = "name"
        \\rollback_seconds = 10
    );
    try std.testing.expect(!compatibility_only.declarative);
    try std.testing.expect(compatibility_only.identify_by_set);
    try std.testing.expect(compatibility_only.rollback_seconds_set);

    const policy = parse(
        \\[display]
        \\apply_on_reload = false
        \\fallback_profile = ""
        \\[[output]]
        \\name = "DP-1"
        \\primary = true
    );
    try std.testing.expect(policy.declarative);
    try std.testing.expect(policy.apply_on_reload_set);
    try std.testing.expect(policy.fallback_profile_set);
    try std.testing.expect(!policy.apply_on_reload);
}

test "outputs policy overlays wm while persisted profiles preserve legacy behavior" {
    const legacy = parse(
        \\[display]
        \\apply_on_start = false
        \\apply_on_reload = true
        \\fallback_profile = "legacy-safe"
        \\[[output]]
        \\name = "DP-1"
        \\mode = "2560x1440@144"
        \\scale = 1.0
        \\[[display.profile]]
        \\name = "dock"
        \\[[display.profile.output]]
        \\name = "DP-1"
        \\scale = 1.0
    );
    const persisted_only = parse(
        \\[[display.profile]]
        \\name = "dock"
        \\[[display.profile.output]]
        \\name = "DP-1"
        \\scale = 1.25
    );
    var specs: [max_outputs * 2]Spec = undefined;
    const unchanged = configuredSpecs(&legacy, &persisted_only, &specs);
    try std.testing.expectEqual(@as(usize, 1), unchanged.len);
    try std.testing.expectEqual(@as(f32, 1.0), unchanged[0].scale.?);
    try std.testing.expectEqual(@as(f32, 1.0), effectiveProfile(&legacy, &persisted_only, "dock").?.outputs[0].scale.?);

    const preferred = parse(
        \\[display]
        \\apply_on_reload = false
        \\fallback_profile = ""
        \\[[output]]
        \\name = "DP-1"
        \\scale = 1.5
        \\[[display.profile]]
        \\name = "dock"
        \\[[display.profile.output]]
        \\name = "DP-1"
        \\scale = 1.25
    );
    const overlaid = configuredSpecs(&legacy, &preferred, &specs);
    try std.testing.expectEqual(@as(usize, 2), overlaid.len);
    try std.testing.expect(overlaid[0].mode != null);
    try std.testing.expectEqual(@as(f32, 1.0), overlaid[0].scale.?);
    try std.testing.expectEqual(@as(f32, 1.5), overlaid[1].scale.?);
    try std.testing.expect(!effectiveApplyOnStart(&legacy, &preferred));
    try std.testing.expect(!effectiveApplyOnReload(&legacy, &preferred));
    try std.testing.expectEqualStrings("", effectiveFallbackProfile(&legacy, &preferred));
    try std.testing.expectEqual(@as(f32, 1.25), effectiveProfile(&legacy, &preferred, "dock").?.outputs[0].scale.?);
}

test "mirror declarations inherit and explicitly clear across config sources" {
    const legacy = parse("[[output]]\nname = \"HDMI-A-1\"\nmirror_of = \"DP-1\"\n");
    const preferred = parse("[[output]]\nname = \"HDMI-A-1\"\nmirror_of = \"\"\n");
    var specs: [max_outputs * 2]Spec = undefined;
    const merged = configuredSpecs(&legacy, &preferred, &specs);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("DP-1", merged[0].mirror_of.?.slice());
    try std.testing.expect(merged[1].mirror_of.?.empty());
    try std.testing.expect(merged[1].hasDisplayField());
    const profile_config = parse("[[display.profile]]\nname = \"present\"\n[[display.profile.output]]\nname = \"HDMI-A-1\"\nmirror_of = \"DP-1\"\n");
    try std.testing.expectEqualStrings("DP-1", profile_config.profiles[0].outputs[0].mirror_of.?.slice());
    const invalid = parse("[[output]]\nname = \"HDMI-A-1\"\nmirror_of = \"DP-*\"\n");
    try std.testing.expectEqual(@as(u8, 0), invalid.output_count);
}

pub fn knownSpecKey(key: []const u8) bool {
    inline for (.{ "name", "edid", "mirror_of", "enabled", "mode", "scale", "transform", "position", "adaptive_sync", "fullscreen_only_adaptive_sync", "tearing", "vrr_cursor_hz", "hdr", "hdr_level", "sdr_white_level", "auto_hdr", "auto_hdr_boost", "color_filter", "color_filter_strength", "primary" }) |known| if (std.mem.eql(u8, key, known)) return true;
    return false;
}
pub fn knownPolicyKey(key: []const u8) bool {
    inline for (.{ "apply_on_start", "apply_on_reload", "fallback_profile", "identify_by", "rollback_seconds" }) |known| if (std.mem.eql(u8, key, known)) return true;
    return false;
}

test "diagnostics retain unknown, rejected and overflowed display declarations" {
    const unknown = parse("[[output]]\nname = \"DP-1\"\nfuture = true\n");
    try std.testing.expectEqual(@as(usize, 1), unknown.unknown_fields);
    const invalid = parse("[[output]]\nname = \"DP-1\"\nscale = -1\n[display]\napply_on_reload = bogus\n");
    try std.testing.expectEqual(@as(usize, 2), invalid.rejected_declarations);
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    for (0..max_outputs + 1) |_| try writer.writer.writeAll("[[output]]\nname = \"DP-1\"\nenabled = true\n");
    const overflow = parse(writer.written());
    try std.testing.expectEqual(@as(usize, 1), overflow.rejected_declarations);
    try std.testing.expectEqual(@as(u8, max_outputs), overflow.output_count);
}

test "fullscreen adaptive sync modifier inherits, overrides and participates alone" {
    const legacy = parse("[[output]]\nname = \"*\"\nadaptive_sync = true\nfullscreen_only_adaptive_sync = true\n");
    const preferred = parse("[[output]]\nname = \"DP-1\"\nfullscreen_only_adaptive_sync = false\n");
    try std.testing.expectEqual(@as(usize, 0), preferred.unknown_fields);
    try std.testing.expect(preferred.declarative);
    try std.testing.expect(preferred.outputs[0].hasDisplayField());
    try std.testing.expect(preferred.outputs[0].adaptive_sync == null);
    var storage: [max_outputs * 2]Spec = undefined;
    const folded = configuredSpecs(&legacy, &preferred, &storage);
    try std.testing.expectEqual(@as(usize, 2), folded.len);
    try std.testing.expectEqual(true, folded[0].fullscreen_only_adaptive_sync.?);
    try std.testing.expectEqual(false, folded[1].fullscreen_only_adaptive_sync.?);
    const profile = parse("[[display.profile]]\nname = \"game\"\n[[display.profile.output]]\nedid = \"id\"\nfullscreen_only_adaptive_sync = true\n");
    try std.testing.expectEqual(true, profile.profiles[0].outputs[0].fullscreen_only_adaptive_sync.?);
    const omitted = parse("[[output]]\nname = \"DP-1\"\nadaptive_sync = true\n");
    try std.testing.expect(omitted.outputs[0].fullscreen_only_adaptive_sync == null);
    inline for (.{ "maybe", "1", "\"true\"", "'false'" }) |bad| {
        const invalid = parse("[[output]]\nname = \"DP-1\"\nfullscreen_only_adaptive_sync = " ++ bad ++ "\n");
        try std.testing.expectEqual(@as(u8, 0), invalid.output_count);
        try std.testing.expect(invalid.rejected_declarations > 0);
    }
}

test "tearing policy inherits, overrides, participates alone and rejects invalid modes" {
    const legacy = parse("[[output]]\nname = \"*\"\ntearing = \"always\"\n");
    const preferred = parse("[[output]]\nname = \"DP-1\"\ntearing = \"never\"\n");
    try std.testing.expectEqual(@as(usize, 0), preferred.unknown_fields);
    try std.testing.expect(preferred.declarative);
    try std.testing.expect(preferred.outputs[0].hasDisplayField());
    try std.testing.expect(preferred.outputs[0].adaptive_sync == null);
    var storage: [max_outputs * 2]Spec = undefined;
    const folded = configuredSpecs(&legacy, &preferred, &storage);
    try std.testing.expectEqual(@as(usize, 2), folded.len);
    try std.testing.expectEqual(tearing_policy.Mode.always, folded[0].tearing.?);
    try std.testing.expectEqual(tearing_policy.Mode.never, folded[1].tearing.?);
    const profile = parse("[[display.profile]]\nname = \"game\"\n[[display.profile.output]]\nedid = \"id\"\ntearing = \"requested\"\n");
    try std.testing.expectEqual(tearing_policy.Mode.requested, profile.profiles[0].outputs[0].tearing.?);
    const omitted = parse("[[output]]\nname = \"DP-1\"\nadaptive_sync = true\n");
    try std.testing.expect(omitted.outputs[0].tearing == null);
    inline for (.{ "variant3", "maybe", "1", "\"bogus\"" }) |bad| {
        const invalid = parse("[[output]]\nname = \"DP-1\"\ntearing = " ++ bad ++ "\n");
        try std.testing.expectEqual(@as(u8, 0), invalid.output_count);
        try std.testing.expect(invalid.rejected_declarations > 0);
    }
}

test "vrr cursor hz parses positive finite values, inherits and rejects invalid" {
    const spec = parse("[[output]]\nname = \"DP-1\"\nvrr_cursor_hz = 90\n");
    try std.testing.expectEqual(@as(usize, 0), spec.unknown_fields);
    try std.testing.expectEqual(@as(?f64, 90.0), spec.outputs[0].vrr_cursor_hz);
    try std.testing.expect(spec.outputs[0].hasDisplayField());
    const omitted = parse("[[output]]\nname = \"DP-1\"\nadaptive_sync = true\n");
    try std.testing.expect(omitted.outputs[0].vrr_cursor_hz == null);
    const legacy = parse("[[output]]\nname = \"*\"\nvrr_cursor_hz = 60\n");
    const preferred = parse("[[output]]\nname = \"DP-1\"\nvrr_cursor_hz = 120\n");
    var storage: [max_outputs * 2]Spec = undefined;
    const folded = configuredSpecs(&legacy, &preferred, &storage);
    try std.testing.expectEqual(@as(?f64, 60.0), folded[0].vrr_cursor_hz);
    try std.testing.expectEqual(@as(?f64, 120.0), folded[1].vrr_cursor_hz);
    inline for (.{ "0", "-5", "inf", "nan", "maybe" }) |bad| {
        const invalid = parse("[[output]]\nname = \"DP-1\"\nvrr_cursor_hz = " ++ bad ++ "\n");
        try std.testing.expectEqual(@as(u8, 0), invalid.output_count);
        try std.testing.expect(invalid.rejected_declarations > 0);
    }
}

test "changedSpec applies only fields whose declaration changed" {
    const before = parse("[[output]]\nname = \"DP-1\"\nenabled = true\nmode = \"1920x1080@60\"\nscale = 1.5\nposition = [0, 0]\n");
    const same = parse("[[output]]\nname = \"DP-1\"\nenabled = true\nmode = \"1920x1080@60\"\nscale = 1.5\nposition = [0, 0]\n");
    try std.testing.expect(changedSpec(before.outputs[0], same.outputs[0]) == null);

    const position_changed = parse("[[output]]\nname = \"DP-1\"\nenabled = true\nmode = \"1920x1080@60\"\nscale = 1.5\nposition = [10, 0]\n");
    const pos = changedSpec(before.outputs[0], position_changed.outputs[0]).?;
    try std.testing.expect(pos.enabled == null and pos.mode == null and pos.scale == null);
    try std.testing.expectEqual(@as(?i32, 10), pos.x);
    try std.testing.expectEqual(@as(?i32, 0), pos.y);

    const scale_changed = parse("[[output]]\nname = \"DP-1\"\nenabled = true\nmode = \"1920x1080@60\"\nscale = 1.25\nposition = [0, 0]\n");
    const scale = changedSpec(before.outputs[0], scale_changed.outputs[0]).?;
    try std.testing.expectEqual(@as(?f32, 1.25), scale.scale);
    try std.testing.expect(scale.enabled == null and scale.x == null);

    const disabled = parse("[[output]]\nname = \"DP-1\"\nenabled = false\nmode = \"1920x1080@60\"\nscale = 1.5\nposition = [0, 0]\n");
    const enabled = changedSpec(before.outputs[0], disabled.outputs[0]).?;
    try std.testing.expectEqual(@as(?bool, false), enabled.enabled);
    try std.testing.expect(enabled.mode == null and enabled.scale == null);

    // Removing a declaration retains runtime state instead of synthesizing a reset.
    const removed = parse("[[output]]\nname = \"DP-1\"\n");
    try std.testing.expect(changedSpec(before.outputs[0], removed.outputs[0]) == null);
    try std.testing.expect(changedSpec(null, removed.outputs[0]) == null);
}

test "changedSpec folds matching declarations and ignores primary-only edits" {
    const legacy = parse("[[output]]\nname = \"*\"\nscale = 1.0\nenabled = true\n");
    const preferred = parse("[[output]]\nname = \"DP-*\"\nscale = 1.25\n[[output]]\nname = \"DP-1\"\nadaptive_sync = true\n");
    var storage: [max_outputs * 2]Spec = undefined;
    const before = configuredSpecs(&legacy, &preferred, &storage);
    var folded: Spec = .{};
    for (before) |*spec| mergeResolved(&folded, spec);
    try std.testing.expectEqual(@as(?f32, 1.25), folded.scale);
    try std.testing.expectEqual(@as(?bool, true), folded.enabled);
    try std.testing.expectEqual(@as(?bool, true), folded.adaptive_sync);

    const only_primary = parse("[[output]]\nname = \"DP-1\"\nprimary = true\n");
    try std.testing.expect(!hasStateField(&only_primary.outputs[0]));
    try std.testing.expect(changedSpec(null, only_primary.outputs[0]) == null);
}
