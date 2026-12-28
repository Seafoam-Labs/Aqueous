// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const math = @import("math.zig");
const order = @import("order.zig");
const types = @import("types.zig");

pub const State = struct {
    order: order.State = .{},
    /// Split tree used by `split_focused`. Ordinary dwindle derives its
    /// geometry from `order` alone and leaves this empty.
    root: ?*Node = null,
    /// Most recent focus that was already part of the tree. A window that
    /// takes focus as it opens is not in the tree yet, so new windows split
    /// this one instead.
    last_focused: ?types.Handle = null,

    pub fn deinit(state: *State, allocator: std.mem.Allocator) void {
        state.order.deinit(allocator);
        if (state.root) |root| destroyTree(allocator, root);
        state.root = null;
    }

    pub fn clone(state: *const State, allocator: std.mem.Allocator) !State {
        var result: State = .{ .last_focused = state.last_focused };
        errdefer result.deinit(allocator);
        try result.order.items.appendSlice(allocator, state.order.items.items);
        if (state.root) |root| result.root = try cloneTree(allocator, root, null);
        return result;
    }
};

pub const NodeSnapshot = struct {
    vertical: bool = false,
    leaf: ?types.Handle = null,
    first: ?u32 = null,
    second: ?u32 = null,
};

pub const TreeSnapshot = struct {
    nodes: []const NodeSnapshot = &.{},
    root: ?u32 = null,
};

/// Capture the focused-split tree as a flat index-addressed node list so it can
/// be persisted without retaining heap pointers. Ordinary dwindle leaves the
/// tree empty.
pub fn captureTree(allocator: std.mem.Allocator, root: ?*const Node) !TreeSnapshot {
    const root_node = root orelse return .{};
    var nodes: std.ArrayListUnmanaged(NodeSnapshot) = .empty;
    errdefer nodes.deinit(allocator);
    const index = try captureNode(allocator, root_node, &nodes, 0);
    return .{ .nodes = try nodes.toOwnedSlice(allocator), .root = index };
}

fn captureNode(allocator: std.mem.Allocator, node: *const Node, nodes: *std.ArrayListUnmanaged(NodeSnapshot), depth: u32) !u32 {
    if (depth > max_tree_depth) return error.LayoutSnapshotTooDeep;
    const index: u32 = @intCast(nodes.items.len);
    try nodes.append(allocator, .{});
    switch (node.kind) {
        .leaf => |handle| nodes.items[index] = .{ .leaf = handle },
        .branch => |branch| {
            const first = try captureNode(allocator, branch.first, nodes, depth + 1);
            const second = try captureNode(allocator, branch.second, nodes, depth + 1);
            nodes.items[index] = .{ .vertical = branch.vertical, .first = first, .second = second };
        },
    }
    return index;
}

pub fn restoreTree(allocator: std.mem.Allocator, snapshot: TreeSnapshot) !?*Node {
    const root = snapshot.root orelse return null;
    if (snapshot.nodes.len == 0) return error.InvalidLayoutSnapshot;
    const used = try allocator.alloc(bool, snapshot.nodes.len);
    defer allocator.free(used);
    @memset(used, false);
    return try buildNode(allocator, snapshot.nodes, root, null, used, 0);
}

fn buildNode(
    allocator: std.mem.Allocator,
    nodes: []const NodeSnapshot,
    index: u32,
    parent: ?*Node,
    used: []bool,
    depth: u32,
) !*Node {
    if (depth > max_tree_depth or index >= nodes.len or used[index]) return error.InvalidLayoutSnapshot;
    used[index] = true;
    const spec = nodes[index];
    const node = try allocator.create(Node);
    errdefer allocator.destroy(node);
    node.* = .{ .parent = parent, .kind = .{ .leaf = 0 } };
    if (spec.leaf) |handle| {
        if (spec.first != null or spec.second != null or spec.vertical) return error.InvalidLayoutSnapshot;
        node.kind = .{ .leaf = handle };
    } else {
        const first_index = spec.first orelse return error.InvalidLayoutSnapshot;
        const second_index = spec.second orelse return error.InvalidLayoutSnapshot;
        const first = try buildNode(allocator, nodes, first_index, node, used, depth + 1);
        errdefer destroyTree(allocator, first);
        const second = try buildNode(allocator, nodes, second_index, node, used, depth + 1);
        errdefer destroyTree(allocator, second);
        node.kind = .{ .branch = .{ .vertical = spec.vertical, .first = first, .second = second } };
    }
    return node;
}

