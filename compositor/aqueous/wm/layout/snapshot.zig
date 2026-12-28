// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Serializable snapshots of the layout engine state.
//!
//! Layout placement is derived from persistent ordering, split trees, scrolling
//! columns and per-layout geometry overrides. Capturing that state (rather than
//! only the final rectangles) lets a restored workspace arrange identically
//! after lock/sleep output recovery. The snapshot types are plain owned data so
//! they can also be written to disk for hibernation.

const std = @import("std");
const config = @import("../config/layout.zig");
const engine = @import("engine.zig");
const game_geometry = @import("game_geometry.zig");
const game_mode = @import("game_mode.zig");
const dwindle = @import("dwindle.zig");
const leaf = @import("leaf.zig");
const types = @import("types.zig");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    pub fn fromLayout(rect: types.Rect) Rect {
        return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    }

    pub fn toLayout(rect: Rect) types.Rect {
        return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    }
};

const HandleInt = struct { handle: types.Handle, value: i32 };
const HandleRect = struct { handle: types.Handle, rect: Rect };
const HandleByte = struct { handle: types.Handle, value: u8 };

const TileSnapshot = struct {
    order: []const types.Handle = &.{},
    master_count: u32 = 1,
    master_ratio_override: ?f64 = null,
    height_overrides: []const HandleInt = &.{},
    last_area_width: i32 = 0,
    last_gaps_inner: i32 = 0,
};

const GridSnapshot = struct { order: []const types.Handle = &.{} };
const RowsSnapshot = struct { order: []const types.Handle = &.{} };
const MonocleSnapshot = struct {
    order: []const types.Handle = &.{},
    current: ?types.Handle = null,
};
const DwindleSnapshot = struct {
    order: []const types.Handle = &.{},
    tree: dwindle.TreeSnapshot = .{},
    last_focused: ?types.Handle = null,
};
const FloatingSnapshot = struct {
    rects: []const HandleRect = &.{},
    next_cascade: u32 = 0,
};
const ScrollingColumnSnapshot = struct {
    windows: []const types.Handle = &.{},
    width_override: ?i32 = null,
    expanded_owner: ?types.Handle = null,
    width_owner: ?types.Handle = null,
    viewport_y: i32 = 0,
    viewport_max_y: i32 = 0,
    viewport_anchor: ?types.Handle = null,
    viewport_dirty: bool = false,
    reveal_focused: bool = false,
};
const ScrollingSnapshot = struct {
    columns: []const ScrollingColumnSnapshot = &.{},
    height_overrides: []const HandleInt = &.{},
    viewport_x: i32 = 0,
    focused_column: u32 = 0,
    viewport_column: u32 = 0,
    last_focused: ?types.Handle = null,
    last_local_focus: ?types.Handle = null,
    viewport_dirty: bool = false,
    peek_offset: i32 = 0,
    prefer_vertical: bool = false,
};

const GameSizeKind = enum { native, pixels, fraction };
const GameSizeSnapshot = struct {
    kind: GameSizeKind = .native,
    pixel_width: i32 = 0,
    pixel_height: i32 = 0,
    fraction_width: f64 = 0,
    fraction_height: f64 = 0,
};

const GameOptionsSnapshot = struct {
    size: GameSizeSnapshot = .{},
    anchor: game_geometry.Anchor = .center,
    scale: f64 = 1,
    remainder: game_mode.Remainder = .grid,
    fallback: game_mode.Remainder = .grid,
    gaps_inner: ?i32 = null,
    anchor_area: ?Rect = null,
    scrolling_options: game_mode.ScrollingOptions = .{},
};

const RemainderSnapshot = struct {
    grid: GridSnapshot = .{},
    rows: RowsSnapshot = .{},
    tile: TileSnapshot = .{},
    monocle: MonocleSnapshot = .{},
    dwindle: DwindleSnapshot = .{},
    reverse_dwindle: DwindleSnapshot = .{},
    scrolling: ScrollingSnapshot = .{},
    floating: FloatingSnapshot = .{},
};

