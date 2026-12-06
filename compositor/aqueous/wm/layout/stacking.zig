// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const types = @import("types.zig");

// Layout engines use the small z-order range around zero for local semantics.
// Policy overlays live in disjoint bands so engine focus cannot overtake a
// floating or fullscreen window.
pub const maximized_band: i32 = 100;
pub const floating_band: i32 = 200;
pub const transient_band: i32 = 300;
pub const below_band: i32 = -200;
pub const above_band: i32 = 350;
pub const fullscreen_band: i32 = 400;

pub fn floatingZ(parent_depth: u32) i32 {
    if (parent_depth == 0) return floating_band;
    return transient_band + @as(i32, @intCast(@min(parent_depth, 99)));
}

/// Resolve a window's compositor-wide layer after its layout has supplied a
/// local z-order. Transient depth is a constraint within the selected layer,
/// not a global band that can overtake an unrelated always-above window.
pub fn layeredZ(local_z: i32, layer: types.StackLayer, parent_depth: u32) i32 {
    const depth: i32 = @intCast(@min(parent_depth, 49));
    return switch (layer) {
        .below => below_band + depth,
        .normal => if (parent_depth == 0) local_z else transient_band + depth,
        .above => above_band + depth,
    };
}

pub fn lessThan(_: void, left: types.Placement, right: types.Placement) bool {
    if (left.z_order != right.z_order) return left.z_order < right.z_order;
    if (left.stack_order != right.stack_order) return left.stack_order < right.stack_order;
    return left.handle < right.handle;
}

/// Count the declared transient-parent chain. A missing parent still gives the
/// child transient priority, while the window-count bound makes malformed
/// parent cycles harmless.
pub fn transientDepth(windows: []const types.Window, window: types.Window) u32 {
    var parent = window.parent;
    var depth: u32 = 0;
    var remaining = windows.len;
    while (parent != null and remaining > 0) : (remaining -= 1) {
        depth += 1;
        const ancestor = findWindow(windows, parent.?) orelse break;
        parent = ancestor.parent;
    }
    return depth;
}

fn findWindow(windows: []const types.Window, handle: types.Handle) ?types.Window {
    for (windows) |window| if (window.handle == handle) return window;
    return null;
}

fn findPlacement(placements: []const types.Placement, handle: types.Handle) ?types.Placement {
    for (placements) |placement| if (placement.handle == handle) return placement;
    return null;
}

/// Walk the declared transient-parent chain to its root ancestor. Returns null
/// for a parentless window, a missing ancestor, or a malformed cycle; the
/// window-count bound keeps cycles harmless.
pub fn transientRoot(windows: []const types.Window, window: types.Window) ?types.Handle {
    var parent = window.parent orelse return null;
    var remaining = windows.len;
    while (remaining > 0) : (remaining -= 1) {
        const ancestor = findWindow(windows, parent) orelse return null;
        parent = ancestor.parent orelse return ancestor.handle;
    }
    return null;
}

/// A transient joins its immediate parent's stacking group when the chain root
/// is fullscreen or renders in the floating band. The immediate parent and the
/// root must both be visible so the group stays contiguous. Tiled,
/// maximized-on-tiled, minimized, invisible, absent, or cyclic roots keep the
/// global transient band instead: a tiled parent's dialog must still float above
/// unrelated peers.
fn groupParent(windows: []const types.Window, placements: []const types.Placement, handle: types.Handle) ?types.Handle {
    const window = findWindow(windows, handle) orelse return null;
    const parent = window.parent orelse return null;
    if (parent == handle) return null;
    const parent_placement = findPlacement(placements, parent) orelse return null;
    if (!parent_placement.visible) return null;
    const root = transientRoot(windows, window) orelse return null;
    const root_window = findWindow(windows, root) orelse return null;
    const root_placement = findPlacement(placements, root) orelse return null;
    if (!root_placement.visible) return null;
    // Fullscreen roots group by window state (as before); floating roots group by
    // their render band so a raised unrelated peer can overtake the whole group.
    if (root_window.fullscreen or root_placement.z_order == floating_band) return parent;
    return null;
}

