// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const math = @import("math.zig");
const types = @import("types.zig");

pub const Column = struct {
    windows: std.ArrayListUnmanaged(types.Handle) = .empty,
    /// Pointer resizing records an explicit logical-pixel width for the whole
    /// column. Null follows the member rule or configured column fraction.
    width_override: ?i32 = null,
    /// The member whose per-window flag currently expands this column. All
    /// members necessarily share the column width.
    expanded_owner: ?types.Handle = null,
    /// Retain the member supplying a fractional base width across focus and
    /// row changes. All members share the destination column's width.
    width_owner: ?types.Handle = null,
    /// Vertical viewport state is kept on the column so moving between columns
    /// restores each stack to its previous position.
    viewport_y: i32 = 0,
    viewport_max_y: i32 = 0,
    viewport_anchor: ?types.Handle = null,
    viewport_dirty: bool = false,
    reveal_focused: bool = false,

    fn deinit(column: *Column, allocator: std.mem.Allocator) void {
        column.windows.deinit(allocator);
    }
};

pub const State = struct {
    columns: std.ArrayListUnmanaged(Column) = .empty,
    /// Vertical sizing belongs to a member rather than its column. Keeping the
    /// overrides keyed by stable handle lets them follow reorders and stacking
    /// operations inside this scrolling state.
    height_overrides: std.AutoHashMapUnmanaged(types.Handle, i32) = .empty,
    viewport_x: i32 = 0,
    focused_column: usize = 0,
    viewport_column: usize = 0,
    last_focused: ?types.Handle = null,
    /// Keep a local insertion fallback when focus leaves this instance.
    last_local_focus: ?types.Handle = null,
    viewport_dirty: bool = false,
    /// Transient viewport offset in layout pixels applied on top of the
    /// settled viewport without accumulating into viewport_x. Positive values
    /// shift the viewport right, exposing the right edge. The window manager
    /// arms it to acknowledge a move that is invisible while the focused
    /// column fills the viewport, and clears it after a short dwell.
    peek_offset: i32 = 0,
    /// Effective vertical preference from the most recent arrange: the
    /// configured portrait option applied while this instance's usable
    /// rectangle was taller than it was wide.
    prefer_vertical: bool = false,

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        for (state.columns.items) |*column| column.deinit(allocator);
        state.columns.deinit(allocator);
        state.height_overrides.deinit(allocator);
    }
};

pub const Options = struct {
    column_width: f64 = 0.5,
    center_focused: bool = true,
    follow_new_windows: bool = true,
    /// Where a newly managed window is placed relative to the focus anchor.
    /// Any explicit position takes precedence over portrait stacking.
    new_window_position: types.NewWindowPosition = .append,
    prefer_vertical_on_portrait: bool = false,
    snap_to_columns: bool = false,
    allow_overscroll: bool = true,
};

const Location = struct { column: usize, row: usize };

/// An insertion target; a null row creates a new column at `column`.
const Insertion = struct { column: usize, row: ?usize };

pub fn arrange(
    allocator: std.mem.Allocator,
    state: *State,
    usable_area: types.Rect,
    windows: []const types.Window,
    focused: ?types.Handle,
    options: types.Options,
    scrolling_options: Options,
) ![]types.Placement {
    const position = scrolling_options.new_window_position;
    const prefer_vertical = position == .append and
        scrolling_options.prefer_vertical_on_portrait and usable_area.height > usable_area.width;
    const added = try sync(state, allocator, windows, focused, options.new_window_anchor, prefer_vertical, position);
    state.prefer_vertical = prefer_vertical;
    if (added) |location| {
        const member = findWindow(windows, state.columns.items[location.column].windows.items[location.row]).?;
        const effective_position = member.scrolling_position orelse position;
        // An explicit rule index or position overrides portrait stacking; a
        // rule-owned vertical arrival still anchors its column's viewport.
        const vertical_arrival = member.scrolling_index == null and
            (effective_position == .above or effective_position == .below or
                (prefer_vertical and member.scrolling_position == null));
        if (vertical_arrival and scrolling_options.follow_new_windows) {
            const column = &state.columns.items[location.column];
            column.viewport_anchor = column.windows.items[location.row];
            column.viewport_dirty = true;
        }
    }
    const result = try allocator.alloc(types.Placement, windows.len);
    errdefer allocator.free(result);
    if (state.columns.items.len == 0) {
        state.viewport_x = 0;
        state.focused_column = 0;
        state.viewport_column = 0;
        state.last_focused = null;
        state.last_local_focus = null;
        state.viewport_dirty = false;
        state.peek_offset = 0;
        return result;
    }

    const area = math.shrink(usable_area, options.gaps_outer);
    const border_width = options.border.width;
    // Scrolling dimensions describe the complete tile footprint. Borders are
    // drawn outside the client surface, so reserve their space here instead of
    // letting them enlarge the tile and consume the configured gaps.
    const base_width = fractionalContentWidth(area.width, scrolling_options.column_width, border_width);
    const widths = try allocator.alloc(i32, state.columns.items.len);
    defer allocator.free(widths);
    const offsets = try allocator.alloc(i32, state.columns.items.len);
    defer allocator.free(offsets);

    var cursor: i32 = 0;
    for (state.columns.items, widths, offsets) |column, *width, *offset| {
        var minimum_width: i32 = 0;
        var maximum_width: i32 = 0;
        for (column.windows.items) |handle| {
            const window = findWindow(windows, handle).?;
            minimum_width = @max(minimum_width, window.min_width);
            if (window.max_width > 0) {
                maximum_width = if (maximum_width == 0)
                    window.max_width
                else
                    @min(maximum_width, window.max_width);
            }
        }
        const fractional_width = if (column.width_owner) |owner|
            fractionalContentWidth(area.width, findWindow(windows, owner).?.scrolling_width.?, border_width)
        else
            base_width;
        const requested_width = if (column.expanded_owner != null)
            contentLength(area.width, border_width)
        else
            column.width_override orelse fractional_width;
        width.* = if (column.expanded_owner == null and column.width_override != null)
            clampRequestedSize(requested_width, minimum_width, maximum_width)
        else
            @max(requested_width, minimum_width);
        offset.* = cursor;
        cursor += outerLength(width.*, border_width) + options.gaps_inner;
    }
    const total_width = cursor - options.gaps_inner;

    const focus_changed = focused != state.last_focused;
    var resolved_focus = false;
    var focused_location: ?Location = null;
    var focused_column_changed = false;
    if (focused) |handle| {
        if (locate(state, handle)) |location| {
            resolved_focus = true;
            state.last_local_focus = handle;
            focused_location = location;
            focused_column_changed = location.column != state.focused_column;
            state.focused_column = location.column;
            if (focus_changed or focused_column_changed) state.viewport_column = location.column;
        }
    }
    if (!resolved_focus and scrolling_options.follow_new_windows and added != null) {
        const target_column = added.?.column;
        state.focused_column = target_column;
        state.viewport_column = target_column;
        state.viewport_dirty = true;
    }
    state.focused_column = @min(state.focused_column, state.columns.items.len - 1);
    state.viewport_column = @min(state.viewport_column, state.columns.items.len - 1);
    state.last_focused = focused;
    const packs_visible_columns = !scrolling_options.center_focused and !scrolling_options.snap_to_columns;
    if (packs_visible_columns) {
        const column_start = offsets[state.viewport_column];
        const column_end = column_start + outerLength(widths[state.viewport_column], border_width);
        if (column_start < state.viewport_x) {
            state.viewport_x = column_start;
        } else if (column_end > state.viewport_x + area.width) {
            state.viewport_x = column_end - area.width;
        }
        // A non-centering viewport should not retain blank overscroll space
        // from a previous centered arrangement or configuration reload.
        state.viewport_x = std.math.clamp(state.viewport_x, 0, @max(0, total_width - area.width));
        state.viewport_dirty = false;
    } else if (scrolling_options.center_focused or scrolling_options.snap_to_columns or state.viewport_dirty) {
        state.viewport_x = offsets[state.viewport_column] +
            @divTrunc(outerLength(widths[state.viewport_column], border_width), 2) -
            @divTrunc(area.width, 2);
        state.viewport_dirty = false;
    }
    if (!scrolling_options.allow_overscroll) {
        state.viewport_x = std.math.clamp(state.viewport_x, 0, @max(0, total_width - area.width));
    }
    // The peek shifts placements and their visibility for this arrangement
    // only, leaving the settled viewport untouched so clearing it settles the
    // strip back to exactly the pre-peek geometry.
    const view_x = state.viewport_x + state.peek_offset;

    var write: usize = 0;
    for (state.columns.items, widths, offsets, 0..) |*column, width, offset, column_index| {
        const rows = try splitColumnRows(
            allocator,
            state,
            column.windows.items,
            windows,
            area.height,
            options.gaps_inner,
            border_width,
        );
        defer allocator.free(rows);
        const total_height = rows[rows.len - 1].offset + rows[rows.len - 1].size + border_width;
        column.viewport_max_y = @max(0, total_height - area.height);
        column.viewport_y = std.math.clamp(column.viewport_y, 0, column.viewport_max_y);
        if (column.viewport_anchor != null and
            std.mem.indexOfScalar(types.Handle, column.windows.items, column.viewport_anchor.?) == null)
        {
            column.viewport_anchor = null;
        }

        const reveal_location = if (focused_location) |location|
            if (location.column == column_index and (focus_changed or focused_column_changed or column.reveal_focused)) location.row else null
        else
            null;
        if (column.viewport_dirty) {
            if (column.viewport_anchor) |anchor| {
                if (std.mem.indexOfScalar(types.Handle, column.windows.items, anchor)) |row_index| {
                    column.viewport_y = centeredRowOffset(rows[row_index], area.height, column.viewport_max_y, border_width);
                }
            }
            column.viewport_dirty = false;
        } else if (reveal_location) |row_index| {
            column.viewport_anchor = column.windows.items[row_index];
            column.viewport_y = revealRow(rows[row_index], column.viewport_y, area.height, column.viewport_max_y, border_width);
        }
        column.reveal_focused = false;
        if (column.viewport_max_y == 0) column.viewport_y = 0;

        const x = area.x + border_width + offset - view_x;
        for (column.windows.items, rows) |handle, row| {
            const geometry: types.Rect = .{
                .x = x,
                .y = area.y + row.offset - column.viewport_y,
                .width = width,
                .height = row.size,
            };
            const footprint: types.Rect = .{
                .x = geometry.x - border_width,
                .y = geometry.y - border_width,
                .width = outerLength(geometry.width, border_width),
                .height = outerLength(geometry.height, border_width),
            };
            const intersection = math.intersect(footprint, area);
            const visible = intersection.width > 0 and intersection.height > 0;
            result[write] = .{
                .handle = handle,
                .geometry = geometry,
                // Keep the complete viewport, including for placements whose
                // settled geometry is off-screen. The compositor intersects
                // this box with the live surface, while position animations
                // use it as the fixed aperture that entering and leaving
                // members move behind. Reducing this to the final intersection
                // truncates that motion and makes viewport changes look like
                // windows appearing/disappearing instead of one smooth strip.
                .clip = .{
                    .x = area.x - geometry.x,
                    .y = area.y - geometry.y,
                    .width = area.width,
                    .height = area.height,
                },
                .z_order = 0,
                .visible = visible,
                .border = options.border,
            };
            write += 1;
        }
    }
    return result;
}