const GameSnapshot = struct {
    fallback: RemainderSnapshot = .{},
    left: RemainderSnapshot = .{},
    right: RemainderSnapshot = .{},
    rule_layout_owned: bool = false,
    anchor: ?types.Handle = null,
    rule_anchor: ?types.Handle = null,
    rule_options: GameOptionsSnapshot = .{},
    active_remainder: game_mode.Remainder = .grid,
};

const LeafSnapshot = struct {
    active_layout: config.LayoutId = .tile,
    tile: TileSnapshot = .{},
    monocle: MonocleSnapshot = .{},
    grid: GridSnapshot = .{},
    rows: RowsSnapshot = .{},
    dwindle: DwindleSnapshot = .{},
    reverse_dwindle: DwindleSnapshot = .{},
    scrolling: ScrollingSnapshot = .{},
    floating: FloatingSnapshot = .{},
    game_mode: GameSnapshot = .{},
};

const ComposableSnapshot = struct {
    children: [config.max_composable_regions]LeafSnapshot = .{ .{}, .{}, .{}, .{} },
    membership: []const HandleByte = &.{},
    enabled: [config.max_composable_regions]bool = .{ false, false, false, false },
    layouts: [config.max_composable_regions]config.LayoutId = .{ .tile, .tile, .tile, .tile },
    active: u8 = 0,
    last_focused: [config.max_composable_regions]?types.Handle = .{ null, null, null, null },
    first_member: [config.max_composable_regions]?types.Handle = .{ null, null, null, null },
};

pub const Snapshot = struct {
    active_layout: config.LayoutId = .tile,
    standalone: LeafSnapshot = .{},
    composite: ComposableSnapshot = .{},
};

pub fn capture(allocator: std.mem.Allocator, source: *const engine.State) !Snapshot {
    return .{
        .active_layout = source.active_layout,
        .standalone = try captureLeaf(allocator, &source.standalone),
        .composite = try captureComposable(allocator, &source.composite),
    };
}

pub fn restore(allocator: std.mem.Allocator, snapshot: *const Snapshot) !engine.State {
    var result: engine.State = .{ .active_layout = snapshot.active_layout };
    errdefer result.deinit(allocator);
    result.standalone = try restoreLeaf(allocator, &snapshot.standalone);
    result.composite = try restoreComposable(allocator, &snapshot.composite);
    return result;
}

fn captureLeaf(allocator: std.mem.Allocator, source: *const leaf.State) !LeafSnapshot {
    return .{
        .active_layout = source.active_layout,
        .tile = try captureTile(allocator, &source.tile),
        .monocle = try captureMonocle(allocator, &source.monocle),
        .grid = try captureGrid(allocator, &source.grid),
        .rows = try captureRows(allocator, &source.rows),
        .dwindle = try captureDwindle(allocator, &source.dwindle),
        .reverse_dwindle = try captureDwindle(allocator, &source.reverse_dwindle),
        .scrolling = try captureScrolling(allocator, &source.scrolling),
        .floating = try captureFloating(allocator, &source.floating),
        .game_mode = try captureGame(allocator, &source.game_mode),
    };
}

fn captureComposable(allocator: std.mem.Allocator, source: *const @import("composable.zig").State) !ComposableSnapshot {
    var result: ComposableSnapshot = .{
        .enabled = source.enabled,
        .layouts = source.layouts,
        .active = source.active,
        .last_focused = source.last_focused,
        .first_member = source.first_member,
    };
    for (&result.children, &source.children) |*child, *original| {
        child.* = try captureLeaf(allocator, original);
    }
    var membership: std.ArrayListUnmanaged(HandleByte) = .empty;
    var it = source.membership.iterator();
    while (it.next()) |entry| try membership.append(allocator, .{ .handle = entry.key_ptr.*, .value = entry.value_ptr.* });
    result.membership = try membership.toOwnedSlice(allocator);
    return result;
}

