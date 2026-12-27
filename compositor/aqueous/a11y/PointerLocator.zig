// SPDX-License-Identifier: GPL-3.0-only
//! Pointer hit-testing and one-shot PointerPositionChanged requesters.

const PointerLocator = @This();

const std = @import("std");
const wlr = @import("wlroots");
const server = &@import("../main.zig").server;
const util = @import("../util.zig");
const AppResolver = @import("AppResolver.zig");
const DbusTransport = @import("DbusTransport.zig");
const projection = @import("../scene_surface_projection.zig");
const layout = @import("../wm/layout/types.zig");

pub const max_requesters = 16;

pub const QueryResult = struct {
    app_dbus_name: ?[:0]const u8 = null,
    toplevel_object_path: ?[:0]const u8 = null,
    pid: ?i32 = null,
    rel_x: f64 = 0,
    rel_y: f64 = 0,
};

const Requester = struct { name: [:0]u8 };

resolver: AppResolver = .{},
transport: ?*DbusTransport = null,
requesters: [max_requesters]?Requester = @splat(null),

pub fn init(self: *PointerLocator) void {
    self.* = .{};
    self.resolver.init();
}

pub fn deinit(self: *PointerLocator) void {
    self.clearRequesters();
    self.resolver.deinit();
    self.transport = null;
}

pub fn setTransport(self: *PointerLocator, transport: ?*DbusTransport) void {
    self.transport = transport;
}

fn clearRequesters(self: *PointerLocator) void {
    for (&self.requesters) |*slot| {
        if (slot.*) |requester| util.gpa.free(requester.name);
        slot.* = null;
    }
}

pub fn requesterCount(self: *const PointerLocator) usize {
    var count: usize = 0;
    for (self.requesters) |slot| if (slot != null) {
        count += 1;
    };
    return count;
}

pub fn cancelAll(self: *PointerLocator) void {
    self.clearRequesters();
}

pub fn remove(self: *PointerLocator, sender: []const u8) void {
    for (&self.requesters) |*slot| {
        if (slot.*) |requester| {
            if (std.mem.eql(u8, requester.name, sender)) {
                util.gpa.free(requester.name);
                slot.* = null;
                return;
            }
        }
    }
}

/// Arm exactly one notification after the successful QueryPointer reply. The
/// manager calls this from the D-Bus method callback, before returning to the
/// event loop, so a later motion cannot overtake the reply.
pub fn arm(self: *PointerLocator, sender: [:0]const u8) !void {
    for (self.requesters) |slot| {
        if (slot) |requester| if (std.mem.eql(u8, requester.name, sender)) return;
    }
    const slot = for (&self.requesters) |*candidate| {
        if (candidate.* == null) break candidate;
    } else return error.TooManyPointerRequesters;
    const name = try util.gpa.dupeSentinel(u8, sender, 0);
    slot.* = .{ .name = name };
}

pub fn notifyMotion(self: *PointerLocator) void {
    if (self.requesterCount() == 0) return;
    const transport = self.transport orelse {
        self.clearRequesters();
        return;
    };
    for (&self.requesters) |*slot| {
        if (slot.*) |requester| {
            const name = requester.name;
            // A requester is consumed even if its connection disappeared or
            // the bounded signal queue is full. It must query again anyway.
            transport.emitPointer(name) catch {};
            util.gpa.free(name);
            slot.* = null;
        }
    }
}

fn surfacePid(surface: *wlr.Surface) i32 {
    return surface.resource.getClient().getCredentials().pid;
}

fn desktopResult(x: f64, y: f64) QueryResult {
    return .{ .rel_x = x, .rel_y = y };
}

const RootCoordinates = struct { x: f64, y: f64 };

fn rootCoordinates(root: *wlr.Surface, x: f64, y: f64) ?RootCoordinates {
    const node = projection.nodeForSurface(root) orelse return null;
    var nx: i32 = 0;
    var ny: i32 = 0;
    if (!node.coords(&nx, &ny)) return null;
    const origin = projection.surfaceToDestination(node, 0, 0);
    const scale = projection.scale(node);
    return .{
        .x = (x - (@as(f64, @floatFromInt(nx)) + origin.x)) * scale,
        .y = (y - (@as(f64, @floatFromInt(ny)) + origin.y)) * scale,
    };
}

fn windowResult(self: *PointerLocator, window: *@import("../Window.zig"), x: f64, y: f64, fallback_x: f64, fallback_y: f64) !QueryResult {
    const identity = self.resolver.resolve(window) orelse return error.UnknownToplevel;
    var result = QueryResult{
        .app_dbus_name = identity.app_dbus_name,
        .toplevel_object_path = identity.toplevel_object_path,
        .pid = identity.pid,
        .rel_x = fallback_x,
        .rel_y = fallback_y,
    };
    const root = window.rootSurface() orelse return result;
    if (rootCoordinates(root, x, y)) |coordinates| {
        result.rel_x = coordinates.x;
        result.rel_y = coordinates.y;
    }
    return result;
}

const CardHit = struct {
    handle: u64,
    source: layout.Rect,
    target: layout.Rect,
};

