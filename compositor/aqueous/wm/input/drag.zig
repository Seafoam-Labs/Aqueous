// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const PolicyState = @import("../state/PolicyState.zig");
const types = @import("../layout/types.zig");
const geometry_policy = @import("../geometry.zig");
const layout_config = @import("../config/layout.zig");

pub const Action = enum { move_floating, resize_floating, resize_scrolling, swap_tiled };
pub const ResizeAxis = enum { horizontal, vertical };

pub const ResizeEdges = geometry_policy.ResizeEdges;

/// The layout dispatcher selects this path for every non-stacking layout.
pub fn tiledMoveAllowed(kind: PolicyState.Kind, fixed: bool, fullscreen: bool) bool {
    return kind == .tiled and !fixed and !fullscreen;
}

test "tiled moves reject fixed fullscreen and non-tiled windows" {
    try std.testing.expect(tiledMoveAllowed(.tiled, false, false));
    try std.testing.expect(!tiledMoveAllowed(.tiled, true, false));
    try std.testing.expect(!tiledMoveAllowed(.tiled, false, true));
    inline for (std.meta.tags(PolicyState.Kind)) |kind| {
        if (kind != .tiled) try std.testing.expect(!tiledMoveAllowed(kind, false, false));
    }
}

/// Client decoration resize requests use freeform geometry. Modifier drags
/// have a separate tiled/scrolling policy and do not use this affordance.
pub fn clientResizeAllowed(kind: PolicyState.Kind, fixed: bool, floating_layout: bool) bool {
    return !fixed and (kind == .floating or (kind == .tiled and floating_layout));
}

test "client resize affordance matches freeform request policy" {
    try std.testing.expect(clientResizeAllowed(.floating, false, false));
    try std.testing.expect(clientResizeAllowed(.tiled, false, true));
    try std.testing.expect(!clientResizeAllowed(.floating, true, false));
    try std.testing.expect(!clientResizeAllowed(.tiled, false, false));
    try std.testing.expect(!clientResizeAllowed(.maximized, false, true));
    try std.testing.expect(!clientResizeAllowed(.minimized, false, true));
}

pub const double_click_msec: u32 = 400;
pub const click_motion_tolerance: f64 = 4;

/// Latch the first axis with a larger cumulative displacement. An exact tie
/// remains undecided until a later motion event establishes a majority.
pub fn selectResizeAxis(current: ?ResizeAxis, dx: i32, dy: i32) ?ResizeAxis {
    if (current) |axis| return axis;
    const horizontal = @abs(@as(i64, dx));
    const vertical = @abs(@as(i64, dy));
    if (horizontal == vertical) return null;
    return if (horizontal > vertical) .horizontal else .vertical;
}

/// Pick the resize edges from the pointer's quadrant within the grabbed
/// window. The opposing corner stays anchored during the drag. Degenerate
/// rectangles fall back to the default bottom-right corner. An exact center
/// tie favors bottom-right.
pub fn edgesForPointer(rect: types.Rect, x: f64, y: f64) ResizeEdges {
    if (rect.width <= 0 or rect.height <= 0) return .{ .bottom = true, .right = true };
    const center_x: f64 = @floatFromInt(@as(i64, rect.x) * 2 + rect.width);
    const center_y: f64 = @floatFromInt(@as(i64, rect.y) * 2 + rect.height);
    return .{
        .top = y * 2.0 < center_y,
        .bottom = y * 2.0 >= center_y,
        .left = x * 2.0 < center_x,
        .right = x * 2.0 >= center_x,
    };
}

pub fn edgesForAxis(edges: ResizeEdges, axis: ResizeAxis) ResizeEdges {
    var selected = edges;
    switch (axis) {
        .horizontal => {
            selected.top = false;
            selected.bottom = false;
        },
        .vertical => {
            selected.left = false;
            selected.right = false;
        },
    }
    return selected;
}

/// Press-time edge policy for modifier drags. Floating resizes hit-test the
/// on-screen rect so the corner opposing the pointer stays anchored, even
/// when the drag started from restored snap geometry elsewhere. Scrolling
/// resizes keep the bottom-right default and latch an axis on first motion;
/// an empty edge set would turn every motion into a no-op. Move and swap
/// actions do not move edges.
pub fn edgesForAction(drag_action: Action, rect: types.Rect, x: f64, y: f64) ResizeEdges {
    return switch (drag_action) {
        .resize_floating => edgesForPointer(rect, x, y),
        .resize_scrolling => .{ .bottom = true, .right = true },
        .move_floating, .swap_tiled => .{},
    };
}