fn captureOrder(allocator: std.mem.Allocator, order: *const @import("order.zig").State) ![]const types.Handle {
    return try allocator.dupe(types.Handle, order.items.items);
}

fn captureTile(allocator: std.mem.Allocator, source: *const @import("tile.zig").State) !TileSnapshot {
    var overrides: std.ArrayListUnmanaged(HandleInt) = .empty;
    var it = source.height_overrides.iterator();
    while (it.next()) |entry| try overrides.append(allocator, .{ .handle = entry.key_ptr.*, .value = entry.value_ptr.* });
    return .{
        .order = try captureOrder(allocator, &source.order),
        .master_count = source.master_count,
        .master_ratio_override = source.master_ratio_override,
        .height_overrides = try overrides.toOwnedSlice(allocator),
        .last_area_width = source.last_area_width,
        .last_gaps_inner = source.last_gaps_inner,
    };
}

fn captureGrid(allocator: std.mem.Allocator, source: *const @import("grid.zig").State) !GridSnapshot {
    return .{ .order = try captureOrder(allocator, &source.order) };
}

fn captureRows(allocator: std.mem.Allocator, source: *const @import("rows.zig").State) !RowsSnapshot {
    return .{ .order = try captureOrder(allocator, &source.order) };
}

fn captureMonocle(allocator: std.mem.Allocator, source: *const @import("monocle.zig").State) !MonocleSnapshot {
    return .{
        .order = try captureOrder(allocator, &source.order),
        .current = source.current,
    };
}

fn captureDwindle(allocator: std.mem.Allocator, source: *const dwindle.State) !DwindleSnapshot {
    return .{
        .order = try captureOrder(allocator, &source.order),
        .tree = try dwindle.captureTree(allocator, source.root),
        .last_focused = source.last_focused,
    };
}

fn captureFloating(allocator: std.mem.Allocator, source: *const @import("floating.zig").State) !FloatingSnapshot {
    var rects: std.ArrayListUnmanaged(HandleRect) = .empty;
    var it = source.rects.iterator();
    while (it.next()) |entry| try rects.append(allocator, .{
        .handle = entry.key_ptr.*,
        .rect = Rect.fromLayout(entry.value_ptr.*),
    });
    return .{
        .rects = try rects.toOwnedSlice(allocator),
        .next_cascade = source.next_cascade,
    };
}

fn captureScrolling(allocator: std.mem.Allocator, source: *const @import("scrolling.zig").State) !ScrollingSnapshot {
    var columns: std.ArrayListUnmanaged(ScrollingColumnSnapshot) = .empty;
    for (source.columns.items) |column| try columns.append(allocator, .{
        .windows = try allocator.dupe(types.Handle, column.windows.items),
        .width_override = column.width_override,
        .expanded_owner = column.expanded_owner,
        .width_owner = column.width_owner,
        .viewport_y = column.viewport_y,
        .viewport_max_y = column.viewport_max_y,
        .viewport_anchor = column.viewport_anchor,
        .viewport_dirty = column.viewport_dirty,
        .reveal_focused = column.reveal_focused,
    });
    var overrides: std.ArrayListUnmanaged(HandleInt) = .empty;
    var it = source.height_overrides.iterator();
    while (it.next()) |entry| try overrides.append(allocator, .{ .handle = entry.key_ptr.*, .value = entry.value_ptr.* });
    return .{
        .columns = try columns.toOwnedSlice(allocator),
        .height_overrides = try overrides.toOwnedSlice(allocator),
        .viewport_x = source.viewport_x,
        .focused_column = @intCast(@min(source.focused_column, std.math.maxInt(u32))),
        .viewport_column = @intCast(@min(source.viewport_column, std.math.maxInt(u32))),
        .last_focused = source.last_focused,
        .last_local_focus = source.last_local_focus,
        .viewport_dirty = source.viewport_dirty,
        .peek_offset = source.peek_offset,
        .prefer_vertical = source.prefer_vertical,
    };
}