/// Pan by whole columns. Keeping the viewport anchor separate from keyboard
/// focus lets an explicit pan survive the following manage cycle.
pub fn scrollViewport(state: *State, delta_columns: i32) bool {
    const count = state.columns.items.len;
    if (count == 0 or delta_columns == 0) return false;
    const current: i64 = @intCast(@min(state.viewport_column, count - 1));
    const last: i64 = @intCast(count - 1);
    const requested = std.math.clamp(current + @as(i64, delta_columns), 0, last);
    const next: usize = @intCast(requested);
    if (next == state.viewport_column) return false;
    state.viewport_column = next;
    state.viewport_dirty = true;
    return true;
}

/// Pan the focused column vertically by whole members without changing focus.
/// The cached overflow bound is refreshed by arrange(), so this is a no-op for
/// columns whose members fit in the viewport.
pub fn scrollColumn(state: *State, focused: types.Handle, delta_rows: i32) bool {
    if (delta_rows == 0) return false;
    const location = locate(state, focused) orelse return false;
    const column = &state.columns.items[location.column];
    if (column.viewport_max_y == 0) return false;
    const current_row = if (column.viewport_anchor) |anchor|
        std.mem.indexOfScalar(types.Handle, column.windows.items, anchor) orelse location.row
    else
        location.row;
    const last: i64 = @intCast(column.windows.items.len - 1);
    const requested = std.math.clamp(
        @as(i64, @intCast(current_row)) + @as(i64, delta_rows),
        0,
        last,
    );
    const next: usize = @intCast(requested);
    if (next == current_row) return false;
    column.viewport_anchor = column.windows.items[next];
    column.viewport_dirty = true;
    column.reveal_focused = false;
    return true;
}

/// Whether the most recent arrange stacked this instance vertically. Input
/// policy uses this to follow the stacked axis with the primary navigation
/// chord instead of panning columns.
pub fn prefersVerticalScroll(state: *const State, handle: types.Handle) bool {
    return state.prefer_vertical and containsHandle(state, handle);
}

/// Window occupying the primary position of the selected viewport column.
/// Explicit keyboard viewport movement uses this to keep keyboard focus with
/// the content it brought on-screen. Pointer focus remains an independent
/// input-policy decision.
pub fn viewportFocusTarget(state: *const State) ?types.Handle {
    if (state.columns.items.len == 0) return null;
    const column = &state.columns.items[@min(state.viewport_column, state.columns.items.len - 1)];
    if (column.viewport_anchor) |anchor| {
        if (contains(column.windows.items, anchor)) return anchor;
    }
    return if (column.windows.items.len > 0) column.windows.items[0] else null;
}

pub fn swap(state: *State, a: types.Handle, b: types.Handle) bool {
    if (a == b) return false;
    const a_location = locate(state, a) orelse return false;
    const b_location = locate(state, b) orelse return false;
    std.mem.swap(
        types.Handle,
        &state.columns.items[a_location.column].windows.items[a_location.row],
        &state.columns.items[b_location.column].windows.items[b_location.row],
    );
    return true;
}

pub fn moveColumn(state: *State, focused: types.Handle, delta: i32) bool {
    if (delta == 0) return false;
    const location = locate(state, focused) orelse return false;
    const destination = @as(i64, @intCast(location.column)) + @as(i64, delta);
    if (destination < 0 or destination >= state.columns.items.len) return false;
    std.mem.swap(Column, &state.columns.items[location.column], &state.columns.items[@intCast(destination)]);
    return true;
}

/// Move the focused member into the adjacent column in the requested
/// direction. This is distinct from moveColumn(): window movement builds a
/// vertical stack, while explicit column movement swaps whole columns.
pub fn moveToAdjacentColumn(
    state: *State,
    allocator: std.mem.Allocator,
    focused: types.Handle,
    delta: i32,
) !bool {
    if (delta == 0) return false;
    const location = locate(state, focused) orelse return false;
    const destination = @as(i64, @intCast(location.column)) + @as(i64, delta);
    if (destination < 0 or destination >= state.columns.items.len) {
        // A stacked member can leave its column at either horizontal edge.
        // Do not move a single-window edge column: it is already expelled.
        if (state.columns.items[location.column].windows.items.len == 1) return false;
        var new_column = try singleWindowColumn(allocator, focused);
        errdefer new_column.deinit(allocator);
        try state.columns.ensureUnusedCapacity(allocator, 1);
        detach(state, location, allocator);
        const insert_at = if (delta < 0) location.column else location.column + 1;
        state.columns.insert(allocator, insert_at, new_column) catch unreachable;
        state.columns.items[insert_at].viewport_anchor = focused;
        state.columns.items[insert_at].reveal_focused = true;
        return true;
    }
    const target_handle = state.columns.items[@intCast(destination)].windows.items[0];
    try state.columns.items[@intCast(destination)].windows.ensureUnusedCapacity(allocator, 1);
    detach(state, location, allocator);
    const current_target = locate(state, target_handle) orelse unreachable;
    const target_column = &state.columns.items[current_target.column];
    target_column.windows.appendAssumeCapacity(focused);
    target_column.viewport_anchor = focused;
    target_column.reveal_focused = true;
    return true;
}

pub fn moveWithinColumn(state: *State, focused: types.Handle, delta: i32) bool {
    if (delta == 0) return false;
    const location = locate(state, focused) orelse return false;
    const windows = state.columns.items[location.column].windows.items;
    const destination = @as(i64, @intCast(location.row)) + @as(i64, delta);
    if (destination < 0 or destination >= windows.len) return false;
    std.mem.swap(types.Handle, &windows[location.row], &windows[@intCast(destination)]);
    state.columns.items[location.column].reveal_focused = true;
    return true;
}

/// Consume the first window from the column to the right into the bottom of
/// the focused window's column, matching the common scrolling-WM operation.
pub fn consumeFromRight(state: *State, allocator: std.mem.Allocator, focused: types.Handle) !bool {
    const location = locate(state, focused) orelse return false;
    if (location.column + 1 >= state.columns.items.len) return false;
    try state.columns.items[location.column].windows.ensureUnusedCapacity(allocator, 1);
    const consumed = state.columns.items[location.column + 1].windows.items[0];
    detach(state, .{ .column = location.column + 1, .row = 0 }, allocator);
    state.columns.items[location.column].windows.appendAssumeCapacity(consumed);
    state.columns.items[location.column].reveal_focused = true;
    return true;
}

/// Expel the focused member into a new single-window column immediately to the
/// right. A single-window column is already expelled and is left unchanged.
pub fn expelToRight(state: *State, allocator: std.mem.Allocator, focused: types.Handle) !bool {
    const location = locate(state, focused) orelse return false;
    if (state.columns.items[location.column].windows.items.len == 1) return false;
    var new_column = try singleWindowColumn(allocator, focused);
    errdefer new_column.deinit(allocator);
    try state.columns.ensureUnusedCapacity(allocator, 1);
    detach(state, location, allocator);
    state.columns.insert(allocator, location.column + 1, new_column) catch unreachable;
    state.columns.items[location.column + 1].viewport_anchor = focused;
    state.columns.items[location.column + 1].reveal_focused = true;
    return true;
}

pub fn drop(
    state: *State,
    allocator: std.mem.Allocator,
    dragged: types.Handle,
    target: types.Handle,
    zone: types.DropZone,
) !bool {
    if (dragged == target) return false;
    const dragged_location = locate(state, dragged) orelse return false;
    const target_location = locate(state, target) orelse return false;

    switch (zone) {
        .stack_before, .stack_after => {
            if (dragged_location.column == target_location.column) {
                if (zone == .stack_before and dragged_location.row + 1 == target_location.row) return false;
                if (zone == .stack_after and target_location.row + 1 == dragged_location.row) return false;
            }
            try state.columns.items[target_location.column].windows.ensureUnusedCapacity(allocator, 1);
            detach(state, dragged_location, allocator);
            const current_target = locate(state, target) orelse unreachable;
            const insert_at = current_target.row + @intFromBool(zone == .stack_after);
            state.columns.items[current_target.column].windows.insert(allocator, insert_at, dragged) catch unreachable;
            state.columns.items[current_target.column].reveal_focused = true;
        },
        .column_before, .column_after => {
            const source_is_single = state.columns.items[dragged_location.column].windows.items.len == 1;
            if (source_is_single) {
                if (zone == .column_before and dragged_location.column + 1 == target_location.column) return false;
                if (zone == .column_after and target_location.column + 1 == dragged_location.column) return false;
            }
            var new_column = try singleWindowColumn(allocator, dragged);
            errdefer new_column.deinit(allocator);
            if (source_is_single) {
                new_column.width_override = state.columns.items[dragged_location.column].width_override;
            }
            try state.columns.ensureUnusedCapacity(allocator, 1);
            detach(state, dragged_location, allocator);
            const current_target = locate(state, target) orelse unreachable;
            const insert_at = current_target.column + @intFromBool(zone == .column_after);
            state.columns.insert(allocator, insert_at, new_column) catch unreachable;
            state.columns.items[insert_at].viewport_anchor = dragged;
            state.columns.items[insert_at].reveal_focused = true;
        },
    }
    return true;
}