/// The chain root a focused transient should raise so its whole group lifts
/// above unrelated peers. Null when the window is not part of a floating or
/// fullscreen stacking group (parentless, tiled root, cycle, or missing parent).
pub fn raisedGroupRoot(windows: []const types.Window, placements: []const types.Placement, handle: types.Handle) ?types.Handle {
    if (groupParent(windows, placements, handle) == null) return null;
    const window = findWindow(windows, handle) orelse return null;
    return transientRoot(windows, window);
}

/// Keep transient chains contiguous at their chain root's stacking position so
/// raising an unrelated window above the root also lifts it above the root's
/// dialogs. Fullscreen and floating roots group their transients; tiled,
/// minimized, invisible, absent, or cyclic roots retain the global transient band
/// (grouping those at a tiled parent's rank would bury them under floating peers).
/// This also prevents a dialog from jumping above unrelated fullscreen groups.
/// Iterate breadth-first without recursion; malformed cycles retain their
/// original order and cannot exhaust the compositor's stack.
pub fn orderTransients(allocator: std.mem.Allocator, windows: []const types.Window, placements: []types.Placement) !void {
    const has_transient = for (windows) |window| {
        if (window.parent != null) break true;
    } else false;
    if (!has_transient) return;
    var ordered: std.ArrayListUnmanaged(types.Placement) = .empty;
    defer ordered.deinit(allocator);
    try ordered.ensureTotalCapacity(allocator, placements.len);
    for (placements) |root| {
        if (groupParent(windows, placements, root.handle) != null) continue;
        var next = ordered.items.len;
        ordered.appendAssumeCapacity(root);
        while (next < ordered.items.len) : (next += 1) {
            const parent = ordered.items[next].handle;
            for (placements) |child| {
                if (groupParent(windows, placements, child.handle) == parent) {
                    ordered.appendAssumeCapacity(child);
                }
            }
        }
    }
    // A cycle has no root. Each node has at most one parent, so it cannot also
    // have been reached from a valid root above.
    for (placements) |placement| {
        var found = false;
        for (ordered.items) |item| if (item.handle == placement.handle) {
            found = true;
            break;
        };
        if (!found) ordered.appendAssumeCapacity(placement);
    }
    @memcpy(placements, ordered.items);
}