fn captureGameOptions(options: game_mode.Options) GameOptionsSnapshot {
    const size: GameSizeSnapshot = switch (options.size) {
        .native => .{ .kind = .native },
        .pixels => |pixels| .{ .kind = .pixels, .pixel_width = pixels.width, .pixel_height = pixels.height },
        .fraction => |fraction| .{ .kind = .fraction, .fraction_width = fraction.width, .fraction_height = fraction.height },
    };
    return .{
        .size = size,
        .anchor = options.anchor,
        .scale = options.scale,
        .remainder = options.remainder,
        .fallback = options.fallback,
        .gaps_inner = options.gaps_inner,
        .anchor_area = if (options.anchor_area) |area| Rect.fromLayout(area) else null,
        .scrolling_options = options.scrolling_options,
    };
}

fn captureRemainder(allocator: std.mem.Allocator, source: *const game_mode.RemainderState) !RemainderSnapshot {
    return .{
        .grid = try captureGrid(allocator, &source.grid),
        .rows = try captureRows(allocator, &source.rows),
        .tile = try captureTile(allocator, &source.tile),
        .monocle = try captureMonocle(allocator, &source.monocle),
        .dwindle = try captureDwindle(allocator, &source.dwindle),
        .reverse_dwindle = try captureDwindle(allocator, &source.reverse_dwindle),
        .scrolling = try captureScrolling(allocator, &source.scrolling),
        .floating = try captureFloating(allocator, &source.floating),
    };
}

fn captureGame(allocator: std.mem.Allocator, source: *const game_mode.State) !GameSnapshot {
    return .{
        .fallback = try captureRemainder(allocator, &source.fallback),
        .left = try captureRemainder(allocator, &source.left),
        .right = try captureRemainder(allocator, &source.right),
        .rule_layout_owned = source.rule_layout_owned,
        .anchor = source.anchor,
        .rule_anchor = source.rule_anchor,
        .rule_options = captureGameOptions(source.rule_options),
        .active_remainder = source.active_remainder,
    };
}

fn restoreOrder(allocator: std.mem.Allocator, snapshot: []const types.Handle, order: *@import("order.zig").State) !void {
    try order.items.appendSlice(allocator, snapshot);
}

fn restoreTile(allocator: std.mem.Allocator, snapshot: *const TileSnapshot) !@import("tile.zig").State {
    var state: @import("tile.zig").State = .{};
    errdefer state.deinit(allocator);
    try restoreOrder(allocator, snapshot.order, &state.order);
    state.master_count = snapshot.master_count;
    state.master_ratio_override = snapshot.master_ratio_override;
    state.last_area_width = snapshot.last_area_width;
    state.last_gaps_inner = snapshot.last_gaps_inner;
    for (snapshot.height_overrides) |entry| try state.height_overrides.put(allocator, entry.handle, entry.value);
    return state;
}

fn restoreGrid(allocator: std.mem.Allocator, snapshot: *const GridSnapshot) !@import("grid.zig").State {
    var state: @import("grid.zig").State = .{};
    errdefer state.deinit(allocator);
    try restoreOrder(allocator, snapshot.order, &state.order);
    return state;
}

fn restoreRows(allocator: std.mem.Allocator, snapshot: *const RowsSnapshot) !@import("rows.zig").State {
    var state: @import("rows.zig").State = .{};
    errdefer state.deinit(allocator);
    try restoreOrder(allocator, snapshot.order, &state.order);
    return state;
}

fn restoreMonocle(allocator: std.mem.Allocator, snapshot: *const MonocleSnapshot) !@import("monocle.zig").State {
    var state: @import("monocle.zig").State = .{};
    errdefer state.deinit(allocator);
    try restoreOrder(allocator, snapshot.order, &state.order);
    state.current = snapshot.current;
    return state;
}