pub fn flattened(allocator: std.mem.Allocator, state: *const State) ![]types.Handle {
    const result = try allocator.alloc(types.Handle, windowCount(state));
    var write: usize = 0;
    for (state.columns.items) |column| {
        @memcpy(result[write..][0..column.windows.items.len], column.windows.items);
        write += column.windows.items.len;
    }
    return result;
}

pub fn containsHandle(state: *const State, handle: types.Handle) bool {
    return locate(state, handle) != null;
}

pub fn expandedOwner(state: *const State, handle: types.Handle) ?types.Handle {
    const location = locate(state, handle) orelse return null;
    return state.columns.items[location.column].expanded_owner;
}

pub fn columnMembers(state: *const State, handle: types.Handle) ?[]const types.Handle {
    const location = locate(state, handle) orelse return null;
    return state.columns.items[location.column].windows.items;
}

/// Wrap target for `focus_at_boundary = "cycle"`. Returns a window on the
/// opposite edge only when the focused member sits on the layout edge the
/// direction points past: horizontally the first/last column, vertically the
/// first/last member of its column. Null when a normal neighbor exists or
/// there is nothing to wrap onto. Horizontal wraps preserve the current row,
/// clamped into a shorter destination column.
pub fn wrappedNeighbor(state: *const State, focused: types.Handle, dx: i32, dy: i32) ?types.Handle {
    const location = locate(state, focused) orelse return null;
    if (dx != 0) {
        const count = state.columns.items.len;
        if (count < 2) return null;
        const target_column = if (dx < 0)
            (if (location.column == 0) count - 1 else return null)
        else
            (if (location.column == count - 1) 0 else return null);
        const members = state.columns.items[target_column].windows.items;
        if (members.len == 0) return null;
        return members[@min(location.row, members.len - 1)];
    }
    if (dy != 0) {
        const members = state.columns.items[location.column].windows.items;
        if (members.len < 2) return null;
        if (dy < 0) return if (location.row == 0) members[members.len - 1] else null;
        return if (location.row == members.len - 1) members[0] else null;
    }
    return null;
}

/// Resize a tiled scrolling member without removing it from the layout. Width
/// is shared by every member in the column; height belongs only to `handle`.
pub fn resize(
    state: *State,
    allocator: std.mem.Allocator,
    handle: types.Handle,
    update: types.ResizeUpdate,
) !bool {
    const location = locate(state, handle) orelse return false;
    const column = &state.columns.items[location.column];
    var changed = false;
    if (update.height) |height| {
        const requested_height = @max(1, height);
        if (state.height_overrides.get(handle) != requested_height) {
            try state.height_overrides.put(allocator, handle, requested_height);
            changed = true;
        }
    }
    if (update.width) |width| {
        const requested_width = @max(1, width);
        if (column.width_override != requested_width) {
            column.width_override = requested_width;
            changed = true;
        }
    }
    return changed;
}

/// Restore the configured column width and the selected member's default full
/// viewport height. Other members retain their independent height overrides.
pub fn resetSize(state: *State, handle: types.Handle) bool {
    const location = locate(state, handle) orelse return false;
    const column = &state.columns.items[location.column];
    const changed = column.width_override != null or state.height_overrides.contains(handle);
    column.width_override = null;
    _ = state.height_overrides.remove(handle);
    return changed;
}

fn sync(
    state: *State,
    allocator: std.mem.Allocator,
    windows: []const types.Window,
    focused: ?types.Handle,
    new_window_anchor: ?types.Handle,
    prefer_vertical: bool,
    position: types.NewWindowPosition,
) !?Location {
    var column_index: usize = 0;
    while (column_index < state.columns.items.len) {
        var column = &state.columns.items[column_index];
        var row: usize = 0;
        while (row < column.windows.items.len) {
            if (findWindow(windows, column.windows.items[row]) == null) {
                const removed_handle = column.windows.orderedRemove(row);
                if (column.viewport_anchor == removed_handle) column.viewport_anchor = null;
                _ = state.height_overrides.remove(removed_handle);
            } else {
                row += 1;
            }
        }
        if (column.windows.items.len == 0) {
            var removed = state.columns.orderedRemove(column_index);
            removed.deinit(allocator);
            if (position != .append) {
                if (column_index < state.focused_column) state.focused_column -= 1;
                if (column_index < state.viewport_column) state.viewport_column -= 1;
            }
        } else {
            column_index += 1;
        }
    }

    var target_column: ?usize = null;
    if (prefer_vertical and state.columns.items.len > 0) {
        target_column = if (focused) |handle|
            if (locate(state, handle)) |location| location.column else null
        else
            null;
        if (target_column == null) {
            target_column = if (state.last_focused) |handle|
                if (locate(state, handle)) |location| location.column else null
            else
                null;
        }
        if (target_column == null) target_column = state.columns.items.len - 1;
    }

    // Resolve once against surviving columns, before any arrival (including a
    // newly focused window) is inserted. Advance the insertion cursor so a batch
    // retains its input order instead of reversing after the anchor. Anchor
    // positions additionally resolve a row inside the anchor's column.
    var insert_at = state.columns.items.len;
    var insert_row: ?usize = null;
    if (position != .append) {
        const target = resolveInsertion(state, new_window_anchor, focused, position);
        insert_at = target.column;
        insert_row = target.row;
    }
    var added: ?Location = null;
    for (windows) |window| {
        if (locate(state, window.handle) != null) continue;
        // Rule-owned admission targets are resolved per arrival and override
        // both the global position and portrait stacking. They never disturb
        // an already-arranged window: only new handles reach this loop.
        if (window.scrolling_index) |requested| {
            const index = ruleIndexSlot(state, windows, requested);
            try insertColumn(state, allocator, window.handle, index);
            if (position != .append and index <= insert_at) insert_at += 1;
            if (target_column) |vertical| {
                if (index <= vertical) target_column = vertical + 1;
            } else if (prefer_vertical) target_column = index;
            added = .{ .column = index, .row = 0 };
            continue;
        }
        if (window.scrolling_position) |rule_position| {
            const target = resolveInsertion(state, new_window_anchor, focused, rule_position);
            if (target.row) |row| {
                const column = &state.columns.items[target.column];
                try column.windows.insert(allocator, row, window.handle);
                if (insert_row) |batch_row| {
                    if (target.column == insert_at and row <= batch_row) insert_row = batch_row + 1;
                }
                added = .{ .column = target.column, .row = row };
                continue;
            }
            try insertColumn(state, allocator, window.handle, target.column);
            if (position != .append and target.column <= insert_at) insert_at += 1;
            if (target_column) |vertical| {
                if (target.column <= vertical) target_column = vertical + 1;
            } else if (prefer_vertical) target_column = target.column;
            added = .{ .column = target.column, .row = 0 };
            continue;
        }
        if (prefer_vertical and target_column != null) {
            const column = &state.columns.items[target_column.?];
            try column.windows.append(allocator, window.handle);
            added = .{ .column = target_column.?, .row = column.windows.items.len - 1 };
            continue;
        }
        if (insert_row) |row| {
            const column = &state.columns.items[insert_at];
            try column.windows.insert(allocator, row, window.handle);
            added = .{ .column = insert_at, .row = row };
            insert_row = row + 1;
            continue;
        }
        const index = if (position != .append) insert_at else state.columns.items.len;
        try insertColumn(state, allocator, window.handle, index);
        if (position != .append) insert_at += 1;
        added = .{ .column = index, .row = 0 };
        if (prefer_vertical) target_column = index;
    }
    for (state.columns.items) |*column| {
        refreshExpandedOwner(column, windows);
        refreshWidthOwner(column, windows);
    }
    return added;
}

/// Insert a new single-window column, shifting the focused/viewport cursors
/// when the insertion lands at or before them. Appending at the end never
/// shifts an existing cursor.
fn insertColumn(state: *State, allocator: std.mem.Allocator, handle: types.Handle, index: usize) !void {
    var column = try singleWindowColumn(allocator, handle);
    const old_columns = state.columns.items.len;
    state.columns.insert(allocator, index, column) catch |err| {
        column.deinit(allocator);
        return err;
    };
    if (state.focused_column < old_columns and index <= state.focused_column) state.focused_column += 1;
    if (state.viewport_column < old_columns and index <= state.viewport_column) state.viewport_column += 1;
}

/// Resolve an anchor-relative insertion target against the current column
/// order. Without any anchor, fall back to the matching layout edge: left
/// prepends, right appends, and vertical positions join the last column (a
/// new column when the order is empty).
fn resolveInsertion(
    state: *const State,
    new_window_anchor: ?types.Handle,
    focused: ?types.Handle,
    position: types.NewWindowPosition,
) Insertion {
    var target: Insertion = .{ .column = state.columns.items.len, .row = null };
    const anchor = new_window_anchor orelse focused;
    const location = if (anchor) |handle| locate(state, handle) else null;
    const previous = if (state.last_local_focus) |handle| locate(state, handle) else null;
    if (location orelse previous) |anchor_location| {
        switch (position) {
            .right => target.column = anchor_location.column + 1,
            .left => target.column = anchor_location.column,
            .above => {
                target.column = anchor_location.column;
                target.row = anchor_location.row;
            },
            .below => {
                target.column = anchor_location.column;
                target.row = anchor_location.row + 1;
            },
            .append => {},
        }
    } else switch (position) {
        .left => target.column = 0,
        .above, .below => if (state.columns.items.len > 0) {
            target.column = state.columns.items.len - 1;
            target.row = if (position == .above) 0 else state.columns.items[target.column].windows.items.len;
        },
        .right, .append => {},
    }
    return target;
}

/// Smallest rule-owned column slot among a column's members, or null when no
/// member carries a rule index. Stacked members share one column, so the
/// column orders by its most demanding member.
fn columnRuleIndex(column: Column, windows: []const types.Window) ?u32 {
    var best: ?u32 = null;
    for (column.windows.items) |handle| {
        const window = findWindow(windows, handle) orelse continue;
        if (window.scrolling_index) |index| best = if (best) |current| @min(current, index) else index;
    }
    return best;
}

/// Clamp a rule's 1-based column slot to the current order, then keep the
/// configured order convergent regardless of admission sequence: insert before
/// columns already owned by a greater index, and after columns admitted with
/// the same index so equal slots retain arrival order.
fn ruleIndexSlot(state: *const State, windows: []const types.Window, requested: u32) usize {
    const slot_index = @max(1, requested);
    const count = state.columns.items.len;
    var slot = @min(slot_index - 1, count);
    while (slot > 0) {
        const key = columnRuleIndex(state.columns.items[slot - 1], windows) orelse break;
        if (key <= slot_index) break;
        slot -= 1;
    }
    while (slot < count) {
        const key = columnRuleIndex(state.columns.items[slot], windows) orelse break;
        if (key != slot_index) break;
        slot += 1;
    }
    return slot;
}

