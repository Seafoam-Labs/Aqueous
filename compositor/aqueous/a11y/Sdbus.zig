// SPDX-License-Identifier: GPL-3.0-only
//! Shared direct sd-bus helpers built on the translate-c bindings.
//!
//! Only the `sd_bus_vtable` tables remain in C because translate-c cannot
//! represent their C bitfields or translate the vtable macros.

const std = @import("std");
const linux = std.os.linux;

pub const sdbus = @import("sdbus");

const epoll_in: c_int = @intCast(linux.EPOLL.IN);
const epoll_out: c_int = @intCast(linux.EPOLL.OUT);

pub const FdEvents = struct { readable: bool = false, writable: bool = false };

pub const NameOwnerChanged = struct {
    name: [*:0]const u8,
    old_owner: [*:0]const u8,
    new_owner: [*:0]const u8,
};

pub fn negErr(comptime e: anytype) c_int {
    return -@as(c_int, @intCast(@backingInt(e)));
}

pub fn cString(ptr: [*c]const u8) ?[*:0]const u8 {
    if (@intFromPtr(ptr) == 0) return null;
    return @ptrCast(ptr);
}

pub fn cSlice(ptr: [*c]const u8) []const u8 {
    const value = cString(ptr) orelse return "";
    return std.mem.span(value);
}

pub fn createClient(address: [*:0]const u8, method_timeout_usec: u64) ?*sdbus.sd_bus {
    var bus: ?*sdbus.sd_bus = null;
    if (sdbus.sd_bus_new(&bus) < 0) return null;
    const handle = bus orelse return null;
    if (sdbus.sd_bus_set_address(handle, address) < 0) {
        _ = sdbus.sd_bus_unref(handle);
        return null;
    }
    if (sdbus.sd_bus_set_bus_client(handle, 1) < 0) {
        _ = sdbus.sd_bus_unref(handle);
        return null;
    }
    if (method_timeout_usec > 0 and
        sdbus.sd_bus_set_method_call_timeout(handle, method_timeout_usec) < 0)
    {
        _ = sdbus.sd_bus_unref(handle);
        return null;
    }
    return handle;
}

pub fn openClient(address: [*:0]const u8, method_timeout_usec: u64) ?*sdbus.sd_bus {
    const handle = createClient(address, method_timeout_usec) orelse return null;
    if (sdbus.sd_bus_start(handle) < 0) {
        closeUnref(handle);
        return null;
    }
    return handle;
}

pub fn closeUnref(handle: *sdbus.sd_bus) void {
    _ = sdbus.sd_bus_close_unref(handle);
}

pub fn events(handle: *sdbus.sd_bus) FdEvents {
    var mask = sdbus.sd_bus_get_events(handle);
    if (mask < 0) mask = 0;
    var queued: u64 = 0;
    if (sdbus.sd_bus_get_n_queued_write(handle, &queued) >= 0 and queued > 0)
        mask |= epoll_out;
    return .{
        .readable = mask & epoll_in != 0,
        .writable = mask & epoll_out != 0,
    };
}

pub fn getUniqueName(handle: *sdbus.sd_bus, result: *?[*:0]const u8) c_int {
    var name: [*c]const u8 = null;
    const r = sdbus.sd_bus_get_unique_name(handle, &name);
    result.* = if (r >= 0) cString(name) else null;
    return r;
}

pub fn readNameOwnerChanged(message: ?*sdbus.sd_bus_message, rewind: bool) ?NameOwnerChanged {
    const m = message orelse return null;
    if (rewind and sdbus.sd_bus_message_rewind(m, 1) < 0) return null;
    var name: [*c]const u8 = null;
    var old_owner: [*c]const u8 = null;
    var new_owner: [*c]const u8 = null;
    if (sdbus.sd_bus_message_read(m, "sss", &name, &old_owner, &new_owner) < 0)
        return null;
    return .{
        .name = cString(name) orelse return null,
        .old_owner = cString(old_owner) orelse return null,
        .new_owner = cString(new_owner) orelse return null,
    };
}
