// SPDX-License-Identifier: GPL-3.0-only
//! Nonblocking AT-SPI discovery boundary.

const AtSpiTransport = @This();

const std = @import("std");

pub const max_apps = 16;
pub const max_candidates_per_app = 16;
pub const max_path = 512;
pub const max_string = 256;
pub const max_bus_name = 256;

pub const Candidate = extern struct {
    path: [max_path]u8,
    name: [max_string]u8,
    app_id: [max_string]u8,
    role: u32,
    has_name: bool,
    has_app_id: bool,
    has_extents: bool,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const Application = extern struct {
    bus_name: [max_bus_name]u8,
    root_path: [max_path]u8,
    app_id: [max_string]u8,
    pid: i32,
    has_pid: bool,
    has_app_id: bool,
    complete: bool,
    candidates: [max_candidates_per_app]Candidate,
    candidate_count: usize,
};

pub const Snapshot = extern struct {
    apps: [max_apps]Application,
    app_count: usize,
    complete: bool,
};

pub const SnapshotFn = *const fn (?*anyopaque, *const Snapshot) callconv(.c) void;
pub const DisconnectedFn = *const fn (?*anyopaque) callconv(.c) void;

pub const Callbacks = extern struct {
    user: ?*anyopaque,
    snapshot: ?SnapshotFn,
    disconnected: ?DisconnectedFn,
};

const NativeTransport = opaque {};
extern fn aq_a11y_atspi_create(session_address: ?[*:0]const u8, atspi_address: ?[*:0]const u8, callbacks: *const Callbacks) ?*NativeTransport;
extern fn aq_a11y_atspi_destroy(transport: *NativeTransport) void;
extern fn aq_a11y_atspi_start(transport: *NativeTransport) c_int;
extern fn aq_a11y_atspi_refresh(transport: *NativeTransport) void;
extern fn aq_a11y_atspi_process(transport: *NativeTransport) c_int;
extern fn aq_a11y_atspi_get_fd(transport: *NativeTransport) c_int;
extern fn aq_a11y_atspi_get_events(transport: *NativeTransport) c_int;
extern fn aq_a11y_atspi_timeout_ms(transport: *NativeTransport, timeout_ms: *c_int) c_int;
extern fn aq_a11y_atspi_connected(transport: *NativeTransport) bool;

pub const FdEvents = struct { readable: bool = false, writable: bool = false };

ptr: ?*NativeTransport = null,

pub fn create(session_address: ?[:0]const u8, atspi_address: ?[:0]const u8, callbacks: *const Callbacks) !AtSpiTransport {
    const ptr = aq_a11y_atspi_create(if (session_address) |value| value.ptr else null, if (atspi_address) |value| value.ptr else null, callbacks) orelse return error.TransportCreateFailed;
    return .{ .ptr = ptr };
}

pub fn deinit(self: *AtSpiTransport) void {
    if (self.ptr) |ptr| aq_a11y_atspi_destroy(ptr);
    self.ptr = null;
}

pub fn start(self: *AtSpiTransport) !void {
    const ptr = self.ptr orelse return error.TransportUnavailable;
    if (aq_a11y_atspi_start(ptr) < 0) return error.TransportStartFailed;
}

pub fn refresh(self: *AtSpiTransport) void {
    if (self.ptr) |ptr| aq_a11y_atspi_refresh(ptr);
}

pub fn process(self: *AtSpiTransport) !void {
    const ptr = self.ptr orelse return;
    if (aq_a11y_atspi_process(ptr) < 0) return error.TransportProcessFailed;
}

pub fn fd(self: *const AtSpiTransport) c_int {
    const ptr = self.ptr orelse return -1;
    return aq_a11y_atspi_get_fd(ptr);
}

pub fn events(self: *const AtSpiTransport) FdEvents {
    const ptr = self.ptr orelse return .{};
    const mask = aq_a11y_atspi_get_events(ptr);
    return .{
        .readable = mask & 1 != 0,
        .writable = mask & 2 != 0,
    };
}

pub fn timeoutMs(self: *const AtSpiTransport) ?c_int {
    const ptr = self.ptr orelse return null;
    var timeout: c_int = -1;
    if (aq_a11y_atspi_timeout_ms(ptr, &timeout) == 0) return null;
    return timeout;
}

pub fn connected(self: *const AtSpiTransport) bool {
    const ptr = self.ptr orelse return false;
    return aq_a11y_atspi_connected(ptr);
}

pub fn bytes(array: []const u8) []const u8 {
    return std.mem.sliceTo(array, 0);
}

test "C snapshot ABI layout remains stable" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1048), @sizeOf(Candidate));
    try std.testing.expectEqual(@as(usize, 17808), @sizeOf(Application));
    try std.testing.expectEqual(@as(usize, 284944), @sizeOf(Snapshot));
    try std.testing.expectEqual(@as(usize, 1032), @offsetOf(Application, "candidates"));
    try std.testing.expectEqual(@as(usize, 17800), @offsetOf(Application, "candidate_count"));
    try std.testing.expectEqual(@as(usize, 284928), @offsetOf(Snapshot, "app_count"));
    try std.testing.expectEqual(@as(usize, 284936), @offsetOf(Snapshot, "complete"));
}
