// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const types = @import("types.zig");

pub const State = struct {
    items: std.ArrayListUnmanaged(types.Handle) = .empty,

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        state.items.deinit(allocator);
    }

    pub fn sync(state: *State, allocator: std.mem.Allocator, windows: []const types.Window) !void {
        return state.syncWithRetained(allocator, windows, &.{});
    }

    /// Like `sync`, but keeps existing entries for retained handles even while
    /// they are absent from `windows`. Retained handles that were not already
    /// members are not admitted; they must return through `windows`.
    pub fn syncWithRetained(
        state: *State,
        allocator: std.mem.Allocator,
        windows: []const types.Window,
        retained: []const types.Handle,
    ) !void {
        var write: usize = 0;
        for (state.items.items) |handle| {
            if (containsWindow(windows, handle) or std.mem.indexOfScalar(types.Handle, retained, handle) != null) {
                state.items.items[write] = handle;
                write += 1;
            }
        }
        state.items.shrinkRetainingCapacity(write);
        for (windows) |window| {
            if (std.mem.indexOfScalar(types.Handle, state.items.items, window.handle) == null) {
                try state.items.append(allocator, window.handle);
            }
        }
    }

    pub fn swap(state: *State, a: types.Handle, b: types.Handle) bool {
        if (a == b) return false;
        const ia = std.mem.indexOfScalar(types.Handle, state.items.items, a) orelse return false;
        const ib = std.mem.indexOfScalar(types.Handle, state.items.items, b) orelse return false;
        std.mem.swap(types.Handle, &state.items.items[ia], &state.items.items[ib]);
        return true;
    }

    /// Reorder the handles already tracked by this layout to match a
    /// column-major projection. Partially initialized dormant layouts are left
    /// alone until their next normal sync.
    pub fn reorder(state: *State, preferred: []const types.Handle) void {
        if (state.items.items.len != preferred.len or preferred.len < 2) return;
        for (preferred) |handle| {
            if (std.mem.indexOfScalar(types.Handle, state.items.items, handle) == null) return;
        }
        @memcpy(state.items.items, preferred);
    }
};

fn containsWindow(windows: []const types.Window, handle: types.Handle) bool {
    for (windows) |window| if (window.handle == handle) return true;
    return false;
}

test "sync retains live order, drops stale, and appends new handles" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    try state.sync(std.testing.allocator, &.{ .{ .handle = 1 }, .{ .handle = 2 } });
    try state.sync(std.testing.allocator, &.{ .{ .handle = 3 }, .{ .handle = 1 } });
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3 }, state.items.items);
}

test "sync with retained keeps suspended members and drops absent handles" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    try state.syncWithRetained(std.testing.allocator, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } }, &.{});
    try state.syncWithRetained(std.testing.allocator, &.{ .{ .handle = 1 }, .{ .handle = 3 } }, &.{2});
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, state.items.items);
    // Dropping retention allows the suspended member to leave.
    try state.syncWithRetained(std.testing.allocator, &.{ .{ .handle = 1 }, .{ .handle = 3 } }, &.{});
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3 }, state.items.items);
    // A retained handle that was never a member is not admitted.
    try state.syncWithRetained(std.testing.allocator, &.{.{ .handle = 1 }}, &.{4});
    try std.testing.expectEqualSlices(types.Handle, &.{1}, state.items.items);
}

test "reorder follows a preferred projection" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    try state.sync(std.testing.allocator, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } });
    state.reorder(&.{ 3, 1, 2 });
    try std.testing.expectEqualSlices(types.Handle, &.{ 3, 1, 2 }, state.items.items);
}