test "dialogs stay above their own fullscreen group without overtaking another" {
    const windows = [_]types.Window{
        .{ .handle = 1, .fullscreen = true },
        .{ .handle = 2, .parent = 1, .dialog = true },
        .{ .handle = 3, .parent = 2, .dialog = true },
        .{ .handle = 4, .fullscreen = true },
    };
    var placements = [_]types.Placement{
        .{ .handle = 2, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 1, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 4, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 1, 2, 3, 4 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "dialog stacking tolerates cycles and missing parents" {
    const windows = [_]types.Window{
        .{ .handle = 1, .parent = 2, .dialog = true },
        .{ .handle = 2, .parent = 1, .dialog = true },
        .{ .handle = 3, .parent = 99, .dialog = true },
    };
    var placements = [_]types.Placement{
        .{ .handle = 1, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 1, 2, 3 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "tiled-root dialogs retain transient stacking over unrelated floating windows" {
    const windows = [_]types.Window{
        .{ .handle = 1 }, .{ .handle = 2, .parent = 1, .dialog = true }, .{ .handle = 3 },
    };
    var placements = [_]types.Placement{
        .{ .handle = 1, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = floating_band, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 1, 3, 2 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "floating-root dialog yields to a raised unrelated floating window" {
    // Issue #231: selecting a floating peer behind a transient settings window
    // must lift that peer above the whole transient group, not leave the dialog
    // pinned on top. The group sorts at its root's rank; the raised peer (higher
    // stack_order) sorts above the root and therefore above the dialog too.
    const windows = [_]types.Window{
        .{ .handle = 1 }, .{ .handle = 2, .parent = 1, .dialog = true }, .{ .handle = 3 },
    };
    var placements = [_]types.Placement{
        .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .stack_order = 3, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 1, 2, 3 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "raising a floating dialog's root lifts the whole group above peers" {
    const windows = [_]types.Window{
        .{ .handle = 1 }, .{ .handle = 2, .parent = 1, .dialog = true }, .{ .handle = 3 },
    };
    var placements = [_]types.Placement{
        .{ .handle = 3, .geometry = .empty, .z_order = floating_band, .stack_order = 3, .visible = true, .border = .none },
        .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 3, 1, 2 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "nested floating transient chains stay contiguous above their root" {
    const windows = [_]types.Window{
        .{ .handle = 1 }, .{ .handle = 2, .parent = 1 }, .{ .handle = 3, .parent = 2 }, .{ .handle = 4 },
    };
    var placements = [_]types.Placement{
        .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .stack_order = 3, .visible = true, .border = .none },
        .{ .handle = 4, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = transient_band + 1, .visible = true, .border = .none },
    };
    try orderTransients(std.testing.allocator, &windows, &placements);
    for (placements, [_]types.Handle{ 1, 2, 3, 4 }) |p, expected| try std.testing.expectEqual(expected, p.handle);
}

test "raisedGroupRoot resolves floating and fullscreen groups but not tiled roots" {
    const windows = [_]types.Window{
        .{ .handle = 1 },                              .{ .handle = 2, .parent = 1 }, .{ .handle = 3, .parent = 2 },
        .{ .handle = 4 },                              .{ .handle = 5, .parent = 4 }, .{ .handle = 6, .fullscreen = true },
        .{ .handle = 7, .parent = 6, .dialog = true }, .{ .handle = 8 },              .{ .handle = 9, .parent = 9 },
    };
    const placements = [_]types.Placement{
        .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = transient_band + 1, .visible = true, .border = .none },
        .{ .handle = 4, .geometry = .empty, .z_order = 0, .visible = true, .border = .none },
        .{ .handle = 5, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
        .{ .handle = 6, .geometry = .empty, .z_order = fullscreen_band, .visible = true, .border = .none },
        .{ .handle = 7, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
        .{ .handle = 8, .geometry = .empty, .z_order = floating_band, .visible = true, .border = .none },
        .{ .handle = 9, .geometry = .empty, .z_order = transient_band, .visible = true, .border = .none },
    };
    // Nested floating chain resolves to the chain root, not the immediate parent.
    try std.testing.expectEqual(@as(?types.Handle, 1), raisedGroupRoot(&windows, &placements, 3));
    try std.testing.expectEqual(@as(?types.Handle, 1), raisedGroupRoot(&windows, &placements, 2));
    // Tiled root keeps the global transient band: no group raise.
    try std.testing.expectEqual(@as(?types.Handle, null), raisedGroupRoot(&windows, &placements, 5));
    // Fullscreen group resolves to its root.
    try std.testing.expectEqual(@as(?types.Handle, 6), raisedGroupRoot(&windows, &placements, 7));
    // Parentless and self-cyclic windows have no group.
    try std.testing.expectEqual(@as(?types.Handle, null), raisedGroupRoot(&windows, &placements, 8));
    try std.testing.expectEqual(@as(?types.Handle, null), raisedGroupRoot(&windows, &placements, 9));
}

test "semantic bands sort tiled, maximized, floating, transient, and fullscreen" {
    var placements = [_]types.Placement{
        .{ .handle = 5, .geometry = .empty, .z_order = fullscreen_band, .visible = true, .border = .none },
        .{ .handle = 3, .geometry = .empty, .z_order = floating_band, .stack_order = 8, .visible = true, .border = .none },
        .{ .handle = 1, .geometry = .empty, .z_order = 1, .visible = true, .border = .none },
        .{ .handle = 4, .geometry = .empty, .z_order = floatingZ(1), .visible = true, .border = .none },
        .{ .handle = 2, .geometry = .empty, .z_order = maximized_band, .visible = true, .border = .none },
        .{ .handle = 6, .geometry = .empty, .z_order = floating_band, .stack_order = 12, .visible = true, .border = .none },
    };
    std.mem.sort(types.Placement, &placements, {}, lessThan);
    const expected = [_]types.Handle{ 1, 2, 3, 6, 4, 5 };
    for (placements, expected) |placement, handle| {
        try std.testing.expectEqual(handle, placement.handle);
    }
}

test "maximized-on-floating shares floating band so focus decides stacking" {
    // On a floating workspace, maximized windows share the floating band with
    // ordinary floating peers, so the most recently focused one (higher
    // stack_order) sorts on top. Transient and fullscreen peers still win via
    // their higher bands.

    // Focused maximized window sorts above a floating peer.
    {
        var placements = [_]types.Placement{
            .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
            .{ .handle = 2, .geometry = .empty, .z_order = floating_band, .stack_order = 3, .visible = true, .border = .none },
            .{ .handle = 3, .geometry = .empty, .z_order = floatingZ(1), .visible = true, .border = .none },
        };
        std.mem.sort(types.Placement, &placements, {}, lessThan);
        const expected = [_]types.Handle{ 2, 1, 3 };
        for (placements, expected) |placement, handle| {
            try std.testing.expectEqual(handle, placement.handle);
        }
    }

    // Focused floating window sorts above the maximized one.
    {
        var placements = [_]types.Placement{
            .{ .handle = 1, .geometry = .empty, .z_order = floating_band, .stack_order = 3, .visible = true, .border = .none },
            .{ .handle = 2, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
            .{ .handle = 3, .geometry = .empty, .z_order = floatingZ(1), .visible = true, .border = .none },
        };
        std.mem.sort(types.Placement, &placements, {}, lessThan);
        const expected = [_]types.Handle{ 1, 2, 3 };
        for (placements, expected) |placement, handle| {
            try std.testing.expectEqual(handle, placement.handle);
        }
    }
}

test "persistent raise order wins within a floating band" {
    var placements = [_]types.Placement{
        .{ .handle = 20, .geometry = .empty, .z_order = floating_band, .stack_order = 9, .visible = true, .border = .none },
        .{ .handle = 10, .geometry = .empty, .z_order = floating_band, .stack_order = 15, .visible = true, .border = .none },
    };
    std.mem.sort(types.Placement, &placements, {}, lessThan);
    try std.testing.expectEqual(@as(types.Handle, 20), placements[0].handle);
    try std.testing.expectEqual(@as(types.Handle, 10), placements[1].handle);
}

test "semantic layers retain transient constraints below fullscreen" {
    try std.testing.expect(layeredZ(1, .below, 2) < layeredZ(1, .normal, 0));
    try std.testing.expect(layeredZ(1, .normal, 2) < layeredZ(1, .above, 0));
    try std.testing.expect(layeredZ(1, .above, 30) < fullscreen_band);
    try std.testing.expect(layeredZ(1, .above, 2) > layeredZ(1, .above, 1));
}

test "transient depth follows parent chains and bounds cycles" {
    const windows = [_]types.Window{
        .{ .handle = 1 },
        .{ .handle = 2, .parent = 1 },
        .{ .handle = 3, .parent = 2 },
        .{ .handle = 4, .parent = 99 },
    };
    try std.testing.expectEqual(@as(u32, 0), transientDepth(&windows, windows[0]));
    try std.testing.expectEqual(@as(u32, 1), transientDepth(&windows, windows[1]));
    try std.testing.expectEqual(@as(u32, 2), transientDepth(&windows, windows[2]));
    try std.testing.expectEqual(@as(u32, 1), transientDepth(&windows, windows[3]));

    const cycle = [_]types.Window{
        .{ .handle = 7, .parent = 8 },
        .{ .handle = 8, .parent = 7 },
    };
    try std.testing.expectEqual(@as(u32, cycle.len), transientDepth(&cycle, cycle[0]));
}