pub const Options = struct {
    start_vertical: bool = true,
    split_ratio: f64 = 0.5,
    reverse: bool = false,
    /// Insert each new window by splitting the window that had focus, instead
    /// of always splitting the last window in the order.
    split_focused: bool = false,
    focused: ?types.Handle = null,
};

/// A leaf holds one window; a branch divides its rectangle between two
/// children. `first` is the window that was split and keeps `split_ratio` of
/// the space, `second` is the window that arrived later.
const Node = struct {
    parent: ?*Node = null,
    kind: union(enum) {
        leaf: types.Handle,
        branch: struct { vertical: bool, first: *Node, second: *Node },
    },
};

pub fn arrange(allocator: std.mem.Allocator, state: *State, usable_area: types.Rect, windows: []const types.Window, options: types.Options, dwindle_options: Options) ![]types.Placement {
    if (dwindle_options.split_focused) return arrangeTree(allocator, state, usable_area, windows, options, dwindle_options);
    if (state.root) |root| destroyTree(allocator, root);
    state.root = null;
    try state.order.syncWithRetained(allocator, windows, options.suspended_handles);
    var active: std.ArrayListUnmanaged(types.Handle) = .empty;
    defer active.deinit(allocator);
    try active.ensureTotalCapacity(allocator, windows.len);
    for (state.order.items.items) |handle| {
        if (isActive(handle, windows)) active.appendAssumeCapacity(handle);
    }
    const handles = active.items;
    const result = try allocator.alloc(types.Placement, handles.len);
    var area = layoutArea(usable_area, windows, options);
    var vertical = dwindle_options.start_vertical;
    for (result, handles, 0..) |*placement, handle, index| {
        if (index == handles.len - 1) {
            placement.* = makePlacement(handle, area, windows, options);
            break;
        }
        const pair = split(area, vertical, if (index == 0) options.master_ratio else dwindle_options.split_ratio, options.gaps_inner, dwindle_options.reverse);
        if (!contains(area, pair.primary) or !contains(area, pair.remainder) or
            !fits(pair.primary, handle, windows, options) or
            !fits(pair.remainder, handles[index + 1], windows, options))
        {
            placement.* = makePlacement(handle, area, windows, options);
            for (result[index + 1 ..], handles[index + 1 ..]) |*extra, extra_handle| extra.* = overflowPlacement(extra_handle);
            break;
        }
        placement.* = makePlacement(handle, pair.primary, windows, options);
        area = pair.remainder;
        vertical = !vertical;
    }
    return result;
}

const Split = struct { primary: types.Rect, remainder: types.Rect };

fn contains(area: types.Rect, child: types.Rect) bool {
    return child.x >= area.x and child.y >= area.y and
        @as(i64, child.x) + child.width <= @as(i64, area.x) + area.width and
        @as(i64, child.y) + child.height <= @as(i64, area.y) + area.height;
}

fn overflowPlacement(handle: types.Handle) types.Placement {
    return .{ .handle = handle, .overflow = true, .geometry = .empty, .visible = false, .z_order = 0, .border = .none };
}

fn isActive(handle: types.Handle, windows: []const types.Window) bool {
    for (windows) |window| if (window.handle == handle) return true;
    return false;
}

fn isSuspended(handle: types.Handle, options: types.Options) bool {
    return std.mem.indexOfScalar(types.Handle, options.suspended_handles, handle) != null;
}

fn windowMinimum(handle: types.Handle, windows: []const types.Window) types.Size {
    var width = types.minimum_tile.width;
    var height = types.minimum_tile.height;
    for (windows) |window| if (window.handle == handle) {
        width = @max(width, window.min_width);
        height = @max(height, window.min_height);
        break;
    };
    return .{ .width = width, .height = height };
}

fn fits(rect: types.Rect, handle: types.Handle, windows: []const types.Window, options: types.Options) bool {
    const minimum = windowMinimum(handle, windows);
    const border = @max(0, options.border.width) *| 2;
    return rect.width -| border >= minimum.width and rect.height -| border >= minimum.height;
}

