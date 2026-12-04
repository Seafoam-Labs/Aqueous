// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
//! Private inherited control FD for input-capture acceptance; compiled out of
//! production. Emits through real device ingress, never a public synthetic
//! input endpoint. Modeled on InputActivityTest.zig.
const std = @import("std");
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const server = &@import("main.zig").server;
const util = @import("util.zig");

var control: c_int = -1;
var source: ?*wl.EventSource = null;
var buffer: [4096]u8 = undefined;
var used: usize = 0;
var keyboards: [2]?*wlr.Keyboard = .{ null, null };
var pointer: ?*wlr.Pointer = null;

extern fn wlr_pointer_init(*wlr.Pointer, *const extern struct { name: [*:0]const u8 }, [*:0]const u8) void;
extern fn wlr_pointer_finish(*wlr.Pointer) void;

pub fn start(fd: c_int) !void {
    if (fd < 3) return error.InvalidTestFd;
    control = fd;
    _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFL, @as(u32, @bitCast(std.os.linux.O{ .NONBLOCK = true })));
    _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, 1);
    source = try server.wl_server.getEventLoop().addFd(?*anyopaque, fd, .{ .readable = true }, read, null);
}

pub fn finish() void {
    if (source) |s| s.remove();
    source = null;
    if (control >= 0) _ = std.c.close(control);
    control = -1;
    for (&keyboards) |*slot| if (slot.*) |device| {
        device.finish();
        util.gpa.destroy(device);
        slot.* = null;
    };
    if (pointer) |device| {
        wlr_pointer_finish(device);
        util.gpa.destroy(device);
        pointer = null;
    }
}

fn read(fd: c_int, mask: wl.EventMask, _: ?*anyopaque) c_int {
    if (mask.hangup or mask.@"error") {
        finish();
        return 0;
    }
    const n = std.c.read(fd, buffer[used..].ptr, buffer.len - used);
    if (n <= 0) return 0;
    used += @intCast(n);
    while (std.mem.indexOfScalar(u8, buffer[0..used], '\n')) |end| {
        command(buffer[0..end]) catch {
            const msg = "error\n";
            _ = std.os.linux.sendto(fd, msg.ptr, msg.len, std.os.linux.MSG.NOSIGNAL, null, 0);
            std.mem.copyForwards(u8, &buffer, buffer[end + 1 .. used]);
            used -= end + 1;
            continue;
        };
        const msg = "ok\n";
        _ = std.os.linux.sendto(fd, msg.ptr, msg.len, std.os.linux.MSG.NOSIGNAL, null, 0);
        std.mem.copyForwards(u8, &buffer, buffer[end + 1 .. used]);
        used -= end + 1;
    }
    if (used == buffer.len) finish();
    return 0;
}

fn number(it: *std.mem.TokenIterator(u8, .scalar)) !u32 {
    return std.fmt.parseInt(u32, it.next() orelse return error.Missing, 10);
}

fn signed(it: *std.mem.TokenIterator(u8, .scalar)) !i32 {
    return std.fmt.parseInt(i32, it.next() orelse return error.Missing, 10);
}

fn ensurePointer() !*wlr.Pointer {
    if (pointer == null) {
        const device = try util.gpa.create(wlr.Pointer);
        wlr_pointer_init(device, &.{ .name = "aqueous-capture-test" }, "capture test pointer");
        server.input_manager.defaultSeat().attachNewDevice(&device.base, false);
        pointer = device;
    }
    return pointer.?;
}

fn command(line: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const op = it.next() orelse return error.Missing;
    if (std.mem.eql(u8, op, "owner")) {
        server.input_capture.testOwner(@intCast(try number(&it)));
        return;
    }
    if (std.mem.eql(u8, op, "warp")) {
        const x = try signed(&it);
        const y = try signed(&it);
        server.input_manager.defaultSeat().cursor.warpForPolicy(x, y);
        return;
    }
    if (std.mem.eql(u8, op, "motion")) {
        const dx = try signed(&it);
        const dy = try signed(&it);
        const device = try ensurePointer();
        var event: wlr.Pointer.event.Motion = .{
            .device = &device.base,
            .time_msec = util.msecTimestamp(),
            .delta_x = @floatFromInt(dx),
            .delta_y = @floatFromInt(dy),
            .unaccel_dx = @floatFromInt(dx),
            .unaccel_dy = @floatFromInt(dy),
        };
        device.events.motion.emit(&event);
        return;
    }
    if (std.mem.eql(u8, op, "button")) {
        const code = try number(&it);
        const pressed = try number(&it);
        if (pressed > 1) return error.Invalid;
        const device = try ensurePointer();
        var event: wlr.Pointer.event.Button = .{
            .device = &device.base,
            .time_msec = util.msecTimestamp(),
            .button = code,
            .state = if (pressed == 1) .pressed else .released,
        };
        device.events.button.emit(&event);
        return;
    }
    if (std.mem.eql(u8, op, "key")) {
        const index = try number(&it);
        const code = try number(&it);
        const pressed = try number(&it);
        if (index >= 2 or pressed > 1) return error.Invalid;
        if (keyboards[index] == null) {
            const device = try util.gpa.create(wlr.Keyboard);
            device.init(&.{ .name = "aqueous-capture-test", .led_update = null }, "capture test keyboard");
            _ = device.setKeymap(server.xkb_config.default_keymap);
            server.input_manager.defaultSeat().attachNewDevice(&device.base, index == 1);
            keyboards[index] = device;
        }
        var event: wlr.Keyboard.event.Key = .{
            .time_msec = util.msecTimestamp(),
            .keycode = code,
            .state = if (pressed == 1) .pressed else .released,
            .update_state = true,
        };
        keyboards[index].?.notifyKey(&event);
        return;
    }
    return error.Invalid;
}
