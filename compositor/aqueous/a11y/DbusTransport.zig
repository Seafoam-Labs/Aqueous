// SPDX-License-Identifier: GPL-3.0-only
//! Nonblocking sd-bus transport boundary for the accessibility manager.

const DbusTransport = @This();

const std = @import("std");

pub const Result = c_int;
pub const ok: Result = 0;
pub const access_denied: Result = 1;
pub const limit: Result = 2;
pub const failed: Result = 3;
pub const unknown_toplevel: Result = 4;
pub const unavailable: Result = 5;

pub const Keystroke = extern struct {
    keysym: u32,
    modifier_mask: u32,
};

pub const Method = extern struct {
    sender: ?[*:0]const u8,
    interface_name: ?[*:0]const u8,
    member: ?[*:0]const u8,
    uid: u32,
    pid: i32,
    session: ?[*:0]const u8,
    modifiers: ?[*]const u32,
    modifier_count: usize,
    keystrokes: ?[*]const Keystroke,
    keystroke_count: usize,
};

pub const PointerResult = extern struct {
    app_dbus_name: ?[*:0]const u8 = null,
    toplevel_object_path: ?[*:0]const u8 = null,
    pid: i32 = 0,
    has_pid: bool = false,
    rel_x: f64 = 0,
    rel_y: f64 = 0,
};

pub const MethodFn = *const fn (?*anyopaque, *const Method) callconv(.c) Result;
pub const PointerFn = *const fn (?*anyopaque, [*:0]const u8, *PointerResult) callconv(.c) Result;
pub const SenderGoneFn = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void;
pub const BusLostFn = *const fn (?*anyopaque) callconv(.c) void;
pub const ManagerChangedFn = *const fn (?*anyopaque, bool) callconv(.c) void;
pub const PointerFailedFn = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void;
pub const EventsChangedFn = *const fn (?*anyopaque) callconv(.c) void;

pub const Callbacks = extern struct {
    user: ?*anyopaque,
    method: ?MethodFn,
    pointer: ?PointerFn,
    sender_gone: ?SenderGoneFn,
    bus_lost: ?BusLostFn,
    manager_changed: ?ManagerChangedFn = null,
    /// Required for QueryPointer; a missing hook fails closed.
    pointer_failed: ?PointerFailedFn = null,
    /// Refresh the manager fd source after queued signals are emitted.
    events_changed: ?EventsChangedFn = null,
};

const NativeTransport = opaque {};
extern fn aq_a11y_transport_create(address: ?[*:0]const u8, callbacks: *const Callbacks) ?*NativeTransport;
extern fn aq_a11y_transport_destroy(transport: *NativeTransport) void;
extern fn aq_a11y_transport_start(transport: *NativeTransport) c_int;
extern fn aq_a11y_transport_process(transport: *NativeTransport) c_int;
extern fn aq_a11y_transport_get_fd(transport: *NativeTransport) c_int;
extern fn aq_a11y_transport_get_events(transport: *NativeTransport) c_int;
extern fn aq_a11y_transport_timeout_ms(transport: *NativeTransport, timeout_ms: *c_int) c_int;
extern fn aq_a11y_transport_connected(transport: *NativeTransport) bool;
extern fn aq_a11y_transport_name_owned(transport: *NativeTransport) bool;
extern fn aq_a11y_transport_dropped_signals(transport: *NativeTransport) u64;
extern fn aq_a11y_transport_emit_key(transport: *NativeTransport, destination: [*:0]const u8, released: bool, state: u32, keysym: u32, unichar: u32, keycode: u16) c_int;
extern fn aq_a11y_transport_emit_pointer(transport: *NativeTransport, destination: [*:0]const u8) c_int;

pub const Event = struct {
    released: bool,
    state: u32,
    keysym: u32,
    unichar: u32,
    keycode: u16,
};

ptr: ?*NativeTransport = null,

pub fn create(address: ?[:0]const u8, callbacks: *const Callbacks) !DbusTransport {
    const ptr = aq_a11y_transport_create(if (address) |value| value.ptr else null, callbacks) orelse return error.TransportCreateFailed;
    return .{ .ptr = ptr };
}

pub fn deinit(self: *DbusTransport) void {
    if (self.ptr) |ptr| aq_a11y_transport_destroy(ptr);
    self.ptr = null;
}

pub fn start(self: *DbusTransport) !void {
    const ptr = self.ptr orelse return error.TransportUnavailable;
    const rc = aq_a11y_transport_start(ptr);
    if (rc < 0) return error.TransportStartFailed;
}

pub fn process(self: *DbusTransport) !void {
    const ptr = self.ptr orelse return;
    if (aq_a11y_transport_process(ptr) < 0) return error.TransportProcessFailed;
}

pub fn fd(self: *const DbusTransport) c_int {
    const ptr = self.ptr orelse return -1;
    return aq_a11y_transport_get_fd(ptr);
}

pub const FdEvents = struct { readable: bool = false, writable: bool = false };

pub fn events(self: *const DbusTransport) FdEvents {
    const ptr = self.ptr orelse return .{};
    const mask = aq_a11y_transport_get_events(ptr);
    return .{
        .readable = mask & 1 != 0,
        .writable = mask & 2 != 0,
    };
}

/// Null means that sd-bus has no pending timeout. The returned value is a
/// relative millisecond delay suitable for wl_event_source_timer_update().
pub fn timeoutMs(self: *const DbusTransport) ?c_int {
    const ptr = self.ptr orelse return null;
    var timeout: c_int = -1;
    if (aq_a11y_transport_timeout_ms(ptr, &timeout) == 0) return null;
    return timeout;
}

pub fn connected(self: *const DbusTransport) bool {
    const ptr = self.ptr orelse return false;
    return aq_a11y_transport_connected(ptr);
}

pub fn nameOwned(self: *const DbusTransport) bool {
    const ptr = self.ptr orelse return false;
    return aq_a11y_transport_name_owned(ptr);
}

pub fn droppedSignals(self: *const DbusTransport) u64 {
    const ptr = self.ptr orelse return 0;
    return aq_a11y_transport_dropped_signals(ptr);
}

pub fn emitKey(self: *DbusTransport, destination: [:0]const u8, event: Event) !void {
    const ptr = self.ptr orelse return error.TransportUnavailable;
    const rc = aq_a11y_transport_emit_key(ptr, destination.ptr, event.released, event.state, event.keysym, event.unichar, event.keycode);
    if (rc < 0) return error.SignalBackpressure;
}

pub fn emitPointer(self: *DbusTransport, destination: [:0]const u8) !void {
    const ptr = self.ptr orelse return error.TransportUnavailable;
    if (aq_a11y_transport_emit_pointer(ptr, destination.ptr) < 0) return error.SignalBackpressure;
}