fn restoreDwindle(allocator: std.mem.Allocator, snapshot: *const DwindleSnapshot) !dwindle.State {
    var state: dwindle.State = .{};
    errdefer state.deinit(allocator);
    try restoreOrder(allocator, snapshot.order, &state.order);
    state.last_focused = snapshot.last_focused;
    state.root = try dwindle.restoreTree(allocator, snapshot.tree);
    return state;
}

fn restoreFloating(allocator: std.mem.Allocator, snapshot: *const FloatingSnapshot) !@import("floating.zig").State {
    var state: @import("floating.zig").State = .{ .next_cascade = snapshot.next_cascade };
    errdefer state.deinit(allocator);
    for (snapshot.rects) |entry| try state.rects.put(allocator, entry.handle, entry.rect.toLayout());
    return state;
}

fn restoreScrollingColumn(allocator: std.mem.Allocator, snapshot: *const ScrollingColumnSnapshot) !@import("scrolling.zig").Column {
    var copy: @import("scrolling.zig").Column = .{
        .width_override = snapshot.width_override,
        .expanded_owner = snapshot.expanded_owner,
        .width_owner = snapshot.width_owner,
        .viewport_y = snapshot.viewport_y,
        .viewport_max_y = snapshot.viewport_max_y,
        .viewport_anchor = snapshot.viewport_anchor,
        .viewport_dirty = snapshot.viewport_dirty,
        .reveal_focused = snapshot.reveal_focused,
    };
    errdefer copy.windows.deinit(allocator);
    try copy.windows.appendSlice(allocator, snapshot.windows);
    return copy;
}

fn restoreScrolling(allocator: std.mem.Allocator, snapshot: *const ScrollingSnapshot) !@import("scrolling.zig").State {
    var state: @import("scrolling.zig").State = .{
        .viewport_x = snapshot.viewport_x,
        .focused_column = @as(usize, snapshot.focused_column),
        .viewport_column = @as(usize, snapshot.viewport_column),
        .last_focused = snapshot.last_focused,
        .last_local_focus = snapshot.last_local_focus,
        .viewport_dirty = snapshot.viewport_dirty,
        .peek_offset = snapshot.peek_offset,
        .prefer_vertical = snapshot.prefer_vertical,
    };
    errdefer state.deinit(allocator);
    try state.columns.ensureTotalCapacity(allocator, @intCast(snapshot.columns.len));
    for (snapshot.columns) |*column| {
        const copy = try restoreScrollingColumn(allocator, column);
        state.columns.appendAssumeCapacity(copy);
    }
    for (snapshot.height_overrides) |entry| try state.height_overrides.put(allocator, entry.handle, entry.value);
    return state;
}

fn restoreGameOptions(snapshot: *const GameOptionsSnapshot) game_mode.Options {
    return .{
        .size = switch (snapshot.size.kind) {
            .native => .native,
            .pixels => .{ .pixels = .{ .width = snapshot.size.pixel_width, .height = snapshot.size.pixel_height } },
            .fraction => .{ .fraction = .{ .width = snapshot.size.fraction_width, .height = snapshot.size.fraction_height } },
        },
        .anchor = snapshot.anchor,
        .scale = snapshot.scale,
        .remainder = snapshot.remainder,
        .fallback = snapshot.fallback,
        .gaps_inner = snapshot.gaps_inner,
        .anchor_area = if (snapshot.anchor_area) |area| area.toLayout() else null,
        .scrolling_options = snapshot.scrolling_options,
    };
}