fn split(area: types.Rect, vertical: bool, ratio: f64, gap: i32, reverse: bool) Split {
    const length = if (vertical) area.width else area.height;
    if (length <= 1 or gap >= length - 1) {
        return .{ .primary = area, .remainder = .{ .x = area.x, .y = area.y, .width = 0, .height = 0 } };
    }
    if (vertical) {
        const available = @max(1, area.width - gap);
        const primary_width = @min(available, @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(available)) * ratio)))));
        const remainder_width = @max(1, available - primary_width);
        const ordinary: Split = .{
            .primary = .{ .x = area.x, .y = area.y, .width = primary_width, .height = area.height },
            .remainder = .{ .x = area.x + primary_width + gap, .y = area.y, .width = remainder_width, .height = area.height },
        };
        if (!reverse) return ordinary;
        return .{
            .primary = mirrorHorizontally(area, ordinary.primary),
            .remainder = mirrorHorizontally(area, ordinary.remainder),
        };
    }
    const available = @max(1, area.height - gap);
    const primary_height = @min(available, @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(available)) * ratio)))));
    return .{
        .primary = .{ .x = area.x, .y = area.y, .width = area.width, .height = primary_height },
        .remainder = .{ .x = area.x, .y = area.y + primary_height + gap, .width = area.width, .height = @max(1, available - primary_height) },
    };
}

fn mirrorHorizontally(area: types.Rect, rect: types.Rect) types.Rect {
    var mirrored = rect;
    mirrored.x = area.x + area.width - (rect.x - area.x) - rect.width;
    return mirrored;
}

fn makePlacement(handle: types.Handle, geometry: types.Rect, windows: []const types.Window, options: types.Options) types.Placement {
    const border = options.border;
    const minimum = windowMinimum(handle, windows);
    // Layout rectangles include decorations; configure only the content box.
    const inset = @min(@max(0, border.width), insetLimit(geometry, minimum));
    var bounded_border = border;
    bounded_border.width = inset;
    return .{ .handle = handle, .geometry = math.shrink(geometry, inset), .z_order = 0, .visible = true, .border = bounded_border };
}

fn insetLimit(area: types.Rect, minimum: types.Size) i32 {
    return @divTrunc(@min(
        @max(0, area.width - minimum.width),
        @max(0, area.height - minimum.height),
    ), 2);
}

fn layoutArea(area: types.Rect, windows: []const types.Window, options: types.Options) types.Rect {
    var minimum = types.minimum_tile;
    for (windows) |window| {
        minimum.width = @max(minimum.width, window.min_width);
        minimum.height = @max(minimum.height, window.min_height);
    }
    return math.shrink(area, @min(@max(0, options.gaps_outer), insetLimit(area, minimum)));
}

/// Swap two windows in both the order and the split tree, so a keyboard or
/// pointer reorder exchanges their positions without reshaping the tree.
pub fn swap(state: *State, a: types.Handle, b: types.Handle) bool {
    const changed = state.order.swap(a, b);
    const root = state.root orelse return changed;
    const leaf_a = findLeaf(root, a) orelse return changed;
    const leaf_b = findLeaf(root, b) orelse return changed;
    leaf_a.kind = .{ .leaf = b };
    leaf_b.kind = .{ .leaf = a };
    return true;
}

fn arrangeTree(allocator: std.mem.Allocator, state: *State, usable_area: types.Rect, windows: []const types.Window, options: types.Options, dwindle_options: Options) ![]types.Placement {
    const area = layoutArea(usable_area, windows, options);

    // Drop windows that left this layout; each sibling takes over the space.
    while (state.root) |root| {
        const stale = findStale(root, windows, options) orelse break;
        removeLeaf(allocator, state, stale);
    }

    if (state.root) |root| {
        for ([_]?types.Handle{ dwindle_options.focused, options.new_window_anchor }) |candidate| {
            const handle = candidate orelse continue;
            if (isActive(handle, windows) and findLeaf(root, handle) != null) state.last_focused = handle;
        }
    }

    // A fresh tree (for example after switching layouts) is built as a
    // spiral in window order. Otherwise the first new window splits the
    // window that last had focus, and any others arriving in the same cycle
    // split the window inserted just before them.
    var anchor: ?types.Handle = if (state.root == null) null else state.last_focused;
    var rejected: std.ArrayListUnmanaged(types.Handle) = .empty;
    defer rejected.deinit(allocator);
    for (windows) |window| {
        if (state.root != null and findLeaf(state.root.?, window.handle) != null) continue;
        if (try insert(allocator, state, window.handle, anchor, area, windows, options, dwindle_options)) {
            anchor = window.handle;
        } else {
            try rejected.append(allocator, window.handle);
        }
    }

    var placements: std.ArrayListUnmanaged(types.Placement) = .empty;
    errdefer placements.deinit(allocator);
    try placements.ensureTotalCapacity(allocator, windows.len);
    if (state.root) |root| place(root, area, windows, options, dwindle_options, &placements);
    for (rejected.items) |handle| placements.appendAssumeCapacity(overflowPlacement(handle));

    // Keep the published order in tree order, including suspended leaves
    // that intentionally have no placement, so order-based queries and swaps
    // agree with the split tree.
    state.order.items.clearRetainingCapacity();
    const leaf_count = if (state.root) |root| treeLeafCount(root) else 0;
    try state.order.items.ensureTotalCapacity(allocator, leaf_count + rejected.items.len);
    if (state.root) |root| appendTreeOrder(root, &state.order.items);
    for (rejected.items) |handle| state.order.items.appendAssumeCapacity(handle);
    return placements.toOwnedSlice(allocator);
}