fn fractionalContentWidth(available: i32, fraction: f64, border: i32) i32 {
    const footprint = @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(available)) * fraction))));
    return contentLength(footprint, border);
}

fn refreshWidthOwner(column: *Column, windows: []const types.Window) void {
    if (column.width_owner) |owner| {
        if (findWindow(windows, owner)) |window| {
            if (window.scrolling_width != null and contains(column.windows.items, owner)) return;
        }
    }
    column.width_owner = null;
    for (column.windows.items) |handle| {
        if (findWindow(windows, handle).?.scrolling_width != null) {
            column.width_owner = handle;
            return;
        }
    }
}

fn refreshExpandedOwner(column: *Column, windows: []const types.Window) void {
    if (column.expanded_owner) |owner| {
        if (findWindow(windows, owner)) |window| {
            if (window.scrolling_full_width and contains(column.windows.items, owner)) return;
        }
    }
    column.expanded_owner = null;
    for (column.windows.items) |handle| {
        if (findWindow(windows, handle).?.scrolling_full_width) {
            column.expanded_owner = handle;
            return;
        }
    }
}

fn singleWindowColumn(allocator: std.mem.Allocator, handle: types.Handle) !Column {
    var column: Column = .{};
    try column.windows.append(allocator, handle);
    return column;
}

fn detach(state: *State, location: Location, allocator: std.mem.Allocator) void {
    const removed_handle = state.columns.items[location.column].windows.orderedRemove(location.row);
    if (state.columns.items[location.column].viewport_anchor == removed_handle) {
        state.columns.items[location.column].viewport_anchor = null;
    }
    if (state.columns.items[location.column].windows.items.len == 0) {
        var removed = state.columns.orderedRemove(location.column);
        removed.deinit(allocator);
    }
}

fn locate(state: *const State, handle: types.Handle) ?Location {
    for (state.columns.items, 0..) |column, column_index| {
        if (std.mem.indexOfScalar(types.Handle, column.windows.items, handle)) |row| {
            return .{ .column = column_index, .row = row };
        }
    }
    return null;
}

fn windowCount(state: *const State) usize {
    var count: usize = 0;
    for (state.columns.items) |column| count += column.windows.items.len;
    return count;
}

fn findWindow(windows: []const types.Window, handle: types.Handle) ?types.Window {
    for (windows) |window| if (window.handle == handle) return window;
    return null;
}

fn contains(handles: []const types.Handle, handle: types.Handle) bool {
    return std.mem.indexOfScalar(types.Handle, handles, handle) != null;
}

/// Unmodified members retain a full vertical viewport. Pointer-sized members
/// use their requested height, allowing a deliberately shortened stack to show
/// more than one member while preserving the existing default behavior.
fn splitColumnRows(
    allocator: std.mem.Allocator,
    state: *const State,
    handles: []const types.Handle,
    windows: []const types.Window,
    length: i32,
    gap: i32,
    border_width: i32,
) ![]math.AxisCell {
    if (handles.len == 0) return allocator.alloc(math.AxisCell, 0);
    const rows = try allocator.alloc(math.AxisCell, handles.len);
    errdefer allocator.free(rows);

    var cursor: i32 = 0;
    for (handles, rows) |handle, *row| {
        const window = findWindow(windows, handle).?;
        row.offset = cursor + border_width;
        row.size = if (state.height_overrides.get(handle)) |requested|
            clampRequestedSize(requested, window.min_height, window.max_height)
        else
            @max(contentLength(length, border_width), window.min_height);
        cursor += outerLength(row.size, border_width) + gap;
    }
    return rows;
}

fn contentLength(outer: i32, border_width: i32) i32 {
    return @max(1, outer -| (border_width *| 2));
}

fn outerLength(content: i32, border_width: i32) i32 {
    return content +| (border_width *| 2);
}

fn clampRequestedSize(requested: i32, minimum: i32, maximum: i32) i32 {
    const lower = @max(1, minimum);
    // Contradictory client hints are resolved in favor of the minimum, matching
    // the existing scrolling behavior for windows larger than their viewport.
    const upper = if (maximum > 0) @max(lower, maximum) else std.math.maxInt(i32);
    return std.math.clamp(requested, lower, upper);
}

fn centeredRowOffset(row: math.AxisCell, viewport_height: i32, maximum: i32, border_width: i32) i32 {
    const outer_size = outerLength(row.size, border_width);
    const outer_offset = row.offset - border_width;
    const requested = if (outer_size >= viewport_height)
        outer_offset
    else
        outer_offset + @divTrunc(outer_size, 2) - @divTrunc(viewport_height, 2);
    return std.math.clamp(requested, 0, maximum);
}

fn revealRow(row: math.AxisCell, current: i32, viewport_height: i32, maximum: i32, border_width: i32) i32 {
    const outer_size = outerLength(row.size, border_width);
    const outer_offset = row.offset - border_width;
    if (outer_size >= viewport_height) return std.math.clamp(outer_offset, 0, maximum);
    var requested = std.math.clamp(current, 0, maximum);
    if (outer_offset < requested) {
        requested = outer_offset;
    } else if (outer_offset + outer_size > requested + viewport_height) {
        requested = outer_offset + outer_size - viewport_height;
    }
    return std.math.clamp(requested, 0, maximum);
}

fn findPlacement(placements: []const types.Placement, handle: types.Handle) types.Placement {
    for (placements) |placement| if (placement.handle == handle) return placement;
    unreachable;
}

// Shared fixtures for the portrait placement tests below.
const portrait_area: types.Rect = .{ .x = 0, .y = 0, .width = 80, .height = 120 };
const square_area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
const landscape_area: types.Rect = .{ .x = 0, .y = 0, .width = 120, .height = 80 };
const test_gaps: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };

test "portrait preference stacks arrivals while default and non-portrait areas remain horizontal" {
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };

    var portrait: State = .{};
    defer portrait.deinit(std.testing.allocator);
    const portrait_placements = try arrange(std.testing.allocator, &portrait, portrait_area, &windows, null, test_gaps, .{
        .follow_new_windows = false,
        .prefer_vertical_on_portrait = true,
    });
    defer std.testing.allocator.free(portrait_placements);
    try std.testing.expectEqual(@as(usize, 1), portrait.columns.items.len);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, portrait.columns.items[0].windows.items);

    var disabled: State = .{};
    defer disabled.deinit(std.testing.allocator);
    const disabled_placements = try arrange(std.testing.allocator, &disabled, portrait_area, &windows, null, test_gaps, .{});
    defer std.testing.allocator.free(disabled_placements);
    try std.testing.expectEqual(@as(usize, 3), disabled.columns.items.len);

    var square: State = .{};
    defer square.deinit(std.testing.allocator);
    const square_placements = try arrange(std.testing.allocator, &square, square_area, &windows, null, test_gaps, .{ .prefer_vertical_on_portrait = true });
    defer std.testing.allocator.free(square_placements);
    try std.testing.expectEqual(@as(usize, 3), square.columns.items.len);

    var landscape: State = .{};
    defer landscape.deinit(std.testing.allocator);
    const landscape_placements = try arrange(std.testing.allocator, &landscape, landscape_area, &windows, null, test_gaps, .{ .prefer_vertical_on_portrait = true });
    defer std.testing.allocator.free(landscape_placements);
    try std.testing.expectEqual(@as(usize, 3), landscape.columns.items.len);
}

test "vertical scroll preference follows the effective portrait arrangement" {
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const scrolling_options: Options = .{ .prefer_vertical_on_portrait = true };

    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var placements = try arrange(std.testing.allocator, &state, portrait_area, &windows, null, test_gaps, scrolling_options);
    std.testing.allocator.free(placements);
    try std.testing.expect(prefersVerticalScroll(&state, 1));
    try std.testing.expect(!prefersVerticalScroll(&state, 99));

    // The same instance re-arranged into a landscape area becomes horizontal again.
    placements = try arrange(std.testing.allocator, &state, landscape_area, &windows, null, test_gaps, scrolling_options);
    std.testing.allocator.free(placements);
    try std.testing.expect(!prefersVerticalScroll(&state, 1));

    // The option off keeps landscape behavior even in portrait areas.
    placements = try arrange(std.testing.allocator, &state, portrait_area, &windows, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    try std.testing.expect(!prefersVerticalScroll(&state, 1));
}

test "portrait insertion selects current then previous then last column and preserves arrival order" {
    const initial_windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const scrolling_options: Options = .{ .follow_new_windows = false, .prefer_vertical_on_portrait = true };
    // A handle that is not mapped, exercising the focus fallback chain.
    const missing: ?types.Handle = 99;

    var current: State = .{};
    defer current.deinit(std.testing.allocator);
    const current_initial = try arrange(std.testing.allocator, &current, landscape_area, &initial_windows, 2, test_gaps, scrolling_options);
    std.testing.allocator.free(current_initial);
    const current_added = try arrange(std.testing.allocator, &current, portrait_area, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 },
    }, 1, test_gaps, scrolling_options);
    defer std.testing.allocator.free(current_added);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3, 4 }, current.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{2}, current.columns.items[1].windows.items);

    var previous: State = .{};
    defer previous.deinit(std.testing.allocator);
    const previous_initial = try arrange(std.testing.allocator, &previous, landscape_area, &initial_windows, 1, test_gaps, scrolling_options);
    std.testing.allocator.free(previous_initial);
    const previous_added = try arrange(std.testing.allocator, &previous, portrait_area, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 },
    }, missing, test_gaps, scrolling_options);
    defer std.testing.allocator.free(previous_added);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3 }, previous.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{2}, previous.columns.items[1].windows.items);

    var last: State = .{};
    defer last.deinit(std.testing.allocator);
    const last_initial = try arrange(std.testing.allocator, &last, landscape_area, &initial_windows, null, test_gaps, scrolling_options);
    std.testing.allocator.free(last_initial);
    const last_added = try arrange(std.testing.allocator, &last, portrait_area, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 },
    }, missing, test_gaps, scrolling_options);
    defer std.testing.allocator.free(last_added);
    try std.testing.expectEqualSlices(types.Handle, &.{1}, last.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 3 }, last.columns.items[1].windows.items);
}

