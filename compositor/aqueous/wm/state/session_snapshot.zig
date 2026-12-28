// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Serializable placement snapshots for lock/sleep/hibernate recovery.
//!
//! The snapshot records the placement-relevant policy state, output geometry
//! and the layout engine state needed to reproduce window rectangles. It is
//! owned by an arena and can be persisted as a small JSON document for
//! hibernation (session-inactive) recovery.

const std = @import("std");
const PolicyState = @import("PolicyState.zig");
const layout_config = @import("../config/layout.zig");
const layout_snapshot = @import("../layout/snapshot.zig");
const types = @import("../layout/types.zig");

pub const Rect = layout_snapshot.Rect;

/// Why the snapshot was captured. `.sleep` covers both suspend and hibernate:
/// Aqueous receives only the wlr session-active transition, and hibernation is
/// persisted to disk on that inactive transition.
pub const Reason = enum { lock, sleep };

pub const max_file_bytes = 16 * 1024 * 1024;
/// Release the in-memory snapshot and fall back to the persisted file above
/// this budget per window.
pub const max_bytes_per_window = 64 * 1024;

pub const PolicySnapshot = struct {
    presentation: PolicyState.Presentation = .tiled,
    visibility: PolicyState.Visibility = .visible,
    geometry_state: PolicyState.GeometryState = .normal,
    stack_layer: types.StackLayer = .normal,
    snap_state: PolicyState.SnapState = .none,
    snap_restore_geometry: Rect = .{},
    custom_snap_zone: u8 = std.math.maxInt(u8),
    snap_layout_id: []const u8 = "",
    snap_zone_id: []const u8 = "",
    client_maximize_origin: PolicyState.ClientMaximizeOrigin = .none,
    floating_geometry: Rect = .{},
    scrolling_full_width: bool = false,
    scrolling_width: ?f64 = null,
    pip: bool = false,
    rule_initialized: bool = false,
    rule_match: u64 = 0,
    rule_workspace_owned: bool = false,
    rule_fullscreen_owned: bool = false,
    rule_floating_owned: bool = false,
    rule_workspace_overridden: bool = false,
    rule_fullscreen_overridden: bool = false,
    rule_floating_overridden: bool = false,
    rule_stack_layer_owned: bool = false,
    rule_stack_layer_overridden: bool = false,
    rule_workspace_requested: u64 = 0,
    rule_fullscreen_requested: bool = false,
    rule_floating_requested: bool = false,
    rule_floating_signature: u64 = 0,
    rule_fullscreen_previous: bool = false,
    rule_floating_previous: PolicyState.Presentation = .tiled,
    rule_stack_layer_previous: types.StackLayer = .normal,
    rule_stack_layer_requested: ?types.StackLayer = null,
    rule_pip_owned: bool = false,
    rule_pip_overridden: bool = false,
    rule_pip_previous: bool = false,
    rule_pip_requested: ?bool = null,
    client_stack_layer_owned: bool = false,
    rule_scrolling_full_width_owned: bool = false,
    rule_scrolling_full_width_overridden: bool = false,
    rule_scrolling_full_width_requested: ?bool = null,
    rule_scrolling_full_width_previous: bool = false,
    rule_scrolling_width_owned: bool = false,
    rule_scrolling_width_overridden: bool = false,
    rule_scrolling_width_requested: ?f64 = null,
    rule_scrolling_width_previous: ?f64 = null,
    focus_allowed: bool = true,
    fixed_position: bool = false,
    skip_switcher: bool = false,
    skip_taskbar: bool = false,
};

pub const OutputSnapshot = struct {
    name: []const u8 = "",
    box: Rect = .{},
    usable: Rect = .{},
    active_workspace: u32 = 0,
};

pub const WindowSnapshot = struct {
    handle: u64 = 0,
    output: []const u8 = "",
    workspace: u32 = 0,
    content_rect: Rect = .{},
    fullscreen_output: ?[]const u8 = null,
    policy: PolicySnapshot = .{},
};