pub fn stayedClick(pointer_x: f64, pointer_y: f64, last_x: f64, last_y: f64) bool {
    return @abs(last_x - pointer_x) <= click_motion_tolerance and
        @abs(last_y - pointer_y) <= click_motion_tolerance;
}

pub fn withinDoubleClick(previous_msec: u32, current_msec: u32) bool {
    return current_msec -% previous_msec <= double_click_msec;
}

/// Position a restored floating rectangle beneath the pointer which initiated
/// a move from maximized state. Preserve the horizontal grab ratio so dragging
/// from either end of a titlebar feels stable, and retain the pointer's
/// vertical offset from the maximized top edge.
pub fn restoredMoveStart(
    maximized: types.Rect,
    normal: types.Rect,
    pointer_x: f64,
    pointer_y: f64,
) types.Rect {
    const maximized_width: f64 = @floatFromInt(@max(1, maximized.width));
    const normal_width: f64 = @floatFromInt(normal.width);
    const normal_height: f64 = @floatFromInt(normal.height);
    const horizontal_ratio = std.math.clamp(
        (pointer_x - @as(f64, @floatFromInt(maximized.x))) / maximized_width,
        0,
        1,
    );
    const vertical_offset = std.math.clamp(
        pointer_y - @as(f64, @floatFromInt(maximized.y)),
        0,
        @max(0, normal_height - 1),
    );
    return .{
        .x = @intFromFloat(@round(pointer_x - horizontal_ratio * normal_width)),
        .y = @intFromFloat(@round(pointer_y - vertical_offset)),
        .width = normal.width,
        .height = normal.height,
    };
}

pub fn action(
    button: u32,
    kind: PolicyState.Kind,
    layout_floating: bool,
    scrolling_resizable: bool,
) Action {
    if (button == 0x110 and kind == .tiled and !layout_floating) return .swap_tiled;
    if (button == 0x111 and kind == .tiled and scrolling_resizable) return .resize_scrolling;
    return if (button == 0x111) .resize_floating else .move_floating;
}

/// Client-initiated (titlebar) moves rearrange tiles instead of floating, but
/// only when a shell-drawn titlebar supplies the grab affordance. Members of a
/// floating layout and windows without a shell titlebar keep freeform move
/// semantics, so CSD/X11 move requests on tiled windows are unchanged.
pub fn clientMoveAction(kind: PolicyState.Kind, layout_floating: bool, has_shell_titlebar: bool) Action {
    if (kind == .tiled and !layout_floating and has_shell_titlebar) return .swap_tiled;
    return .move_floating;
}

test "client titlebar move swaps tiled windows only with a shell titlebar" {
    try std.testing.expectEqual(Action.swap_tiled, clientMoveAction(.tiled, false, true));
    try std.testing.expectEqual(Action.move_floating, clientMoveAction(.tiled, false, false));
    try std.testing.expectEqual(Action.move_floating, clientMoveAction(.tiled, true, true));
    try std.testing.expectEqual(Action.move_floating, clientMoveAction(.floating, false, true));
    try std.testing.expectEqual(Action.move_floating, clientMoveAction(.maximized, false, true));
}

pub fn resize(start: types.Rect, dx: i32, dy: i32, edges: ResizeEdges) types.Rect {
    return geometry_policy.resize(start, dx, dy, edges, .{});
}

pub fn resizeConstrained(start: types.Rect, dx: i32, dy: i32, edges: ResizeEdges, constraints: geometry_policy.Constraints) types.Rect {
    return geometry_policy.resize(start, dx, dy, edges, constraints);
}

/// Divide a tiled target into vertical stacking zones and horizontal column
/// insertion zones. Top/bottom take priority so dropping near a horizontal
/// divider is stable even for narrow columns.
pub fn dropZone(geometry: types.Rect, x: f64, y: f64) types.DropZone {
    const top: f64 = @floatFromInt(geometry.y);
    const left: f64 = @floatFromInt(geometry.x);
    const width: f64 = @floatFromInt(geometry.width);
    const height: f64 = @floatFromInt(geometry.height);
    if (y < top + height / 3.0) return .stack_before;
    if (y >= top + height * 2.0 / 3.0) return .stack_after;
    return if (x < left + width / 2.0) .column_before else .column_after;
}