fn overviewCardHit(x: f64, y: f64) ?CardHit {
    const overview = &server.overview;
    if (!overview.active()) return null;
    for (overview.entries.items) |entry| {
        const target = entry.current_rect;
        const clip = entry.clip_rect;
        if (target.width <= 0 or target.height <= 0) continue;
        if (clip.width > 0 and clip.height > 0 and
            (x < @as(f64, @floatFromInt(clip.x)) or
                y < @as(f64, @floatFromInt(clip.y)) or
                x >= @as(f64, @floatFromInt(clip.right())) or
                y >= @as(f64, @floatFromInt(clip.bottom())))) continue;
        if (x < @as(f64, @floatFromInt(target.x)) or
            y < @as(f64, @floatFromInt(target.y)) or
            x >= @as(f64, @floatFromInt(target.right())) or
            y >= @as(f64, @floatFromInt(target.bottom()))) continue;
        if (entry.source_rect.width <= 0 or entry.source_rect.height <= 0) continue;
        return .{ .handle = entry.handle, .source = entry.source_rect, .target = target };
    }
    return null;
}

fn cardSourcePoint(hit: CardHit, x: f64, y: f64) struct { x: f64, y: f64, local_x: f64, local_y: f64 } {
    const fx = (x - @as(f64, @floatFromInt(hit.target.x))) /
        @as(f64, @floatFromInt(hit.target.width));
    const fy = (y - @as(f64, @floatFromInt(hit.target.y))) /
        @as(f64, @floatFromInt(hit.target.height));
    return .{
        .x = @as(f64, @floatFromInt(hit.source.x)) + fx * @as(f64, @floatFromInt(hit.source.width)),
        .y = @as(f64, @floatFromInt(hit.source.y)) + fy * @as(f64, @floatFromInt(hit.source.height)),
        .local_x = fx * @as(f64, @floatFromInt(hit.source.width)),
        .local_y = fy * @as(f64, @floatFromInt(hit.source.height)),
    };
}

fn overviewResult(self: *PointerLocator, x: f64, y: f64) !?QueryResult {
    const hit = overviewCardHit(x, y) orelse return null;
    const ref: @import("../Window.zig").Ref = @bitCast(hit.handle);
    const window = ref.get() orelse return null;
    const source = cardSourcePoint(hit, x, y);
    return try self.windowResult(window, source.x, source.y, source.local_x, source.local_y);
}

fn surfaceResult(self: *PointerLocator, surface: *wlr.Surface, x: f64, y: f64) !QueryResult {
    const pid = surfacePid(surface);
    if (pid <= 0) return error.UnknownToplevel;
    const identity = self.resolver.resolvePid(pid);
    const coordinates = rootCoordinates(surface.getRootSurface(), x, y) orelse return error.UnknownToplevel;
    return .{
        .app_dbus_name = identity.app_dbus_name,
        .toplevel_object_path = identity.toplevel_object_path,
        .pid = identity.pid,
        .rel_x = coordinates.x,
        .rel_y = coordinates.y,
    };
}

pub fn query(self: *PointerLocator, x: f64, y: f64) !QueryResult {
    if (try self.overviewResult(x, y)) |result| return result;
    const hit = server.scene.at(x, y);
    if (hit) |result| {
        if (result.data == .window) {
            // Window-owned popups are distinct client surfaces without their
            // own toplevel identity. Resolve them as application+PID using
            // their own root surface instead of attributing the parent
            // toplevel path or coordinates. Subsurfaces share the toplevel
            // root and keep resolving through the owning window.
            if (result.surface) |surface| {
                if (result.data.window.rootSurface()) |root| {
                    if (surface.getRootSurface() != root) return self.surfaceResult(surface, x, y);
                }
            }
            return self.windowResult(result.data.window, x, y, result.sx, result.sy);
        }
        // Drag icons are input-inert decorations, not interactive accessible
        // objects. Override-redirect X11 surfaces do not have a trustworthy
        // Wayland-client PID for AT-SPI identity resolution.
        if (result.data == .drag_icon) return desktopResult(x, y);
        if (result.data == .override_redirect) return error.UnknownToplevel;
        if (result.surface) |surface| return self.surfaceResult(surface, x, y);
    }
    // No client surface: the desktop/shell origin is the layout origin.
    return desktopResult(x, y);
}

pub fn queryAndArm(self: *PointerLocator, sender: [:0]const u8) !QueryResult {
    const seat = server.input_manager.defaultSeat();
    const result = try self.query(seat.cursor.wlr_cursor.x, seat.cursor.wlr_cursor.y);
    try self.arm(sender);
    return result;
}

pub fn invalidate(self: *PointerLocator, ref: @import("../Window.zig").Ref) void {
    self.resolver.invalidate(ref);
}

test "overview card coordinates map into represented window space" {
    const hit = CardHit{
        .handle = 1,
        .source = .{ .x = 100, .y = 200, .width = 1000, .height = 500 },
        .target = .{ .x = 0, .y = 0, .width = 200, .height = 100 },
    };
    const point = cardSourcePoint(hit, 50, 25);
    try std.testing.expectEqual(@as(f64, 350), point.x);
    try std.testing.expectEqual(@as(f64, 325), point.y);
    try std.testing.expectEqual(@as(f64, 250), point.local_x);
    try std.testing.expectEqual(@as(f64, 125), point.local_y);
}