pub const WorkspaceSnapshot = struct {
    output: []const u8 = "",
    workspace: u32 = 0,
    layout_override: ?layout_config.LayoutId = null,
    layout: layout_snapshot.Snapshot = .{},
};

pub const StackSnapshot = struct {
    output: []const u8 = "",
    workspace: u32 = 0,
    handles: []const u64 = &.{},
};

pub const SnapLayoutOverride = struct {
    output: []const u8 = "",
    layout: []const u8 = "",
};

pub const Snapshot = struct {
    version: u32 = 1,
    session: []const u8 = "",
    reason: Reason = .lock,
    captured_at_ms: i64 = 0,
    outputs: []const OutputSnapshot = &.{},
    windows: []const WindowSnapshot = &.{},
    workspaces: []const WorkspaceSnapshot = &.{},
    stacks: []const StackSnapshot = &.{},
    snap_layout_overrides: []const SnapLayoutOverride = &.{},
};

/// Copy placement-relevant policy state. Transient handshake, input and
/// map-state fields stay current instead of being restored from the snapshot.
pub fn capturePolicy(allocator: std.mem.Allocator, state: *const PolicyState) !PolicySnapshot {
    return .{
        .presentation = state.presentation,
        .visibility = state.visibility,
        .geometry_state = state.geometry_state,
        .stack_layer = state.stack_layer,
        .snap_state = state.snap_state,
        .snap_restore_geometry = Rect.fromLayout(state.snap_restore_geometry),
        .custom_snap_zone = state.custom_snap_zone,
        .snap_layout_id = try allocator.dupe(u8, state.snap_layout_id.slice()),
        .snap_zone_id = try allocator.dupe(u8, state.snap_zone_id.slice()),
        .client_maximize_origin = state.client_maximize_origin,
        .floating_geometry = Rect.fromLayout(state.floating_geometry),
        .scrolling_full_width = state.scrolling_full_width,
        .scrolling_width = state.scrolling_width,
        .pip = state.pip,
        .rule_initialized = state.rule_initialized,
        .rule_match = state.rule_match,
        .rule_workspace_owned = state.rule_workspace_owned,
        .rule_fullscreen_owned = state.rule_fullscreen_owned,
        .rule_floating_owned = state.rule_floating_owned,
        .rule_workspace_overridden = state.rule_workspace_overridden,
        .rule_fullscreen_overridden = state.rule_fullscreen_overridden,
        .rule_floating_overridden = state.rule_floating_overridden,
        .rule_stack_layer_owned = state.rule_stack_layer_owned,
        .rule_stack_layer_overridden = state.rule_stack_layer_overridden,
        .rule_workspace_requested = state.rule_workspace_requested,
        .rule_fullscreen_requested = state.rule_fullscreen_requested,
        .rule_floating_requested = state.rule_floating_requested,
        .rule_floating_signature = state.rule_floating_signature,
        .rule_fullscreen_previous = state.rule_fullscreen_previous,
        .rule_floating_previous = state.rule_floating_previous,
        .rule_stack_layer_previous = state.rule_stack_layer_previous,
        .rule_stack_layer_requested = state.rule_stack_layer_requested,
        .rule_pip_owned = state.rule_pip_owned,
        .rule_pip_overridden = state.rule_pip_overridden,
        .rule_pip_previous = state.rule_pip_previous,
        .rule_pip_requested = state.rule_pip_requested,
        .client_stack_layer_owned = state.client_stack_layer_owned,
        .rule_scrolling_full_width_owned = state.rule_scrolling_full_width_owned,
        .rule_scrolling_full_width_overridden = state.rule_scrolling_full_width_overridden,
        .rule_scrolling_full_width_requested = state.rule_scrolling_full_width_requested,
        .rule_scrolling_full_width_previous = state.rule_scrolling_full_width_previous,
        .rule_scrolling_width_owned = state.rule_scrolling_width_owned,
        .rule_scrolling_width_overridden = state.rule_scrolling_width_overridden,
        .rule_scrolling_width_requested = state.rule_scrolling_width_requested,
        .rule_scrolling_width_previous = state.rule_scrolling_width_previous,
        .focus_allowed = state.focus_allowed,
        .fixed_position = state.fixed_position,
        .skip_switcher = state.skip_switcher,
        .skip_taskbar = state.skip_taskbar,
    };
}