/// Bound focused-split tree depth so pathological geometry or split ratios
/// overflow instead of recursing until the stack is exhausted.
const max_tree_depth: u32 = 256;

fn insert(allocator: std.mem.Allocator, state: *State, handle: types.Handle, anchor: ?types.Handle, area: types.Rect, windows: []const types.Window, options: types.Options, dwindle_options: Options) !bool {
    const root = state.root orelse {
        const leaf = try allocator.create(Node);
        leaf.* = .{ .kind = .{ .leaf = handle } };
        state.root = leaf;
        return true;
    };
    const target = blk: {
        if (anchor) |value| {
            if (isActive(value, windows)) {
                if (findLeaf(root, value)) |leaf| break :blk leaf;
            }
        }
        break :blk lastActiveLeaf(root, windows) orelse lastLeaf(root);
    };
    var depth: u32 = 0;
    var ancestor = target.parent;
    while (ancestor) |parent| : (ancestor = parent.parent) depth += 1;
    if (depth >= max_tree_depth) return false;
    const rect = rectOf(root, target, area, options.gaps_inner, dwindle_options) orelse area;
    // Split along the longer side so both halves stay as square as possible.
    const vertical = if (rect.width != rect.height) rect.width > rect.height else dwindle_options.start_vertical;
    const pair = split(rect, vertical, dwindle_options.split_ratio, options.gaps_inner, dwindle_options.reverse);
    if (!contains(rect, pair.primary) or !contains(rect, pair.remainder) or
        !fits(pair.primary, target.kind.leaf, windows, options) or !fits(pair.remainder, handle, windows, options)) return false;
    const leaf = try allocator.create(Node);
    errdefer allocator.destroy(leaf);
    leaf.* = .{ .kind = .{ .leaf = handle } };
    const branch = try allocator.create(Node);
    branch.* = .{ .parent = target.parent, .kind = .{ .branch = .{ .vertical = vertical, .first = target, .second = leaf } } };
    replaceChild(state, target.parent, target, branch);
    target.parent = branch;
    leaf.parent = branch;
    return true;
}

fn removeLeaf(allocator: std.mem.Allocator, state: *State, leaf: *Node) void {
    const parent = leaf.parent orelse {
        state.root = null;
        allocator.destroy(leaf);
        return;
    };
    const branch = parent.kind.branch;
    const sibling = if (branch.first == leaf) branch.second else branch.first;
    sibling.parent = parent.parent;
    replaceChild(state, parent.parent, parent, sibling);
    allocator.destroy(leaf);
    allocator.destroy(parent);
}

fn replaceChild(state: *State, parent: ?*Node, old: *Node, new: *Node) void {
    const owner = parent orelse {
        state.root = new;
        return;
    };
    const branch = &owner.kind.branch;
    if (branch.first == old) branch.first = new else branch.second = new;
}