test "portrait follow reveals the last appended member and can be disabled" {
    var following: State = .{};
    defer following.deinit(std.testing.allocator);
    const following_initial = try arrange(std.testing.allocator, &following, portrait_area, &.{.{ .handle = 1 }}, 1, test_gaps, .{ .prefer_vertical_on_portrait = true });
    std.testing.allocator.free(following_initial);
    const following_added = try arrange(std.testing.allocator, &following, portrait_area, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } }, 1, test_gaps, .{ .prefer_vertical_on_portrait = true });
    defer std.testing.allocator.free(following_added);
    try std.testing.expectEqual(@as(?types.Handle, 3), following.columns.items[0].viewport_anchor);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(following_added, 3).geometry.y);
    try std.testing.expect(findPlacement(following_added, 1).geometry.y < 0);

    var stationary: State = .{};
    defer stationary.deinit(std.testing.allocator);
    const stationary_initial = try arrange(std.testing.allocator, &stationary, portrait_area, &.{.{ .handle = 1 }}, 1, test_gaps, .{
        .follow_new_windows = false,
        .prefer_vertical_on_portrait = true,
    });
    std.testing.allocator.free(stationary_initial);
    const stationary_added = try arrange(std.testing.allocator, &stationary, portrait_area, &.{ .{ .handle = 1 }, .{ .handle = 2 } }, 1, test_gaps, .{
        .follow_new_windows = false,
        .prefer_vertical_on_portrait = true,
    });
    defer std.testing.allocator.free(stationary_added);
    try std.testing.expectEqual(@as(i32, 0), stationary.columns.items[0].viewport_y);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(stationary_added, 1).geometry.y);
    try std.testing.expectEqual(@as(i32, 120), findPlacement(stationary_added, 2).geometry.y);
}

test "portrait insertion respects explicit columns and removal membership" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const scrolling_options: Options = .{ .follow_new_windows = false, .prefer_vertical_on_portrait = true };
    const initial = try arrange(std.testing.allocator, &state, portrait_area, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } }, 1, test_gaps, scrolling_options);
    std.testing.allocator.free(initial);
    try std.testing.expect(try expelToRight(&state, std.testing.allocator, 2));
    try std.testing.expect(try moveToAdjacentColumn(&state, std.testing.allocator, 3, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{1}, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 3 }, state.columns.items[1].windows.items);

    const added = try arrange(std.testing.allocator, &state, portrait_area, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 } }, 3, test_gaps, scrolling_options);
    std.testing.allocator.free(added);
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 3, 4 }, state.columns.items[1].windows.items);

    const removed = try arrange(std.testing.allocator, &state, portrait_area, &.{ .{ .handle = 1 }, .{ .handle = 3 }, .{ .handle = 4 } }, 3, test_gaps, scrolling_options);
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 4 }, state.columns.items[1].windows.items);
    const projection = try flattened(std.testing.allocator, &state);
    defer std.testing.allocator.free(projection);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3, 4 }, projection);
}

test "scrolling centres focus and hides off-screen columns" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 },
    }, 3, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    defer std.testing.allocator.free(placements);
    try std.testing.expectEqual(@as(i32, 25), placements[2].geometry.x);
    try std.testing.expect(!placements[0].visible);
    try std.testing.expectEqual(types.Rect{ .x = 75, .y = 0, .width = 100, .height = 80 }, placements[0].clip.?);
    try std.testing.expect(placements[2].visible);
}

test "disabled focus centering keeps multiple narrow columns in the viewport" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: Options = .{
        .column_width = 0.5,
        .center_focused = false,
    };

    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, test_gaps, options);
    defer std.testing.allocator.free(initial);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(initial, 1).geometry.x);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(initial, 2).geometry.x);
    try std.testing.expect(findPlacement(initial, 1).visible);
    try std.testing.expect(findPlacement(initial, 2).visible);

    try std.testing.expect(scrollViewport(&state, 1));
    const middle = try arrange(std.testing.allocator, &state, area, &windows, 2, test_gaps, options);
    defer std.testing.allocator.free(middle);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(middle, 1).geometry.x);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(middle, 2).geometry.x);

    try std.testing.expect(scrollViewport(&state, 1));
    const advanced = try arrange(std.testing.allocator, &state, area, &windows, 3, test_gaps, options);
    defer std.testing.allocator.free(advanced);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(advanced, 2).geometry.x);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(advanced, 3).geometry.x);

    try std.testing.expect(scrollViewport(&state, -2));
    const returned = try arrange(std.testing.allocator, &state, area, &windows, 1, test_gaps, options);
    defer std.testing.allocator.free(returned);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(returned, 1).geometry.x);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(returned, 2).geometry.x);
}

test "disabling focus centering removes retained edge overscroll" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };

    const centered = try arrange(std.testing.allocator, &state, area, &windows, 1, test_gaps, .{ .column_width = 0.5 });
    defer std.testing.allocator.free(centered);
    try std.testing.expectEqual(@as(i32, 25), findPlacement(centered, 1).geometry.x);

    const uncentered = try arrange(std.testing.allocator, &state, area, &windows, 1, test_gaps, .{
        .column_width = 0.5,
        .center_focused = false,
    });
    defer std.testing.allocator.free(uncentered);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(uncentered, 1).geometry.x);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(uncentered, 2).geometry.x);
}

test "column members retain full viewport height" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(initial);

    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    const stacked = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(stacked);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 0, .width = 50, .height = 80 }, stacked[0].geometry);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 84, .width = 50, .height = 80 }, stacked[1].geometry);
    try std.testing.expectEqual(@as(i32, 84), state.columns.items[0].viewport_max_y);
    try std.testing.expectEqual(@as(usize, 2), state.columns.items.len);
    try std.testing.expect(scrollColumn(&state, 1, 1));
    try std.testing.expectEqual(@as(?types.Handle, 2), viewportFocusTarget(&state));

    const scrolled = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(scrolled);
    try std.testing.expectEqual(@as(i32, -84), findPlacement(scrolled, 1).geometry.y);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(scrolled, 2).geometry.y);
}

test "pointer resize changes a whole column width and one member height" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1, .min_width = 40, .max_width = 70, .min_height = 20, .max_height = 60 },
        .{ .handle = 2, .max_width = 65 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(initial);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expect(try resize(&state, std.testing.allocator, 1, .{ .width = 90 }));

    const width_only = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(width_only);
    try std.testing.expectEqual(@as(i32, 65), findPlacement(width_only, 1).geometry.width);
    try std.testing.expectEqual(@as(i32, 80), findPlacement(width_only, 1).geometry.height);
    try std.testing.expect(!state.height_overrides.contains(1));

    try std.testing.expect(try resize(&state, std.testing.allocator, 1, .{ .height = 10 }));

    const resized = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(resized);
    const first = findPlacement(resized, 1);
    const second = findPlacement(resized, 2);
    // The tightest column maximum applies to every member; the selected
    // member's independent height is clamped to its own minimum.
    try std.testing.expectEqual(@as(i32, 65), first.geometry.width);
    try std.testing.expectEqual(@as(i32, 65), second.geometry.width);
    try std.testing.expectEqual(@as(i32, 20), first.geometry.height);
    try std.testing.expectEqual(@as(i32, 80), second.geometry.height);
    try std.testing.expectEqual(@as(i32, 20), second.geometry.y);
    try std.testing.expect(!try resize(&state, std.testing.allocator, 99, .{ .width = 50 }));

    try std.testing.expect(resetSize(&state, 1));
    const reset = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(reset);
    try std.testing.expectEqual(@as(i32, 50), findPlacement(reset, 1).geometry.width);
    try std.testing.expectEqual(@as(i32, 80), findPlacement(reset, 1).geometry.height);
    try std.testing.expect(!resetSize(&state, 1));
}

test "minimum heights overflow and the focused column scrolls by member" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1, .min_height = 60 },
        .{ .handle = 2, .min_height = 60 },
        .{ .handle = 3 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(initial);

    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    const overflow = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(overflow);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 0, .width = 50, .height = 80 }, overflow[0].geometry);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 84, .width = 50, .height = 80 }, overflow[1].geometry);
    try std.testing.expectEqual(types.Rect{ .x = -25, .y = -84, .width = 100, .height = 80 }, overflow[1].clip.?);
    try std.testing.expectEqual(@as(i32, 84), state.columns.items[0].viewport_max_y);

    try std.testing.expect(scrollColumn(&state, 1, 1));
    const scrolled = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(scrolled);
    try std.testing.expectEqual(@as(i32, -84), scrolled[0].geometry.y);
    try std.testing.expectEqual(types.Rect{ .x = -25, .y = 84, .width = 100, .height = 80 }, scrolled[0].clip.?);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 0, .width = 50, .height = 80 }, scrolled[1].geometry);
    try std.testing.expect(!scrollColumn(&state, 1, 1));

    const after_removal = try arrange(std.testing.allocator, &state, area, &.{
        .{ .handle = 1, .min_height = 60 },
        .{ .handle = 3 },
    }, 1, options, .{});
    defer std.testing.allocator.free(after_removal);
    try std.testing.expectEqual(@as(i32, 0), state.columns.items[0].viewport_y);
    try std.testing.expectEqual(@as(i32, 0), state.columns.items[0].viewport_max_y);
    try std.testing.expectEqual(@as(?types.Handle, null), state.columns.items[0].viewport_anchor);
}

test "vertical viewport positions are independent per column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1, .min_height = 60 },
        .{ .handle = 2, .min_height = 60 },
        .{ .handle = 3, .min_height = 60 },
        .{ .handle = 4, .min_height = 60 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(initial);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 3));
    const stacked = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(stacked);

    try std.testing.expect(scrollColumn(&state, 1, 1));
    const scrolled = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    defer std.testing.allocator.free(scrolled);
    try std.testing.expectEqual(@as(i32, -80), findPlacement(scrolled, 1).geometry.y);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(scrolled, 2).geometry.y);
    try std.testing.expectEqual(@as(i32, 0), findPlacement(scrolled, 3).geometry.y);
    try std.testing.expectEqual(@as(i32, 80), findPlacement(scrolled, 4).geometry.y);
}