pub fn applyPolicy(state: *PolicyState, snapshot: *const PolicySnapshot) void {
    state.presentation = snapshot.presentation;
    state.visibility = snapshot.visibility;
    state.geometry_state = snapshot.geometry_state;
    state.stack_layer = snapshot.stack_layer;
    state.snap_state = snapshot.snap_state;
    state.snap_restore_geometry = snapshot.snap_restore_geometry.toLayout();
    state.custom_snap_zone = snapshot.custom_snap_zone;
    state.snap_layout_id = .{};
    if (snapshot.snap_layout_id.len != 0) _ = state.snap_layout_id.set(snapshot.snap_layout_id);
    state.snap_zone_id = .{};
    if (snapshot.snap_zone_id.len != 0) _ = state.snap_zone_id.set(snapshot.snap_zone_id);
    state.client_maximize_origin = snapshot.client_maximize_origin;
    state.floating_geometry = snapshot.floating_geometry.toLayout();
    state.scrolling_full_width = snapshot.scrolling_full_width;
    state.scrolling_width = snapshot.scrolling_width;
    state.pip = snapshot.pip;
    state.rule_initialized = snapshot.rule_initialized;
    state.rule_match = snapshot.rule_match;
    state.rule_workspace_owned = snapshot.rule_workspace_owned;
    state.rule_fullscreen_owned = snapshot.rule_fullscreen_owned;
    state.rule_floating_owned = snapshot.rule_floating_owned;
    state.rule_workspace_overridden = snapshot.rule_workspace_overridden;
    state.rule_fullscreen_overridden = snapshot.rule_fullscreen_overridden;
    state.rule_floating_overridden = snapshot.rule_floating_overridden;
    state.rule_stack_layer_owned = snapshot.rule_stack_layer_owned;
    state.rule_stack_layer_overridden = snapshot.rule_stack_layer_overridden;
    state.rule_workspace_requested = snapshot.rule_workspace_requested;
    state.rule_fullscreen_requested = snapshot.rule_fullscreen_requested;
    state.rule_floating_requested = snapshot.rule_floating_requested;
    state.rule_floating_signature = snapshot.rule_floating_signature;
    state.rule_fullscreen_previous = snapshot.rule_fullscreen_previous;
    state.rule_floating_previous = snapshot.rule_floating_previous;
    state.rule_stack_layer_previous = snapshot.rule_stack_layer_previous;
    state.rule_stack_layer_requested = snapshot.rule_stack_layer_requested;
    state.rule_pip_owned = snapshot.rule_pip_owned;
    state.rule_pip_overridden = snapshot.rule_pip_overridden;
    state.rule_pip_previous = snapshot.rule_pip_previous;
    state.rule_pip_requested = snapshot.rule_pip_requested;
    state.client_stack_layer_owned = snapshot.client_stack_layer_owned;
    state.rule_scrolling_full_width_owned = snapshot.rule_scrolling_full_width_owned;
    state.rule_scrolling_full_width_overridden = snapshot.rule_scrolling_full_width_overridden;
    state.rule_scrolling_full_width_requested = snapshot.rule_scrolling_full_width_requested;
    state.rule_scrolling_full_width_previous = snapshot.rule_scrolling_full_width_previous;
    state.rule_scrolling_width_owned = snapshot.rule_scrolling_width_owned;
    state.rule_scrolling_width_overridden = snapshot.rule_scrolling_width_overridden;
    state.rule_scrolling_width_requested = snapshot.rule_scrolling_width_requested;
    state.rule_scrolling_width_previous = snapshot.rule_scrolling_width_previous;
    state.focus_allowed = snapshot.focus_allowed;
    state.fixed_position = snapshot.fixed_position;
    state.skip_switcher = snapshot.skip_switcher;
    state.skip_taskbar = snapshot.skip_taskbar;
    state.needs_output_recovery = false;
}