fn place(node: *Node, area: types.Rect, windows: []const types.Window, options: types.Options, dwindle_options: Options, out: *std.ArrayListUnmanaged(types.Placement)) void {
    switch (node.kind) {
        .leaf => |handle| {
            if (!isActive(handle, windows)) return;
            out.appendAssumeCapacity(makePlacement(handle, area, windows, options));
        },
        .branch => |branch| {
            const pair = split(area, branch.vertical, dwindle_options.split_ratio, options.gaps_inner, dwindle_options.reverse);
            if (!contains(area, pair.primary) or !contains(area, pair.remainder) or
                !fits(pair.primary, firstLeaf(branch.first), windows, options) or
                !fits(pair.remainder, firstLeaf(branch.second), windows, options))
            {
                // Collapse this subtree to its first active window. Keep all
                // other active handles in tree order for the transfer planner.
                const start = out.items.len;
                const visible = firstActiveLeaf(node, windows);
                overflowTree(node, out, windows);
                if (visible) |handle| {
                    if (out.items.len > start) {
                        out.items[start] = makePlacement(handle, area, windows, options);
                    } else {
                        out.appendAssumeCapacity(makePlacement(handle, area, windows, options));
                    }
                }
                return;
            }
            place(branch.first, pair.primary, windows, options, dwindle_options, out);
            place(branch.second, pair.remainder, windows, options, dwindle_options, out);
        },
    }
}

fn firstLeaf(node: *const Node) types.Handle {
    return switch (node.kind) {
        .leaf => |handle| handle,
        .branch => |branch| firstLeaf(branch.first),
    };
}

fn firstActiveLeaf(node: *const Node, windows: []const types.Window) ?types.Handle {
    return switch (node.kind) {
        .leaf => |handle| if (isActive(handle, windows)) handle else null,
        .branch => |branch| firstActiveLeaf(branch.first, windows) orelse firstActiveLeaf(branch.second, windows),
    };
}

fn overflowTree(node: *const Node, out: *std.ArrayListUnmanaged(types.Placement), windows: []const types.Window) void {
    switch (node.kind) {
        .leaf => |handle| if (isActive(handle, windows)) out.appendAssumeCapacity(overflowPlacement(handle)),
        .branch => |branch| {
            overflowTree(branch.first, out, windows);
            overflowTree(branch.second, out, windows);
        },
    }
}

fn treeLeafCount(node: *const Node) usize {
    return switch (node.kind) {
        .leaf => 1,
        .branch => |branch| treeLeafCount(branch.first) + treeLeafCount(branch.second),
    };
}

fn appendTreeOrder(node: *const Node, items: *std.ArrayListUnmanaged(types.Handle)) void {
    switch (node.kind) {
        .leaf => |handle| items.appendAssumeCapacity(handle),
        .branch => |branch| {
            appendTreeOrder(branch.first, items);
            appendTreeOrder(branch.second, items);
        },
    }
}

fn cloneTree(allocator: std.mem.Allocator, node: *const Node, parent: ?*Node) !*Node {
    const result = try allocator.create(Node);
    errdefer allocator.destroy(result);
    result.parent = parent;
    switch (node.kind) {
        .leaf => |handle| result.kind = .{ .leaf = handle },
        .branch => |branch| {
            const first = try cloneTree(allocator, branch.first, result);
            errdefer destroyTree(allocator, first);
            const second = try cloneTree(allocator, branch.second, result);
            result.kind = .{ .branch = .{ .vertical = branch.vertical, .first = first, .second = second } };
        },
    }
    return result;
}

fn rectOf(node: *Node, target: *Node, area: types.Rect, gap: i32, dwindle_options: Options) ?types.Rect {
    if (node == target) return area;
    return switch (node.kind) {
        .leaf => null,
        .branch => |branch| blk: {
            const pair = split(area, branch.vertical, dwindle_options.split_ratio, gap, dwindle_options.reverse);
            break :blk rectOf(branch.first, target, pair.primary, gap, dwindle_options) orelse
                rectOf(branch.second, target, pair.remainder, gap, dwindle_options);
        },
    };
}

fn findLeaf(node: *Node, handle: types.Handle) ?*Node {
    return switch (node.kind) {
        .leaf => |value| if (value == handle) node else null,
        .branch => |branch| findLeaf(branch.first, handle) orelse findLeaf(branch.second, handle),
    };
}

fn findStale(node: *Node, windows: []const types.Window, options: types.Options) ?*Node {
    return switch (node.kind) {
        .leaf => |handle| if (isActive(handle, windows) or isSuspended(handle, options)) null else node,
        .branch => |branch| findStale(branch.first, windows, options) orelse findStale(branch.second, windows, options),
    };
}

fn lastActiveLeaf(node: *Node, windows: []const types.Window) ?*Node {
    return switch (node.kind) {
        .leaf => |handle| if (isActive(handle, windows)) node else null,
        .branch => |branch| lastActiveLeaf(branch.second, windows) orelse lastActiveLeaf(branch.first, windows),
    };
}