fn restoreRemainder(allocator: std.mem.Allocator, snapshot: *const RemainderSnapshot) !game_mode.RemainderState {
    var state: game_mode.RemainderState = .{};
    errdefer state.deinit(allocator);
    state.grid = try restoreGrid(allocator, &snapshot.grid);
    state.rows = try restoreRows(allocator, &snapshot.rows);
    state.tile = try restoreTile(allocator, &snapshot.tile);
    state.monocle = try restoreMonocle(allocator, &snapshot.monocle);
    state.dwindle = try restoreDwindle(allocator, &snapshot.dwindle);
    state.reverse_dwindle = try restoreDwindle(allocator, &snapshot.reverse_dwindle);
    state.scrolling = try restoreScrolling(allocator, &snapshot.scrolling);
    state.floating = try restoreFloating(allocator, &snapshot.floating);
    return state;
}

fn restoreGame(allocator: std.mem.Allocator, snapshot: *const GameSnapshot) !game_mode.State {
    var state: game_mode.State = .{
        .rule_layout_owned = snapshot.rule_layout_owned,
        .anchor = snapshot.anchor,
        .rule_anchor = snapshot.rule_anchor,
        .rule_options = restoreGameOptions(&snapshot.rule_options),
        .active_remainder = snapshot.active_remainder,
    };
    errdefer state.deinit(allocator);
    state.fallback = try restoreRemainder(allocator, &snapshot.fallback);
    state.left = try restoreRemainder(allocator, &snapshot.left);
    state.right = try restoreRemainder(allocator, &snapshot.right);
    return state;
}

fn restoreLeaf(allocator: std.mem.Allocator, snapshot: *const LeafSnapshot) !leaf.State {
    var state: leaf.State = .{ .active_layout = snapshot.active_layout };
    errdefer state.deinit(allocator);
    state.tile = try restoreTile(allocator, &snapshot.tile);
    state.monocle = try restoreMonocle(allocator, &snapshot.monocle);
    state.grid = try restoreGrid(allocator, &snapshot.grid);
    state.rows = try restoreRows(allocator, &snapshot.rows);
    state.dwindle = try restoreDwindle(allocator, &snapshot.dwindle);
    state.reverse_dwindle = try restoreDwindle(allocator, &snapshot.reverse_dwindle);
    state.scrolling = try restoreScrolling(allocator, &snapshot.scrolling);
    state.floating = try restoreFloating(allocator, &snapshot.floating);
    state.game_mode = try restoreGame(allocator, &snapshot.game_mode);
    return state;
}

fn restoreComposable(allocator: std.mem.Allocator, snapshot: *const ComposableSnapshot) !@import("composable.zig").State {
    var state: @import("composable.zig").State = .{
        .enabled = snapshot.enabled,
        .layouts = snapshot.layouts,
        .active = @min(snapshot.active, config.max_composable_regions - 1),
        .last_focused = snapshot.last_focused,
        .first_member = snapshot.first_member,
    };
    errdefer state.deinit(allocator);
    for (&state.children, &snapshot.children) |*child, *original| {
        child.* = try restoreLeaf(allocator, original);
    }
    for (snapshot.membership) |entry| try state.membership.put(allocator, entry.handle, entry.value);
    return state;
}