test "focus changes reveal vertically clipped members" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1, .min_height = 60 },
        .{ .handle = 2, .min_height = 60 },
        .{ .handle = 3 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(initial);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    const stacked = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    std.testing.allocator.free(stacked);

    const bottom = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(bottom);
    try std.testing.expectEqual(@as(i32, -80), findPlacement(bottom, 1).geometry.y);
    try std.testing.expectEqual(types.Rect{ .x = 25, .y = 0, .width = 50, .height = 80 }, findPlacement(bottom, 2).geometry);
}

test "consume and expel preserve exactly one membership per window" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);

    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.columns.items[0].windows.items);
    try std.testing.expect(try expelToRight(&state, std.testing.allocator, 2));
    try std.testing.expectEqual(@as(usize, 3), state.columns.items.len);
    const projection = try flattened(std.testing.allocator, &state);
    defer std.testing.allocator.free(projection);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, projection);

    const expelled = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 2, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    defer std.testing.allocator.free(expelled);
    try std.testing.expectEqual(@as(usize, 1), state.viewport_column);
    try std.testing.expectEqual(@as(i32, 25), expelled[1].geometry.x);
}

test "horizontal movement swaps a whole column and vertical movement reorders a member" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);

    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expect(moveWithinColumn(&state, 2, -1));
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 1 }, state.columns.items[0].windows.items);
    try std.testing.expect(moveColumn(&state, 2, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{3}, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 1 }, state.columns.items[1].windows.items);
}

test "boundary wrap cycles columns and column members only at the edges" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 3));
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 4 }, state.columns.items[1].windows.items);

    // Horizontal wrap preserves the row across equal-height columns.
    try std.testing.expectEqual(@as(?types.Handle, 4), wrappedNeighbor(&state, 2, -1, 0));
    try std.testing.expectEqual(@as(?types.Handle, 2), wrappedNeighbor(&state, 4, 1, 0));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 1, 1, 0));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 4, -1, 0));

    // Vertical wrap stays inside the focused column.
    try std.testing.expectEqual(@as(?types.Handle, 2), wrappedNeighbor(&state, 1, 0, -1));
    try std.testing.expectEqual(@as(?types.Handle, 1), wrappedNeighbor(&state, 2, 0, 1));
    try std.testing.expectEqual(@as(?types.Handle, 4), wrappedNeighbor(&state, 3, 0, -1));
    try std.testing.expectEqual(@as(?types.Handle, 3), wrappedNeighbor(&state, 4, 0, 1));

    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 99, 1, 0));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 1, 0, 0));
}

test "boundary wrap clamps the row into a shorter destination column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{3}, state.columns.items[1].windows.items);

    try std.testing.expectEqual(@as(?types.Handle, 3), wrappedNeighbor(&state, 2, -1, 0));
    try std.testing.expectEqual(@as(?types.Handle, 1), wrappedNeighbor(&state, 3, 1, 0));
    // A single-member column has no vertical wrap.
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 3, 0, 1));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 3, 0, -1));
}

test "boundary wrap ignores interior columns" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);

    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 2, 1, 0));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 2, -1, 0));
    try std.testing.expectEqual(@as(?types.Handle, 3), wrappedNeighbor(&state, 1, -1, 0));
    try std.testing.expectEqual(@as(?types.Handle, 1), wrappedNeighbor(&state, 3, 1, 0));
}

test "boundary wrap is a no-op horizontally with a single column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));

    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 1, -1, 0));
    try std.testing.expectEqual(@as(?types.Handle, null), wrappedNeighbor(&state, 2, 1, 0));
    try std.testing.expectEqual(@as(?types.Handle, 2), wrappedNeighbor(&state, 1, 0, -1));
}

test "horizontal window movement joins adjacent columns" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 2, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);

    try std.testing.expect(try moveToAdjacentColumn(&state, std.testing.allocator, 2, -1));
    try std.testing.expectEqual(@as(usize, 2), state.columns.items.len);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{3}, state.columns.items[1].windows.items);

    try std.testing.expect(try moveToAdjacentColumn(&state, std.testing.allocator, 2, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{1}, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 2 }, state.columns.items[1].windows.items);
    try std.testing.expectEqual(@as(?types.Handle, 2), state.columns.items[1].viewport_anchor);
    try std.testing.expect(try moveToAdjacentColumn(&state, std.testing.allocator, 2, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{1}, state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{3}, state.columns.items[1].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{2}, state.columns.items[2].windows.items);
    try std.testing.expect(!try moveToAdjacentColumn(&state, std.testing.allocator, 2, 1));
}

test "edge movement expels a stacked member in the requested direction" {
    var left_state: State = .{};
    defer left_state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const left_placements = try arrange(std.testing.allocator, &left_state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 2, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(left_placements);
    try std.testing.expect(try moveToAdjacentColumn(&left_state, std.testing.allocator, 2, -1));
    try std.testing.expect(try moveToAdjacentColumn(&left_state, std.testing.allocator, 2, -1));
    try std.testing.expectEqualSlices(types.Handle, &.{2}, left_state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{1}, left_state.columns.items[1].windows.items);
    try std.testing.expect(!try moveToAdjacentColumn(&left_state, std.testing.allocator, 2, -1));

    var right_state: State = .{};
    defer right_state.deinit(std.testing.allocator);
    const right_placements = try arrange(std.testing.allocator, &right_state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(right_placements);
    try std.testing.expect(try moveToAdjacentColumn(&right_state, std.testing.allocator, 1, 1));
    try std.testing.expect(try moveToAdjacentColumn(&right_state, std.testing.allocator, 1, 1));
    try std.testing.expectEqualSlices(types.Handle, &.{2}, right_state.columns.items[0].windows.items);
    try std.testing.expectEqualSlices(types.Handle, &.{1}, right_state.columns.items[1].windows.items);
    try std.testing.expect(!try moveToAdjacentColumn(&right_state, std.testing.allocator, 1, 1));
}

test "drop zones stack and detach windows" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);

    try std.testing.expect(try drop(&state, std.testing.allocator, 3, 1, .stack_after));
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3 }, state.columns.items[0].windows.items);
    try std.testing.expect(try drop(&state, std.testing.allocator, 3, 2, .column_before));
    const projection = try flattened(std.testing.allocator, &state);
    defer std.testing.allocator.free(projection);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3, 2 }, projection);
}

test "a full-width owner expands only its column and remains scrollable" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1 },
        .{ .handle = 2, .scrolling_full_width = true },
        .{ .handle = 3 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    const expanded = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqual(@as(i32, 50), expanded[0].geometry.width);
    try std.testing.expectEqual(types.Rect{ .x = 0, .y = 0, .width = 100, .height = 80 }, expanded[1].geometry);
    try std.testing.expectEqual(@as(i32, 50), expanded[2].geometry.width);

    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    const stacked = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(stacked);
    try std.testing.expectEqual(@as(i32, 100), stacked[0].geometry.width);
    try std.testing.expectEqual(@as(i32, 100), stacked[1].geometry.width);
    try std.testing.expectEqual(@as(i32, 50), stacked[2].geometry.width);

    try std.testing.expect(scrollViewport(&state, 1));
    try std.testing.expectEqual(@as(?types.Handle, 3), viewportFocusTarget(&state));
    const scrolled = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(scrolled);
    try std.testing.expectEqual(@as(i32, 25), scrolled[2].geometry.x);
}

test "peek offset exposes the trailing neighbour without persisting the viewport" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1 },
        .{ .handle = 2, .scrolling_full_width = true },
        .{ .handle = 3 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(initial);
    try std.testing.expectEqual(@as(i32, 50), state.viewport_x);
    try std.testing.expect(!findPlacement(initial, 1).visible);
    try std.testing.expect(!findPlacement(initial, 3).visible);

    // A rightward move nudges the window right (negative offset), exposing
    // the column it passed at the left edge.
    state.peek_offset = -32;
    const right = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(right);
    try std.testing.expectEqual(@as(i32, 50), state.viewport_x);
    try std.testing.expectEqual(@as(i32, 32), findPlacement(right, 2).geometry.x);
    try std.testing.expect(findPlacement(right, 1).visible);
    try std.testing.expectEqual(@as(i32, -18), findPlacement(right, 1).geometry.x);
    try std.testing.expect(!findPlacement(right, 3).visible);

    // A leftward move mirrors it at the right edge.
    state.peek_offset = 32;
    const left = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(left);
    try std.testing.expectEqual(@as(i32, -32), findPlacement(left, 2).geometry.x);
    try std.testing.expect(findPlacement(left, 3).visible);
    try std.testing.expectEqual(@as(i32, 68), findPlacement(left, 3).geometry.x);
    try std.testing.expect(!findPlacement(left, 1).visible);

    state.peek_offset = 0;
    const settled = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    defer std.testing.allocator.free(settled);
    try std.testing.expectEqual(findPlacement(initial, 2).geometry, findPlacement(settled, 2).geometry);
    try std.testing.expect(!findPlacement(settled, 1).visible);
    try std.testing.expect(!findPlacement(settled, 3).visible);
}

test "focus change recentres the containing column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const initial = try arrange(std.testing.allocator, &state, area, &windows, 1, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(initial);
    try std.testing.expect(scrollViewport(&state, 2));
    try std.testing.expectEqual(@as(?types.Handle, 3), viewportFocusTarget(&state));
    const focused = try arrange(std.testing.allocator, &state, area, &windows, 2, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    defer std.testing.allocator.free(focused);
    try std.testing.expectEqual(@as(i32, 25), focused[1].geometry.x);
}