fn lastLeaf(node: *Node) *Node {
    var current = node;
    while (true) switch (current.kind) {
        .leaf => return current,
        .branch => |branch| current = branch.second,
    };
}

fn destroyTree(allocator: std.mem.Allocator, node: *Node) void {
    switch (node.kind) {
        .leaf => {},
        .branch => |branch| {
            destroyTree(allocator, branch.first);
            destroyTree(allocator, branch.second);
        },
    }
    allocator.destroy(node);
}

test "dwindle alternates split axes" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const placements = try arrange(std.testing.allocator, &state, .{ .x = 0, .y = 0, .width = 100, .height = 80 }, &.{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 },
    }, .{ .gaps_outer = 0, .gaps_inner = 4, .master_ratio = 0.5 }, .{});
    defer std.testing.allocator.free(placements);
    try std.testing.expectEqual(types.Rect{ .x = 0, .y = 0, .width = 48, .height = 80 }, placements[0].geometry);
    try std.testing.expectEqual(types.Rect{ .x = 52, .y = 0, .width = 48, .height = 38 }, placements[1].geometry);
    try std.testing.expectEqual(types.Rect{ .x = 52, .y = 42, .width = 48, .height = 38 }, placements[2].geometry);
}

fn expectGeometry(placements: []const types.Placement, handle: types.Handle, expected: types.Rect) !void {
    for (placements) |placement| if (placement.handle == handle) return std.testing.expectEqual(expected, placement.geometry);
    return error.TestExpectedEqual;
}

test "split focused inserts new windows beside the focused window" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const w = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 } };

    inline for (.{ @as(types.Handle, 1), @as(types.Handle, 2) }) |focused| {
        var state: State = .{};
        defer state.deinit(a);
        const split_options: Options = .{ .split_focused = true, .focused = focused };
        a.free(try arrange(a, &state, area, w[0..2], options, split_options));
        var anchored = options;
        anchored.new_window_anchor = focused;
        const result = try arrange(a, &state, area, w[0..3], anchored, split_options);
        defer a.free(result);
        // The untouched half keeps its full height; the focused half is
        // divided top/bottom with the new window below it.
        const left: types.Rect = .{ .x = 0, .y = 0, .width = 48, .height = 80 };
        const right: types.Rect = .{ .x = 52, .y = 0, .width = 48, .height = 80 };
        const half = if (focused == 1) left else right;
        try expectGeometry(result, if (focused == 1) 2 else 1, if (focused == 1) right else left);
        try expectGeometry(result, focused, .{ .x = half.x, .y = 0, .width = 48, .height = 38 });
        try expectGeometry(result, 3, .{ .x = half.x, .y = 42, .width = 48, .height = 38 });
    }
}

test "split focused uses the previous focus when the new window takes focus as it opens" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    var options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    var state: State = .{};
    defer state.deinit(a);
    a.free(try arrange(a, &state, area, &.{ .{ .handle = 1 }, .{ .handle = 2 } }, options, .{ .split_focused = true }));
    options.new_window_anchor = 1;
    a.free(try arrange(a, &state, area, &.{ .{ .handle = 1 }, .{ .handle = 2 } }, options, .{ .split_focused = true, .focused = 1 }));
    // Window 3 is focused (and is the anchor) by the time it is placed.
    options.new_window_anchor = 3;
    const result = try arrange(a, &state, area, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } }, options, .{ .split_focused = true, .focused = 3 });
    defer a.free(result);
    try expectGeometry(result, 1, .{ .x = 0, .y = 0, .width = 48, .height = 38 });
    try expectGeometry(result, 3, .{ .x = 0, .y = 42, .width = 48, .height = 38 });
    try expectGeometry(result, 2, .{ .x = 52, .y = 0, .width = 48, .height = 80 });
}