test "layout snapshot preserves ordering, floats, scrolling and composable state" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const snapshot_allocator = arena.allocator();

    var state: engine.State = .{ .active_layout = .scrolling };
    defer state.deinit(a);
    try state.standalone.tile.order.items.appendSlice(a, &.{ 3, 1, 2 });
    state.standalone.tile.master_ratio_override = 0.42;
    try state.standalone.tile.height_overrides.put(a, 2, 140);
    state.standalone.monocle.current = 1;
    try state.standalone.floating.rects.put(a, 3, .{ .x = 10, .y = 20, .width = 300, .height = 200 });
    state.standalone.floating.next_cascade = 4;
    try state.standalone.scrolling.columns.append(a, .{
        .windows = .empty,
        .width_override = 410,
        .expanded_owner = 1,
        .viewport_y = 77,
        .viewport_max_y = 300,
        .viewport_anchor = 2,
        .viewport_dirty = true,
    });
    try state.standalone.scrolling.columns.items[0].windows.appendSlice(a, &.{ 3, 2 });
    try state.standalone.scrolling.height_overrides.put(a, 3, 180);
    state.standalone.scrolling.viewport_x = 55;
    state.standalone.scrolling.focused_column = 1;
    try state.composite.membership.put(a, 3, 2);
    state.composite.enabled = .{ true, true, false, false };
    state.composite.layouts = .{ .tile, .scrolling, .tile, .tile };
    state.composite.active = 1;

    const snapshot = try capture(snapshot_allocator, &state);
    var restored = try restore(a, &snapshot);
    defer restored.deinit(a);

    try std.testing.expectEqual(config.LayoutId.scrolling, restored.active_layout);
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 1, 2 }, restored.standalone.tile.order.items.items);
    try std.testing.expectEqual(@as(?f64, 0.42), restored.standalone.tile.master_ratio_override);
    try std.testing.expectEqual(@as(?i32, 140), restored.standalone.tile.height_overrides.get(2));
    try std.testing.expectEqual(@as(?types.Handle, 1), restored.standalone.monocle.current);
    try std.testing.expectEqual(types.Rect{ .x = 10, .y = 20, .width = 300, .height = 200 }, restored.standalone.floating.rects.get(3).?);
    try std.testing.expectEqual(@as(u32, 4), restored.standalone.floating.next_cascade);
    try std.testing.expectEqual(@as(usize, 1), restored.standalone.scrolling.columns.items.len);
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 2 }, restored.standalone.scrolling.columns.items[0].windows.items);
    try std.testing.expectEqual(@as(?i32, 410), restored.standalone.scrolling.columns.items[0].width_override);
    try std.testing.expectEqual(@as(?i32, 180), restored.standalone.scrolling.height_overrides.get(3));
    try std.testing.expectEqual(@as(i32, 55), restored.standalone.scrolling.viewport_x);
    try std.testing.expectEqual(@as(usize, 1), restored.standalone.scrolling.focused_column);
    try std.testing.expectEqual(@as(?u8, 2), restored.composite.membership.get(3));
    try std.testing.expectEqual(config.LayoutId.scrolling, restored.composite.layouts[1]);
}

test "layout snapshot restores focused split trees and rejects corrupt trees" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const snapshot_allocator = arena.allocator();

    var state: engine.State = .{};
    defer state.deinit(a);
    const windows = [_]types.Window{ .{ .handle = 7 }, .{ .handle = 8 }, .{ .handle = 9 } };
    const placements = try dwindle.arrange(a, &state.standalone.dwindle, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, .{ .gaps_outer = 0, .gaps_inner = 4 }, .{ .split_focused = true });
    defer a.free(placements);
    try std.testing.expect(state.standalone.dwindle.root != null);

    const snapshot = try capture(snapshot_allocator, &state);
    var restored = try restore(a, &snapshot);
    defer restored.deinit(a);
    try std.testing.expect(restored.standalone.dwindle.root != null);
    try std.testing.expectEqualSlices(types.Handle, &.{ 7, 8, 9 }, restored.standalone.dwindle.order.items.items);

    var corrupt = snapshot;
    corrupt.standalone.dwindle.tree = .{ .nodes = &.{.{ .first = 0, .second = 0 }}, .root = 0 };
    try std.testing.expectError(error.InvalidLayoutSnapshot, restore(a, &corrupt));

    const encoded = try std.json.Stringify.valueAlloc(snapshot_allocator, snapshot, .{});
    const decoded = try std.json.parseFromSliceLeaky(Snapshot, snapshot_allocator, encoded, .{ .allocate = .alloc_always });
    var restored_from_json = try restore(a, &decoded);
    defer restored_from_json.deinit(a);
    try std.testing.expect(restored_from_json.standalone.dwindle.root != null);
    try std.testing.expectEqualSlices(types.Handle, &.{ 7, 8, 9 }, restored_from_json.standalone.dwindle.order.items.items);
}