test "scrolling reserves outward borders and preserves exact gaps" {
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };

    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = try arrange(
        std.testing.allocator,
        &state,
        area,
        &windows,
        1,
        .{
            .gaps_outer = 0,
            .gaps_inner = 6,
            .border = .{
                .width = 2,
                .focused = 0,
                .normal = 0,
                .urgent = 0,
            },
        },
        .{},
    );
    std.testing.allocator.free(initial);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));

    const placements = try arrange(std.testing.allocator, &state, area, &windows, 1, .{
        .gaps_outer = 0,
        .gaps_inner = 6,
        .border = .{
            .width = 2,
            .focused = 0,
            .normal = 0,
            .urgent = 0,
        },
    }, .{});
    defer std.testing.allocator.free(placements);

    const first = findPlacement(placements, 1);
    const second = findPlacement(placements, 2);
    const third = findPlacement(placements, 3);
    // The first member's outline spans exactly the 80-pixel viewport. The
    // second outline begins six clear pixels later, without changing that
    // viewport-sized scrolling stride into an oversized window.
    try std.testing.expectEqual(types.Rect{ .x = 27, .y = 2, .width = 46, .height = 76 }, first.geometry);
    try std.testing.expectEqual(types.Rect{ .x = 27, .y = 88, .width = 46, .height = 76 }, second.geometry);
    try std.testing.expectEqual(@as(i32, 86), state.columns.items[0].viewport_max_y);
    // Adjacent column outlines also retain the exact configured gap.
    try std.testing.expectEqual(@as(i32, 83), third.geometry.x);
    try std.testing.expectEqual(@as(i32, 46), third.geometry.width);
    try std.testing.expectEqual(@as(i32, 0), first.z_order);
    try std.testing.expectEqual(@as(i32, 0), second.z_order);
}

test "column pan clamps at both ends" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 },
    }, 2, .{ .gaps_outer = 0, .gaps_inner = 0 }, .{});
    std.testing.allocator.free(placements);
    try std.testing.expect(scrollViewport(&state, 99));
    try std.testing.expectEqual(@as(usize, 2), state.viewport_column);
    try std.testing.expect(!scrollViewport(&state, 1));
    try std.testing.expect(scrollViewport(&state, -99));
    try std.testing.expectEqual(@as(usize, 0), state.viewport_column);
}

fn expectColumnOrder(state: *const State, expected: []const types.Handle) !void {
    const order = try flattened(std.testing.allocator, state);
    defer std.testing.allocator.free(order);
    try std.testing.expectEqualSlices(types.Handle, expected, order);
}

test "right insertion preserves batch order with and without automatic focus" {
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const arrivals = initial ++ [_]types.Window{ .{ .handle = 4 }, .{ .handle = 5 } };
    for ([_]bool{ false, true }) |enabled| {
        for ([_]bool{ false, true }) |auto_focus| {
            for ([_]bool{ false, true }) |follow| {
                var state: State = .{};
                defer state.deinit(std.testing.allocator);
                const options: Options = .{ .new_window_position = if (enabled) .right else .append, .follow_new_windows = follow };
                var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
                std.testing.allocator.free(placements);
                // Focus moved to 2 in the same transaction that admitted the
                // batch: its runtime anchor must take priority over history 1.
                var runtime = test_gaps;
                runtime.new_window_anchor = 2;
                placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, if (auto_focus) 5 else 2, runtime, options);
                defer std.testing.allocator.free(placements);
                try expectColumnOrder(&state, if (enabled) &.{ 1, 2, 4, 5, 3 } else &.{ 1, 2, 3, 4, 5 });
                try std.testing.expectEqual(@as(?types.Handle, if (auto_focus) 5 else 2), state.last_focused);
                try std.testing.expectEqual(@as(types.Handle, if (auto_focus) 5 else 2), state.columns.items[state.viewport_column].windows.items[0]);
            }
        }
    }
}

test "right insertion uses current local focus then retained local history then the end" {
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const arrivals = initial ++ [_]types.Window{.{ .handle = 4 }};
    const options: Options = .{ .new_window_position = .right };
    const cases = [_]struct { previous: ?types.Handle, current: ?types.Handle, expected: []const types.Handle }{
        .{ .previous = 1, .current = 2, .expected = &.{ 1, 2, 4, 3 } },
        .{ .previous = 1, .current = 4, .expected = &.{ 1, 4, 2, 3 } },
        .{ .previous = 2, .current = 99, .expected = &.{ 1, 2, 4, 3 } },
        .{ .previous = 3, .current = 3, .expected = &.{ 1, 2, 3, 4 } },
        .{ .previous = null, .current = null, .expected = &.{ 1, 2, 3, 4 } },
    };
    for (cases) |case| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, case.previous, test_gaps, options);
        std.testing.allocator.free(placements);
        // A different instance owns focus for an intervening arrange.
        placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 99, test_gaps, options);
        std.testing.allocator.free(placements);
        placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, case.current, test_gaps, options);
        defer std.testing.allocator.free(placements);
        try expectColumnOrder(&state, case.expected);
    }
}

test "right insertion follows actual arrival despite simultaneous removal and falls back after anchor removal" {
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    for ([_]bool{ false, true }) |follow| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        const options: Options = .{ .new_window_position = .right, .follow_new_windows = follow };
        var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 2, test_gaps, options);
        std.testing.allocator.free(placements);
        placements = try arrange(std.testing.allocator, &state, landscape_area, &.{ .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 } }, null, test_gaps, options);
        std.testing.allocator.free(placements);
        try expectColumnOrder(&state, &.{ 2, 4, 3 });
        try std.testing.expectEqual(@as(types.Handle, if (follow) 4 else 2), state.columns.items[state.viewport_column].windows.items[0]);
        // The remembered anchor 2 disappears. Append after the last survivor.
        placements = try arrange(std.testing.allocator, &state, landscape_area, &.{ .{ .handle = 3 }, .{ .handle = 4 }, .{ .handle = 5 } }, null, test_gaps, options);
        std.testing.allocator.free(placements);
        try expectColumnOrder(&state, &.{ 4, 3, 5 });
    }
}

test "right insertion overrides portrait stacking and reload does not regroup existing columns" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    var options: Options = .{ .prefer_vertical_on_portrait = true };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
    std.testing.allocator.free(placements);
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    state.columns.items[0].width_override = 37;
    try state.height_overrides.put(std.testing.allocator, 2, 45);
    options.new_window_position = .right;
    placements = try arrange(std.testing.allocator, &state, portrait_area, &initial, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    try std.testing.expectEqual(@as(usize, 2), state.columns.items.len);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.columns.items[0].windows.items);
    const arrivals = initial ++ [_]types.Window{.{ .handle = 4 }};
    placements = try arrange(std.testing.allocator, &state, portrait_area, &arrivals, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2, 4, 3 });
    try std.testing.expectEqual(@as(usize, 3), state.columns.items.len);
    try std.testing.expectEqual(@as(?i32, 37), state.columns.items[0].width_override);
    try std.testing.expectEqual(@as(?i32, 45), state.height_overrides.get(2));
    try std.testing.expect(!prefersVerticalScroll(&state, 2));
    options.new_window_position = .append;
    placements = try arrange(std.testing.allocator, &state, portrait_area, &arrivals, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2, 4, 3 });
    placements = try arrange(std.testing.allocator, &state, portrait_area, &(arrivals ++ [_]types.Window{.{ .handle = 5 }}), 2, test_gaps, options);
    std.testing.allocator.free(placements);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 5 }, state.columns.items[0].windows.items);
    try std.testing.expect(prefersVerticalScroll(&state, 2));
}

test "right insertion preserves a manually selected viewport column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const options: Options = .{ .new_window_position = .right, .follow_new_windows = false };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
    std.testing.allocator.free(placements);
    state.viewport_column = 2;
    placements = try arrange(std.testing.allocator, &state, landscape_area, &(initial ++ [_]types.Window{.{ .handle = 4 }}), 1, test_gaps, options);
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 4, 2, 3 });
    try std.testing.expectEqual(@as(usize, 3), state.viewport_column);
    try std.testing.expectEqual(@as(usize, 0), state.focused_column);
}

test "left insertion mirrors right insertion and preserves batch order" {
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const arrivals = initial ++ [_]types.Window{ .{ .handle = 4 }, .{ .handle = 5 } };
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const options: Options = .{ .new_window_position = .left };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
    std.testing.allocator.free(placements);
    // The runtime anchor takes priority over the focused window, matching the
    // right-insertion contract; the batch keeps its input order left to right.
    var runtime = test_gaps;
    runtime.new_window_anchor = 2;
    placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, 2, runtime, options);
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 4, 5, 2, 3 });
}

test "above and below insertion join the focused column stack in batch order" {
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const arrivals = initial ++ [_]types.Window{ .{ .handle = 4 }, .{ .handle = 5 } };
    for ([_]types.NewWindowPosition{ .above, .below }) |position| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        const options: Options = .{ .new_window_position = position };
        var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 2, test_gaps, options);
        std.testing.allocator.free(placements);
        placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, 2, test_gaps, options);
        defer std.testing.allocator.free(placements);
        try expectColumnOrder(&state, if (position == .above) &.{ 1, 4, 5, 2, 3 } else &.{ 1, 2, 4, 5, 3 });
        try std.testing.expectEqual(@as(usize, 3), state.columns.items.len);
        // A vertical arrival pans its column to the newest member.
        try std.testing.expectEqual(@as(?types.Handle, 5), state.columns.items[1].viewport_anchor);
    }
}

test "rule column indices converge regardless of admission order" {
    const orders = [_][]const types.Handle{ &.{ 1, 2, 3 }, &.{ 3, 2, 1 }, &.{ 2, 3, 1 }, &.{ 3, 1, 2 }, &.{ 2, 1, 3 } };
    for (orders) |order| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        var admitted: std.ArrayListUnmanaged(types.Window) = .empty;
        defer admitted.deinit(std.testing.allocator);
        for (order) |handle| {
            try admitted.append(std.testing.allocator, .{ .handle = handle, .scrolling_index = @intCast(handle) });
            const placements = try arrange(std.testing.allocator, &state, landscape_area, admitted.items, null, test_gaps, .{});
            std.testing.allocator.free(placements);
        }
        try expectColumnOrder(&state, &.{ 1, 2, 3 });
    }
}

test "rule column indices clamp to the order and respect unruled columns" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    const arrivals = initial ++ [_]types.Window{
        .{ .handle = 3, .scrolling_index = 1 },
        .{ .handle = 4, .scrolling_index = 99 },
    };
    placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, null, test_gaps, .{});
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 3, 1, 2, 4 });
}

test "equal rule column indices keep arrival order across batches" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{.{ .handle = 1 }};
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    const second = initial ++ [_]types.Window{.{ .handle = 2, .scrolling_index = 2 }};
    placements = try arrange(std.testing.allocator, &state, landscape_area, &second, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    const third = second ++ [_]types.Window{.{ .handle = 3, .scrolling_index = 2 }};
    placements = try arrange(std.testing.allocator, &state, landscape_area, &third, null, test_gaps, .{});
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2, 3 });
}