test "split focused gives a closed window's space to its sibling and supports swaps" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    var options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const split_options: Options = .{ .split_focused = true };
    var state: State = .{};
    defer state.deinit(a);
    a.free(try arrange(a, &state, area, &.{ .{ .handle = 1 }, .{ .handle = 2 } }, options, split_options));
    options.new_window_anchor = 1;
    a.free(try arrange(a, &state, area, &.{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } }, options, split_options));
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3, 2 }, state.order.items.items);

    // Closing 1 hands the whole left half back to 3.
    const closed = try arrange(a, &state, area, &.{ .{ .handle = 2 }, .{ .handle = 3 } }, options, split_options);
    defer a.free(closed);
    try expectGeometry(closed, 3, .{ .x = 0, .y = 0, .width = 48, .height = 80 });
    try expectGeometry(closed, 2, .{ .x = 52, .y = 0, .width = 48, .height = 80 });

    try std.testing.expect(swap(&state, 2, 3));
    const swapped = try arrange(a, &state, area, &.{ .{ .handle = 2 }, .{ .handle = 3 } }, options, split_options);
    defer a.free(swapped);
    try expectGeometry(swapped, 2, .{ .x = 0, .y = 0, .width = 48, .height = 80 });
    try expectGeometry(swapped, 3, .{ .x = 52, .y = 0, .width = 48, .height = 80 });

    // Turning the option off drops the tree and returns to ordinary dwindle.
    a.free(try arrange(a, &state, area, &.{ .{ .handle = 2 }, .{ .handle = 3 } }, options, .{}));
    try std.testing.expectEqual(@as(?*Node, null), state.root);
}

test "ordinary dwindle restores a suspended window to its original slot" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4, .master_ratio = 0.5 };
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const retained = [_]types.Handle{2};
    var state: State = .{};
    defer state.deinit(a);

    const initial = try arrange(a, &state, area, &windows, options, .{});
    defer a.free(initial);

    var suspended_options = options;
    suspended_options.suspended_handles = &retained;
    const suspended = try arrange(a, &state, area, &.{ windows[0], windows[2] }, suspended_options, .{});
    defer a.free(suspended);
    try std.testing.expectEqual(@as(usize, 2), suspended.len);
    for (suspended) |placement| try std.testing.expect(placement.handle != 2);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, state.order.items.items);

    const resumed = try arrange(a, &state, area, &windows, options, .{});
    defer a.free(resumed);
    try std.testing.expectEqual(@as(usize, 3), resumed.len);
    for (resumed, initial) |now, before| {
        try std.testing.expectEqual(before.handle, now.handle);
        try std.testing.expectEqual(before.geometry, now.geometry);
    }
}

test "split focused restores a suspended leaf and keeps its order" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const split_options: Options = .{ .split_focused = true };
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 } };
    const retained = [_]types.Handle{2};
    var state: State = .{};
    defer state.deinit(a);

    const initial = try arrange(a, &state, area, &windows, options, split_options);
    defer a.free(initial);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, state.order.items.items);

    var suspended_options = options;
    suspended_options.suspended_handles = &retained;
    const suspended = try arrange(a, &state, area, &.{ windows[0], windows[2] }, suspended_options, split_options);
    defer a.free(suspended);
    try std.testing.expectEqual(@as(usize, 2), suspended.len);
    for (suspended) |placement| try std.testing.expect(placement.handle != 2);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2, 3 }, state.order.items.items);

    const resumed = try arrange(a, &state, area, &windows, options, split_options);
    defer a.free(resumed);
    try std.testing.expectEqual(@as(usize, 3), resumed.len);
    for (resumed, initial) |now, before| {
        try std.testing.expectEqual(before.handle, now.handle);
        try std.testing.expectEqual(before.geometry, now.geometry);
    }

    // A suspended handle that is genuinely removed next cycle is pruned.
    const pruned = try arrange(a, &state, area, &.{ windows[0], windows[2] }, options, split_options);
    defer a.free(pruned);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 3 }, state.order.items.items);
}

test "split focused overflow skips suspended leaves" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 80 };
    const options: types.Options = .{ .gaps_outer = 0, .gaps_inner = 4 };
    const split_options: Options = .{ .split_focused = true };
    const windows = [_]types.Window{ .{ .handle = 1 }, .{ .handle = 2 } };
    const retained = [_]types.Handle{1};
    var state: State = .{};
    defer state.deinit(a);

    const initial = try arrange(a, &state, area, &windows, options, split_options);
    defer a.free(initial);

    var suspended_options = options;
    suspended_options.suspended_handles = &retained;
    const large = [_]types.Window{.{ .handle = 2, .min_width = 200 }};
    const overflowed = try arrange(a, &state, area, &large, suspended_options, split_options);
    defer a.free(overflowed);
    try std.testing.expectEqual(@as(usize, 1), overflowed.len);
    try std.testing.expectEqual(@as(types.Handle, 2), overflowed[0].handle);
    try std.testing.expect(!overflowed[0].overflow);
    try std.testing.expectEqualSlices(types.Handle, &.{ 1, 2 }, state.order.items.items);

    const resumed = try arrange(a, &state, area, &windows, options, split_options);
    defer a.free(resumed);
    for (resumed, initial) |now, before| {
        try std.testing.expectEqual(before.handle, now.handle);
        try std.testing.expectEqual(before.geometry, now.geometry);
    }
}