pub fn encode(allocator: std.mem.Allocator, snapshot: *const Snapshot) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, snapshot, .{});
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Snapshot {
    if (bytes.len > max_file_bytes) return error.SnapshotTooLarge;
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, allocator, bytes, .{ .allocate = .alloc_always });
    if (snapshot.version != 1) return error.UnsupportedSnapshotVersion;
    return snapshot;
}

pub fn sessionToken(allocator: std.mem.Allocator, session: []const u8) ![]u8 {
    if (session.len < 32) return error.InvalidSession;
    return try allocator.dupe(u8, session[0..32]);
}

pub fn defaultFilePath(allocator: std.mem.Allocator, instance_name: []const u8) ![]u8 {
    const base = if (std.c.getenv("XDG_STATE_HOME")) |value|
        try allocator.dupe(u8, std.mem.span(value))
    else if (std.c.getenv("HOME")) |value|
        try std.fmt.allocPrint(allocator, "{s}/.local/state", .{std.mem.span(value)})
    else
        return error.StatePathUnavailable;
    defer allocator.free(base);
    if (!std.fs.path.isAbsolute(base)) return error.StatePathUnavailable;
    return std.fmt.allocPrint(allocator, "{s}/{s}/session-layout-v1.json", .{ base, instance_name });
}

pub fn writePersisted(allocator: std.mem.Allocator, path: []const u8, snapshot: *const Snapshot) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const bytes = try encode(arena.allocator(), snapshot);
    if (bytes.len > max_file_bytes) return error.SnapshotTooLarge;
    const io = std.Io.Threaded.global_single_threaded.io();
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .make_path = true,
        .replace = true,
        .permissions = .fromMode(0o600),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn readPersisted(allocator: std.mem.Allocator, path: []const u8) !?Snapshot {
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return try decode(allocator, bytes);
}

pub fn removePersisted(path: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "policy snapshot restores placement state without transient fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var state: PolicyState = .{
        .presentation = .floating,
        .visibility = .minimized,
        .geometry_state = .maximized,
        .stack_layer = .above,
        .snap_state = .right,
        .snap_restore_geometry = .{ .x = 5, .y = 6, .width = 400, .height = 300 },
        .custom_snap_zone = 3,
        .floating_geometry = .{ .x = 10, .y = 20, .width = 500, .height = 350 },
        .scrolling_width = 0.625,
        .pip = true,
        .rule_match = 99,
        .rule_floating_overridden = true,
        .pending_natural_parent = 77,
        .iconic_unmapped = true,
        .escape_fullscreen_restore = true,
    };
    _ = state.snap_layout_id.set("layout-a");
    _ = state.snap_zone_id.set("zone-b");
    const snapshot = try capturePolicy(a, &state);

    var target: PolicyState = .{
        .pending_natural_parent = 12,
        .iconic_unmapped = false,
        .escape_fullscreen_restore = false,
        .needs_output_recovery = true,
    };
    applyPolicy(&target, &snapshot);
    try std.testing.expectEqual(PolicyState.Presentation.floating, target.presentation);
    try std.testing.expectEqual(PolicyState.Visibility.minimized, target.visibility);
    try std.testing.expectEqual(PolicyState.GeometryState.maximized, target.geometry_state);
    try std.testing.expectEqual(types.StackLayer.above, target.stack_layer);
    try std.testing.expectEqual(PolicyState.SnapState.right, target.snap_state);
    try std.testing.expectEqual(@as(i32, 3), target.custom_snap_zone);
    try std.testing.expectEqualStrings("layout-a", target.snap_layout_id.slice());
    try std.testing.expectEqualStrings("zone-b", target.snap_zone_id.slice());
    try std.testing.expectEqual(types.Rect{ .x = 10, .y = 20, .width = 500, .height = 350 }, target.floating_geometry);
    try std.testing.expectEqual(@as(?f64, 0.625), target.scrolling_width);
    try std.testing.expect(target.pip);
    try std.testing.expectEqual(@as(u64, 99), target.rule_match);
    try std.testing.expect(target.rule_floating_overridden);
    // Transient fields remain owned by the live window.
    try std.testing.expectEqual(@as(types.Handle, 12), target.pending_natural_parent);
    try std.testing.expect(!target.iconic_unmapped);
    try std.testing.expect(!target.escape_fullscreen_restore);
    try std.testing.expect(!target.needs_output_recovery);
}