/// Intent preview for a tiled drop. Scrolling shows the same four insertion
/// regions as dropZone(); every other tiled layout previews a full-window swap.
/// This is a visualization, not a second layout engine: once the manage cycle
/// settles, the overlay retargets to the dragged window's authoritative box.
pub fn previewGeometry(active_layout: layout_config.LayoutId, target: types.Rect, zone: types.DropZone) types.Rect {
    if (active_layout != .scrolling) return target;
    const half_width = @max(1, @divTrunc(target.width, 2));
    const half_height = @max(1, @divTrunc(target.height, 2));
    return switch (zone) {
        .stack_before => .{ .x = target.x, .y = target.y, .width = target.width, .height = half_height },
        .stack_after => .{ .x = target.x, .y = target.bottom() - half_height, .width = target.width, .height = half_height },
        .column_before => .{ .x = target.x, .y = target.y, .width = half_width, .height = target.height },
        .column_after => .{ .x = target.right() - half_width, .y = target.y, .width = half_width, .height = target.height },
    };
}

test "drop preview uses scrolling insertion regions" {
    const target: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 180 };
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 300, .height = 90 },
        previewGeometry(.scrolling, target, .stack_before),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 140, .width = 300, .height = 90 },
        previewGeometry(.scrolling, target, .stack_after),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 150, .height = 180 },
        previewGeometry(.scrolling, target, .column_before),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 250, .y = 50, .width = 150, .height = 180 },
        previewGeometry(.scrolling, target, .column_after),
    );
    try std.testing.expectEqual(target, previewGeometry(.grid, target, .column_after));
    try std.testing.expectEqual(target, previewGeometry(.tile, target, .stack_before));
}

test "modified left drag swaps tiled windows without forcing floating" {
    try std.testing.expectEqual(Action.swap_tiled, action(0x110, .tiled, false, false));
    try std.testing.expectEqual(Action.move_floating, action(0x110, .floating, false, false));
    try std.testing.expectEqual(Action.move_floating, action(0x110, .tiled, true, false));
    try std.testing.expectEqual(Action.resize_floating, action(0x111, .tiled, false, false));
}

test "modified right drag keeps scrolling members tiled" {
    try std.testing.expectEqual(Action.resize_scrolling, action(0x111, .tiled, false, true));
    try std.testing.expectEqual(Action.resize_floating, action(0x111, .floating, false, true));
}

test "tiled resize locks to the first dominant axis" {
    try std.testing.expectEqual(@as(?ResizeAxis, null), selectResizeAxis(null, 0, 0));
    try std.testing.expectEqual(@as(?ResizeAxis, null), selectResizeAxis(null, 4, -4));
    try std.testing.expectEqual(@as(?ResizeAxis, .horizontal), selectResizeAxis(null, -5, 4));
    try std.testing.expectEqual(@as(?ResizeAxis, .vertical), selectResizeAxis(null, 2, -3));
    try std.testing.expectEqual(@as(?ResizeAxis, .horizontal), selectResizeAxis(.horizontal, 1, 50));
    try std.testing.expectEqual(@as(?ResizeAxis, .vertical), selectResizeAxis(.vertical, 50, 1));
}

test "tiled resize edges retain only the selected axis" {
    const all: ResizeEdges = .{ .top = true, .bottom = true, .left = true, .right = true };
    try std.testing.expectEqual(
        ResizeEdges{ .left = true, .right = true },
        edgesForAxis(all, .horizontal),
    );
    try std.testing.expectEqual(
        ResizeEdges{ .top = true, .bottom = true },
        edgesForAxis(all, .vertical),
    );
}

test "double click timing and motion reject drags" {
    try std.testing.expect(stayedClick(100, 50, 103, 54));
    try std.testing.expect(!stayedClick(100, 50, 105, 50));
    try std.testing.expect(withinDoubleClick(1000, 1400));
    try std.testing.expect(!withinDoubleClick(1000, 1401));
    try std.testing.expect(withinDoubleClick(std.math.maxInt(u32) - 10, 20));
}

test "maximized move restore keeps the titlebar beneath the pointer" {
    const maximized: types.Rect = .{ .x = 100, .y = 40, .width = 1200, .height = 800 };
    const normal: types.Rect = .{ .x = 250, .y = 180, .width = 600, .height = 400 };

    try std.testing.expectEqual(
        types.Rect{ .x = 400, .y = 40, .width = 600, .height = 400 },
        restoredMoveStart(maximized, normal, 700, 62),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 40, .width = 600, .height = 400 },
        restoredMoveStart(maximized, normal, 100, 50),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 700, .y = 40, .width = 600, .height = 400 },
        restoredMoveStart(maximized, normal, 1300, 55),
    );
}