test "rule insertion position overrides the global option and portrait stacking" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    var options: Options = .{ .new_window_position = .right, .prefer_vertical_on_portrait = true };
    var placements = try arrange(std.testing.allocator, &state, portrait_area, &initial, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    const arrivals = initial ++ [_]types.Window{.{ .handle = 4, .scrolling_position = .left }};
    placements = try arrange(std.testing.allocator, &state, portrait_area, &arrivals, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    // The global option would append to the right of anchor 2; the rule wins.
    try expectColumnOrder(&state, &.{ 1, 4, 2, 3 });
    options.new_window_position = .append;
    const more = arrivals ++ [_]types.Window{.{ .handle = 5, .scrolling_index = 1 }};
    placements = try arrange(std.testing.allocator, &state, portrait_area, &more, 2, test_gaps, options);
    std.testing.allocator.free(placements);
    // Portrait stacking is active, but the explicit index still owns a column.
    try expectColumnOrder(&state, &.{ 5, 1, 4, 2, 3 });
    const stacked = more ++ [_]types.Window{.{ .handle = 6 }};
    placements = try arrange(std.testing.allocator, &state, portrait_area, &stacked, 2, test_gaps, options);
    defer std.testing.allocator.free(placements);
    // Unruled arrivals keep stacking into the focused column.
    try std.testing.expectEqualSlices(types.Handle, &.{ 2, 6 }, state.columns.items[3].windows.items);
}

test "rule vertical positions join the anchor column and pan to the arrival" {
    for ([_]types.NewWindowPosition{ .above, .below }) |position| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
        var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 2, test_gaps, .{});
        std.testing.allocator.free(placements);
        const arrivals = initial ++ [_]types.Window{.{ .handle = 4, .scrolling_position = position }};
        placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, 2, test_gaps, .{});
        defer std.testing.allocator.free(placements);
        try expectColumnOrder(&state, if (position == .above) &.{ 1, 4, 2, 3 } else &.{ 1, 2, 4, 3 });
        try std.testing.expectEqual(@as(usize, 3), state.columns.items.len);
        try std.testing.expectEqual(@as(?types.Handle, 4), state.columns.items[1].viewport_anchor);
    }
}

test "ruled arrivals interleave without reversing the unruled batch cursor" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const options: Options = .{ .new_window_position = .right };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
    std.testing.allocator.free(placements);
    var runtime = test_gaps;
    runtime.new_window_anchor = 1;
    const arrivals = initial ++ [_]types.Window{
        .{ .handle = 4 },
        .{ .handle = 5, .scrolling_index = 1 },
        .{ .handle = 6 },
    };
    placements = try arrange(std.testing.allocator, &state, landscape_area, &arrivals, 1, runtime, options);
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 5, 1, 4, 6, 2, 3 });
}

test "rule indices never reorder arranged windows and reapply on readmission" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var windows = [_]types.Window{
        .{ .handle = 1, .scrolling_index = 1 },
        .{ .handle = 2, .scrolling_index = 2 },
    };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &windows, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2 });
    // A reload editing the rule fields must not re-sort the settled strip.
    windows[0].scrolling_index = 9;
    windows[1].scrolling_index = 1;
    placements = try arrange(std.testing.allocator, &state, landscape_area, &windows, null, test_gaps, .{});
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2 });
    // Leaving the order and returning is a fresh admission: the rule applies.
    placements = try arrange(std.testing.allocator, &state, landscape_area, windows[1..], null, test_gaps, .{});
    std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{2});
    windows[0].scrolling_index = 1;
    windows[1].scrolling_index = 2;
    placements = try arrange(std.testing.allocator, &state, landscape_area, &windows, null, test_gaps, .{});
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 2 });
}

test "left insertion preserves and shifts a manually selected viewport column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const options: Options = .{ .new_window_position = .left, .follow_new_windows = false };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, 1, test_gaps, options);
    std.testing.allocator.free(placements);
    state.viewport_column = 2;
    // Anchor 1 inserts at column 0, so the manual viewport shifts right.
    placements = try arrange(std.testing.allocator, &state, landscape_area, &(initial ++ [_]types.Window{.{ .handle = 4 }}), 1, test_gaps, options);
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 4, 1, 2, 3 });
    try std.testing.expectEqual(@as(usize, 3), state.viewport_column);
}

test "vertical insertion without an anchor falls back to the last column" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const initial = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const options: Options = .{ .new_window_position = .above, .prefer_vertical_on_portrait = true };
    var placements = try arrange(std.testing.allocator, &state, landscape_area, &initial, null, test_gaps, options);
    std.testing.allocator.free(placements);
    // No focus and no local history: the arrival joins the top of the last
    // column instead of creating one.
    placements = try arrange(std.testing.allocator, &state, landscape_area, &(initial ++ [_]types.Window{.{ .handle = 3 }}), null, test_gaps, options);
    defer std.testing.allocator.free(placements);
    try expectColumnOrder(&state, &.{ 1, 3, 2 });
    try std.testing.expectEqual(@as(usize, 2), state.columns.items.len);
}

test "fractional columns use local footprints and recompute without changing height" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const windows = [_]types.Window{
        .{ .handle = 1, .scrolling_width = 0.25 },
        .{ .handle = 2, .scrolling_width = 0.65 },
        .{ .handle = 3, .scrolling_width = 1 },
        .{ .handle = 4 },
    };
    const options: types.Options = .{
        .gaps_outer = 10,
        .gaps_inner = 6,
        .border = .{ .width = 2, .focused = 0, .normal = 0, .urgent = 0 },
    };
    for ([_]i32{ 420, 820 }) |area_width| {
        const placements = try arrange(std.testing.allocator, &state, .{ .x = 20, .y = 30, .width = area_width, .height = 220 }, &windows, 2, options, .{});
        defer std.testing.allocator.free(placements);
        const available = area_width - 20;
        for ([_]i32{ 25, 65, 100, 50 }, placements) |percent, placement| {
            try std.testing.expectEqual(@divTrunc(available * percent, 100) - 4, placement.geometry.width);
            try std.testing.expectEqual(@as(i32, 196), placement.geometry.height);
        }
        for (placements[0..3], placements[1..]) |first, second| {
            try std.testing.expectEqual(@as(i32, 6), second.geometry.x - first.geometry.x - first.geometry.width - 4);
        }
    }
    const tiny = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 2, .height = 2 }, &windows, 1, options, .{});
    defer std.testing.allocator.free(tiny);
    for (tiny) |placement| try std.testing.expect(placement.geometry.width >= 1 and placement.geometry.height >= 1);
}

test "fractional width respects full preset and pixel precedence and client constraints" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var windows = [_]types.Window{.{ .handle = 1, .scrolling_width = 0.65, .min_width = 70, .max_width = 80 }};
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    var result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 70), result[0].geometry.width);
    std.testing.allocator.free(result);
    try std.testing.expect(try resize(&state, std.testing.allocator, 1, .{ .height = 30 }));
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 70), result[0].geometry.width);
    try std.testing.expectEqual(@as(i32, 30), result[0].geometry.height);
    std.testing.allocator.free(result);
    try std.testing.expect(try resize(&state, std.testing.allocator, 1, .{ .width = 95 }));
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 80), result[0].geometry.width);
    std.testing.allocator.free(result);
    windows[0].scrolling_full_width = true;
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 100), result[0].geometry.width);
    std.testing.allocator.free(result);
    windows[0].scrolling_full_width = false;
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 80), result[0].geometry.width);
    std.testing.allocator.free(result);
    try std.testing.expect(resetSize(&state, 1));
    // The compositor releases the rule on a manual reset; layout alone only
    // clears the pixel override, revealing a still-active fraction.
    windows[0].min_width = 0;
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 65), result[0].geometry.width);
    std.testing.allocator.free(result);
}

test "fraction owner survives stack focus reorder and merges and follows expelled members" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var windows = [_]types.Window{
        .{ .handle = 1, .scrolling_width = 0.65 },
        .{ .handle = 2, .scrolling_width = 0.25 },
        .{ .handle = 3, .scrolling_width = 1 },
    };
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 0 };
    std.testing.allocator.free(try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{}));
    try std.testing.expect(try consumeFromRight(&state, std.testing.allocator, 1));
    try std.testing.expect(moveWithinColumn(&state, 2, -1));
    var result = try arrange(std.testing.allocator, &state, area, &windows, 2, options, .{});
    try std.testing.expectEqual(@as(i32, 65), findPlacement(result, 2).geometry.width);
    std.testing.allocator.free(result);
    try std.testing.expect(try drop(&state, std.testing.allocator, 3, 2, .stack_before));
    result = try arrange(std.testing.allocator, &state, area, &windows, 3, options, .{});
    for (result) |placement| try std.testing.expectEqual(@as(i32, 65), placement.geometry.width);
    std.testing.allocator.free(result);
    try std.testing.expect(try expelToRight(&state, std.testing.allocator, 1));
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    try std.testing.expectEqual(@as(i32, 65), findPlacement(result, 1).geometry.width);
    try std.testing.expectEqual(@as(i32, 100), findPlacement(result, 2).geometry.width);
    std.testing.allocator.free(result);
    try std.testing.expect(try moveToAdjacentColumn(&state, std.testing.allocator, 1, -1));
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    for (result) |placement| try std.testing.expectEqual(@as(i32, 100), placement.geometry.width);
    std.testing.allocator.free(result);
    // Removing the owner's field selects the next eligible row, not focus.
    windows[2].scrolling_width = null;
    result = try arrange(std.testing.allocator, &state, area, &windows, 1, options, .{});
    for (result) |placement| try std.testing.expectEqual(@as(i32, 25), placement.geometry.width);
    std.testing.allocator.free(result);
    // Removing that member also repairs the owner before arranging.
    const remaining = [_]types.Window{ windows[0], windows[2] };
    result = try arrange(std.testing.allocator, &state, area, &remaining, 3, options, .{});
    for (result) |placement| try std.testing.expectEqual(@as(i32, 65), placement.geometry.width);
    std.testing.allocator.free(result);
}

test "scrolling arrange releases allocations on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var state: State = .{};
            defer state.deinit(allocator);
            const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
            const placements = try arrange(allocator, &state, .{ .x = 0, .y = 0, .width = 1200, .height = 800 }, &windows, 2, .{}, .{});
            defer allocator.free(placements);
            try std.testing.expectEqual(windows.len, placements.len);
        }
    }.run, .{});
}