test "snapshot file round trips for hibernation recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(a, "{s}/session-layout-v1.json", .{path_buffer[0..path_len]});
    defer removePersisted(path);

    const snapshot: Snapshot = .{
        .session = "0123456789abcdef0123456789abcdef",
        .reason = .sleep,
        .outputs = &.{.{ .name = "DP-1", .box = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, .usable = .{ .x = 0, .y = 30, .width = 1920, .height = 1050 }, .active_workspace = 2 }},
        .windows = &.{.{ .handle = 42, .output = "DP-1", .workspace = 2, .content_rect = .{ .x = 100, .y = 100, .width = 800, .height = 600 }, .policy = .{ .presentation = .floating, .floating_geometry = .{ .x = 100, .y = 100, .width = 800, .height = 600 } } }},
        .workspaces = &.{.{ .output = "DP-1", .workspace = 2, .layout = .{ .active_layout = .floating } }},
    };
    try writePersisted(a, path, &snapshot);
    const decoded = (try readPersisted(a, path)).?;
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", decoded.session);
    try std.testing.expectEqual(Reason.sleep, decoded.reason);
    try std.testing.expectEqual(@as(usize, 1), decoded.windows.len);
    try std.testing.expectEqual(@as(u64, 42), decoded.windows[0].handle);
    try std.testing.expectEqual(@as(u32, 2), decoded.outputs[0].active_workspace);
}

test "snapshot encodes and decodes through json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const snapshot: Snapshot = .{
        .session = "0123456789abcdef0123456789abcdef",
        .reason = .sleep,
        .outputs = &.{.{ .name = "DP-1", .box = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, .usable = .{ .x = 0, .y = 30, .width = 1920, .height = 1050 }, .active_workspace = 2 }},
        .windows = &.{.{ .handle = 42, .output = "DP-1", .workspace = 2, .content_rect = .{ .x = 100, .y = 100, .width = 800, .height = 600 }, .policy = .{ .presentation = .floating, .floating_geometry = .{ .x = 100, .y = 100, .width = 800, .height = 600 } } }},
        .workspaces = &.{.{ .output = "DP-1", .workspace = 2, .layout_override = .floating, .layout = .{ .active_layout = .floating } }},
        .stacks = &.{.{ .output = "DP-1", .workspace = 2, .handles = &.{42} }},
    };
    const bytes = try encode(a, &snapshot);
    const decoded = try decode(a, bytes);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", decoded.session);
    try std.testing.expectEqual(Reason.sleep, decoded.reason);
    try std.testing.expectEqual(@as(usize, 1), decoded.outputs.len);
    try std.testing.expectEqualStrings("DP-1", decoded.outputs[0].name);
    try std.testing.expectEqual(@as(usize, 1), decoded.windows.len);
    try std.testing.expectEqual(@as(u64, 42), decoded.windows[0].handle);
    try std.testing.expectEqual(PolicyState.Presentation.floating, decoded.windows[0].policy.presentation);
    try std.testing.expectEqual(@as(usize, 1), decoded.workspaces.len);
    try std.testing.expectEqual(layout_config.LayoutId.floating, decoded.workspaces[0].layout.active_layout);
    try std.testing.expectEqualSlices(u64, &.{42}, decoded.stacks[0].handles);
}