test "drop zones distinguish vertical stacks from adjacent columns" {
    const geometry: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 180 };
    try std.testing.expectEqual(types.DropZone.stack_before, dropZone(geometry, 250, 60));
    try std.testing.expectEqual(types.DropZone.stack_after, dropZone(geometry, 250, 220));
    try std.testing.expectEqual(types.DropZone.column_before, dropZone(geometry, 120, 140));
    try std.testing.expectEqual(types.DropZone.column_after, dropZone(geometry, 380, 140));
}

test "pointer quadrants select the opposing resize anchor" {
    const rect: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 200 };
    try std.testing.expectEqual(
        ResizeEdges{ .top = true, .left = true },
        edgesForPointer(rect, 120, 60),
    );
    try std.testing.expectEqual(
        ResizeEdges{ .top = true, .right = true },
        edgesForPointer(rect, 380, 60),
    );
    try std.testing.expectEqual(
        ResizeEdges{ .bottom = true, .left = true },
        edgesForPointer(rect, 120, 240),
    );
    try std.testing.expectEqual(
        ResizeEdges{ .bottom = true, .right = true },
        edgesForPointer(rect, 380, 240),
    );
    // Exact center favors the default bottom-right corner.
    try std.testing.expectEqual(
        ResizeEdges{ .bottom = true, .right = true },
        edgesForPointer(rect, 250, 150),
    );
    // Degenerate rectangles keep the default corner.
    const degenerate: types.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 100 };
    try std.testing.expectEqual(
        ResizeEdges{ .bottom = true, .right = true },
        edgesForPointer(degenerate, 50, 50),
    );
}

test "modifier drag edges follow the action policy" {
    const rect: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 200 };
    try std.testing.expectEqual(
        ResizeEdges{ .top = true, .left = true },
        edgesForAction(.resize_floating, rect, 120, 60),
    );
    try std.testing.expectEqual(
        ResizeEdges{ .bottom = true, .right = true },
        edgesForAction(.resize_scrolling, rect, 120, 60),
    );
    try std.testing.expectEqual(ResizeEdges{}, edgesForAction(.move_floating, rect, 120, 60));
    try std.testing.expectEqual(ResizeEdges{}, edgesForAction(.swap_tiled, rect, 120, 60));
}

test "scrolling drag edges resize on both latched axes" {
    const start: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 200 };
    const edges = edgesForAction(.resize_scrolling, start, 150, 100);
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 340, .height = 200 },
        resize(start, 40, 9, edgesForAxis(edges, .horizontal)),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 300, .height = 230 },
        resize(start, 9, 30, edgesForAxis(edges, .vertical)),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 260, .height = 200 },
        resize(start, -40, 0, edgesForAxis(edges, .horizontal)),
    );
}

test "floating resize preserves the requested edge anchors" {
    const start: types.Rect = .{ .x = 100, .y = 50, .width = 300, .height = 200 };
    try std.testing.expectEqual(
        types.Rect{ .x = 80, .y = 40, .width = 320, .height = 210 },
        resize(start, -20, -10, .{ .top = true, .left = true }),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 100, .y = 50, .width = 340, .height = 230 },
        resize(start, 40, 30, .{ .bottom = true, .right = true }),
    );
    try std.testing.expectEqual(
        types.Rect{ .x = 399, .y = 249, .width = 1, .height = 1 },
        resize(start, 500, 500, .{ .top = true, .left = true }),
    );
}

/// A client-provided offset is a hint. Keep extreme signed protocol values
/// away from layout integer overflow while retaining negative output positions.
pub fn toplevelDragOrigin(pointer: f64, offset: i32) i32 {
    const limit: f64 = @floatFromInt(std.math.maxInt(i32) / 4);
    return @intFromFloat(std.math.clamp(@round(pointer - @as(f64, @floatFromInt(offset))), -limit, limit));
}

test "toplevel drag offsets use logical geometry and saturate hostile hints" {
    try std.testing.expectEqual(@as(i32, 620), toplevelDragOrigin(650, 30));
    try std.testing.expectEqual(@as(i32, -225), toplevelDragOrigin(-200.25, 25));
    try std.testing.expectEqual(@as(i32, 31), toplevelDragOrigin(10.5, -20));
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32) / 4), toplevelDragOrigin(1280, std.math.minInt(i32)));
    try std.testing.expectEqual(@as(i32, -(std.math.maxInt(i32) / 4)), toplevelDragOrigin(-1280, std.math.maxInt(i32)));
}