test "reverse dwindle horizontally mirrors placements" {
    const usable_area: types.Rect = .{ .x = 11, .y = 7, .width = 113, .height = 91 };
    const windows = [_]types.Window{
        .{ .handle = 1 }, .{ .handle = 2 }, .{ .handle = 3 }, .{ .handle = 4 }, .{ .handle = 5 },
    };
    const layout_options: types.Options = .{ .gaps_outer = 3, .gaps_inner = 5, .master_ratio = 0.61 };

    inline for (.{ true, false }) |start_vertical| {
        var normal_state: State = .{};
        defer normal_state.deinit(std.testing.allocator);
        var reverse_state: State = .{};
        defer reverse_state.deinit(std.testing.allocator);

        const normal = try arrange(std.testing.allocator, &normal_state, usable_area, &windows, layout_options, .{
            .start_vertical = start_vertical,
            .split_ratio = 0.37,
        });
        defer std.testing.allocator.free(normal);
        const reverse = try arrange(std.testing.allocator, &reverse_state, usable_area, &windows, layout_options, .{
            .start_vertical = start_vertical,
            .split_ratio = 0.37,
            .reverse = true,
        });
        defer std.testing.allocator.free(reverse);

        const bounds = math.shrink(usable_area, layout_options.gaps_outer);
        try expectHorizontalMirrors(bounds, normal, reverse);

        try std.testing.expect(normal_state.order.swap(1, 4));
        try std.testing.expect(reverse_state.order.swap(1, 4));
        const normal_reordered = try arrange(std.testing.allocator, &normal_state, usable_area, &windows, layout_options, .{
            .start_vertical = start_vertical,
            .split_ratio = 0.37,
        });
        defer std.testing.allocator.free(normal_reordered);
        const reverse_reordered = try arrange(std.testing.allocator, &reverse_state, usable_area, &windows, layout_options, .{
            .start_vertical = start_vertical,
            .split_ratio = 0.37,
            .reverse = true,
        });
        defer std.testing.allocator.free(reverse_reordered);
        try expectHorizontalMirrors(bounds, normal_reordered, reverse_reordered);
    }
}

fn expectHorizontalMirrors(bounds: types.Rect, normal: []const types.Placement, reverse: []const types.Placement) !void {
    for (normal, reverse) |ordinary, mirrored| {
        try std.testing.expectEqual(ordinary.handle, mirrored.handle);
        try std.testing.expectEqual(ordinary.geometry.width, mirrored.geometry.width);
        try std.testing.expectEqual(ordinary.geometry.height, mirrored.geometry.height);
        try std.testing.expectEqual(ordinary.geometry.y, mirrored.geometry.y);
        try std.testing.expectEqual(
            bounds.x + bounds.width - (ordinary.geometry.x - bounds.x) - ordinary.geometry.width,
            mirrored.geometry.x,
        );
        try std.testing.expectEqual(ordinary.border, mirrored.border);
        try std.testing.expectEqual(ordinary.visible, mirrored.visible);
    }
}

test "split bounds include borders client minima and excessive gaps" {
    const a = std.testing.allocator;
    const area: types.Rect = .{ .x = 50, .y = -100, .width = 1920, .height = 1080 };
    const windows = [_]types.Window{ .{ .handle = 1, .min_width = 1400 }, .{ .handle = 2 } };
    for ([_]bool{ false, true }) |tree| {
        var state: State = .{};
        defer state.deinit(a);
        const placements = try arrange(a, &state, area, &windows, .{
            .gaps_inner = std.math.maxInt(i32),
            .gaps_outer = std.math.maxInt(i32),
            .border = .{ .width = std.math.maxInt(i32), .focused = 0, .normal = 0, .urgent = 0 },
        }, .{ .split_focused = tree });
        defer a.free(placements);
        try std.testing.expect(!placements[0].overflow);
        try std.testing.expect(placements[1].overflow);
        try std.testing.expect(placements[0].geometry.width >= 1400);
        try std.testing.expect(placements[0].geometry.height >= types.minimum_tile.height);
        try std.testing.expect(placements[0].geometry.x >= area.x);
        try std.testing.expect(placements[0].geometry.bottom() <= area.bottom());
    }
}
