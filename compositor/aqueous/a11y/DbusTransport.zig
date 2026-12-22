// SPDX-License-Identifier: GPL-3.0-only
//! Nonblocking accessibility-manager D-Bus state machine.
//!
//! sd-bus is called directly through the translate-c bindings. Only the
//! manager vtable tables remain in C because translate-c cannot represent
//! their C bitfields or translate the vtable macros. Name ownership, sender
//! authorization state, pending replies, backpressure, and recovery policy
//! live here.

const DbusTransport = @This();

const std = @import("std");
const linux = std.os.linux;
const Sdbus = @import("Sdbus.zig");
const sdbus = Sdbus.sdbus;

const log = std.log.scoped(.a11y);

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
    sender: ?[*:0]const u8 = null,
    interface_name: ?[*:0]const u8 = null,
    member: ?[*:0]const u8 = null,
    uid: u32 = 0,
    pid: i32 = 0,
    session: ?[*:0]const u8 = null,
    modifiers: ?[*]const u32 = null,
    modifier_count: usize = 0,
    keystrokes: ?[*]const Keystroke = null,
    keystroke_count: usize = 0,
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

pub const Event = struct {
    released: bool,
    state: u32,
    keysym: u32,
    unichar: u32,
    keycode: u16,
};

pub const FdEvents = Sdbus.FdEvents;

const max_messages = 32;
const max_queued_writes = 64;
const max_modifiers = 16;
const max_keystrokes = 32;
const max_pending_calls = 16;
const credential_timeout_usec: u64 = 500000;
const session_max = 256;

const manager_name = "org.freedesktop.a11y.Manager";
const manager_path = "/org/freedesktop/a11y/Manager";
const keyboard_interface = "org.freedesktop.a11y.KeyboardMonitor";
const pointer_interface = "org.freedesktop.a11y.PointerLocator";
const dbus_name = "org.freedesktop.DBus";
const dbus_path = "/org/freedesktop/DBus";
const name_owner_rule = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'";

const name_reply_primary_owner: u32 = 1;
const name_reply_already_owner: u32 = 4;
const name_status_ok: c_int = 0;
const name_status_error: c_int = 1;
const name_status_malformed: c_int = 2;

fn negErr(comptime e: anytype) c_int {
    return Sdbus.negErr(e);
}

const eagain = negErr(linux.E.AGAIN);
const ebusy = negErr(linux.E.BUSY);
const econnreset = negErr(linux.E.CONNRESET);
const einval = negErr(linux.E.INVAL);
const eio = negErr(linux.E.IO);
const enobufs = negErr(linux.E.NOBUFS);
const enotconn = negErr(linux.E.NOTCONN);
const enxio = negErr(linux.E.NXIO);
const eshutdown = negErr(linux.E.SHUTDOWN);

const KeyGrabsResult = enum { ok, limit, failed };

const VtableMethodFn = *const fn (?*anyopaque, ?*sdbus.sd_bus_message, c_int) callconv(.c) c_int;
const VtableContext = extern struct {
    user: ?*anyopaque,
    callback: ?VtableMethodFn,
};

extern fn aq_a11y_vtables_register(bus: ?*sdbus.sd_bus, context: *VtableContext, keyboard_slot: *?*sdbus.sd_bus_slot, pointer_slot: *?*sdbus.sd_bus_slot) c_int;
extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

const PendingCall = struct {
    transport: ?*State = null,
    message: ?*sdbus.sd_bus_message = null,
    credentials_slot: ?*sdbus.sd_bus_slot = null,
    call: Method = .{},
    modifiers: [max_modifiers]u32 = @splat(0),
    keystrokes: [max_keystrokes]Keystroke = @splat(.{ .keysym = 0, .modifier_mask = 0 }),
    session: [session_max]u8 = @splat(0),
    uid: u32 = 0,
    pid: i32 = 0,
    process_fd: i32 = -1,
    credential_result: Result = failed,
    have_uid: bool = false,
    have_pid: bool = false,
    is_pointer: bool = false,
    active: bool = false,
    done: bool = false,
    cancelled: bool = false,
};

const State = struct {
    bus: ?*sdbus.sd_bus = null,
    keyboard_slot: ?*sdbus.sd_bus_slot = null,
    pointer_slot: ?*sdbus.sd_bus_slot = null,
    manager_match: ?*sdbus.sd_bus_slot = null,
    sender_match: ?*sdbus.sd_bus_slot = null,
    name_slot: ?*sdbus.sd_bus_slot = null,
    vtable_context: VtableContext,
    callbacks: Callbacks,
    own_name: ?[*:0]const u8 = null,
    owner_uid: u32 = 0,
    connected: bool = false,
    needs_start: bool = false,
    name_owned: bool = false,
    bus_lost_notified: bool = false,
    starting: bool = false,
    destroying: bool = false,
    name_request_pending: bool = false,
    name_retry_when_free: bool = false,
    name_retry_requested: bool = false,
    match_failed: bool = false,
    dropped_signals: u64 = 0,
    pending: [max_pending_calls]PendingCall = @splat(.{}),

    fn destroy(self: *State) void {
        self.destroying = true;
        self.connected = false;
        self.name_owned = false;
        self.disposeAllPending();
        self.releaseSlots();
        self.callbacks.user = null;
        if (self.bus) |bus| {
            Sdbus.closeUnref(bus);
            self.bus = null;
        }
        self.own_name = null;
    }

    fn pendingDispose(p: *PendingCall) void {
        const credentials_slot = p.credentials_slot;
        const message = p.message;
        const process_fd = p.process_fd;
        // Invalidate callback userdata before dropping the slot reference.
        p.* = .{};
        if (credentials_slot) |slot| _ = sdbus.sd_bus_slot_unref(slot);
        if (process_fd >= 0) _ = linux.close(process_fd);
        if (message) |m| _ = sdbus.sd_bus_message_unref(m);
    }

    fn disposeAllPending(self: *State) void {
        for (&self.pending) |*p| {
            if (p.active) pendingDispose(p);
        }
    }

    fn cancelAllPending(self: *State) void {
        for (&self.pending) |*p| {
            if (!p.active) continue;
            p.cancelled = true;
            p.done = true;
        }
    }

    fn cancelPendingSender(self: *State, sender: []const u8) void {
        for (&self.pending) |*p| {
            if (!p.active) continue;
            const call_sender = p.call.sender orelse continue;
            if (std.mem.eql(u8, std.mem.span(call_sender), sender)) {
                p.cancelled = true;
                p.done = true;
            }
        }
    }

    fn releaseSlots(self: *State) void {
        if (self.keyboard_slot) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.keyboard_slot = null;
        }
        if (self.pointer_slot) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.pointer_slot = null;
        }
        if (self.manager_match) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.manager_match = null;
        }
        if (self.sender_match) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.sender_match = null;
        }
        if (self.name_slot) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.name_slot = null;
        }
        self.name_request_pending = false;
        self.name_retry_requested = false;
    }

    fn notifyNameLost(self: *State) void {
        self.name_owned = false;
        self.cancelAllPending();
        if (!self.bus_lost_notified) {
            self.bus_lost_notified = true;
            if (self.callbacks.bus_lost) |cb| cb(self.callbacks.user);
        }
    }

    fn notifyBusLost(self: *State) void {
        self.connected = false;
        self.notifyNameLost();
    }

    fn setNameOwned(self: *State, owned: bool) void {
        const was_owned = self.name_owned;
        self.name_owned = owned;
        if (was_owned == owned) return;
        if (!owned) {
            // A replacement and a disappearance both revoke the old manager's
            // state. Keep the connection and matches so a later acquisition can
            // be reported to the manager.
            self.cancelAllPending();
            if (self.callbacks.manager_changed) |cb| {
                cb(self.callbacks.user, false);
            } else {
                self.notifyNameLost();
            }
        } else {
            self.bus_lost_notified = false;
            if (self.callbacks.manager_changed) |cb| cb(self.callbacks.user, true);
        }
    }

    fn startNameRequest(self: *State) c_int {
        const bus = self.bus orelse return enotconn;
        if (!self.connected or self.destroying) return enotconn;
        if (self.name_request_pending or self.name_slot != null) return 0;
        self.name_request_pending = true;
        self.name_slot = null;
        const r = sdbus.sd_bus_request_name_async(
            bus,
            &self.name_slot,
            manager_name,
            @intCast(sdbus.SD_BUS_NAME_ALLOW_REPLACEMENT),
            nameReplyCallback,
            self,
        );
        if (r < 0) {
            if (self.name_slot) |slot| {
                _ = sdbus.sd_bus_slot_unref(slot);
                self.name_slot = null;
            }
            self.name_request_pending = false;
        }
        return r;
    }

    fn serviceNameRequest(self: *State) void {
        if (self.name_slot != null and !self.name_request_pending) {
            _ = sdbus.sd_bus_slot_unref(self.name_slot.?);
            self.name_slot = null;
        }
        if (!self.name_retry_requested or !self.connected or self.destroying or
            self.name_owned or self.name_request_pending) return;
        self.name_retry_requested = false;
        const r = self.startNameRequest();
        if (r < 0) log.warn("aqueous a11y transport could not request {s}: errno={d}", .{ manager_name, -r });
    }

    fn replyError(self: *State, message: ?*sdbus.sd_bus_message, result: Result) c_int {
        _ = self;
        const m = message orelse return einval;
        const info: struct { name: [*:0]const u8, text: [*:0]const u8 } = switch (result) {
            access_denied => .{ .name = "org.freedesktop.DBus.Error.AccessDenied", .text = "Access denied" },
            limit => .{ .name = "org.freedesktop.DBus.Error.LimitsExceeded", .text = "Accessibility request limit exceeded" },
            unknown_toplevel => .{ .name = "org.freedesktop.a11y.UnknownToplevel", .text = "Cannot get client a11y information" },
            unavailable => .{ .name = "org.freedesktop.DBus.Error.ServiceUnknown", .text = "Accessibility manager is unavailable" },
            else => .{ .name = "org.freedesktop.DBus.Error.Failed", .text = "Accessibility request failed" },
        };
        return sdbus.sd_bus_reply_method_errorf(m, info.name, "%s", info.text);
    }

    fn lookupSession(self: *State, p: *PendingCall) void {
        _ = self;
        if (p.process_fd < 0) return;
        // The broker supplied a pidfd, so this local logind lookup cannot be
        // redirected by PID reuse. UID/PID are cross-checked against the broker
        // result before the session is exposed to the manager.
        var creds: ?*sdbus.sd_bus_creds = null;
        const mask: u64 = @intCast(sdbus.SD_BUS_CREDS_PID | sdbus.SD_BUS_CREDS_UID | sdbus.SD_BUS_CREDS_SESSION);
        if (sdbus.sd_bus_creds_new_from_pidfd(&creds, p.process_fd, mask) < 0) return;
        defer if (creds) |value| {
            _ = sdbus.sd_bus_creds_unref(value);
        };
        var local_pid: sdbus.pid_t = 0;
        var local_uid: sdbus.uid_t = 0;
        var session_c: [*c]const u8 = null;
        if (sdbus.sd_bus_creds_get_pid(creds, &local_pid) < 0 or local_pid != p.pid) return;
        if (sdbus.sd_bus_creds_get_uid(creds, &local_uid) < 0 or
            @as(u32, @intCast(local_uid)) != p.uid) return;
        if (sdbus.sd_bus_creds_get_session(creds, &session_c) < 0) return;
        const session = Sdbus.cString(session_c) orelse return;
        const slice = std.mem.span(session);
        if (slice.len == 0 or slice.len >= p.session.len) return;
        @memcpy(p.session[0..slice.len], slice);
        p.session[slice.len] = 0;
        p.call.session = @ptrCast(&p.session);
    }

    fn replyPointer(self: *State, p: *PendingCall, result: *const PointerResult) c_int {
        const bus = self.bus orelse return einval;
        const call = p.message orelse return einval;
        var reply: ?*sdbus.sd_bus_message = null;
        var r = sdbus.sd_bus_message_new_method_return(call, &reply);
        if (r >= 0) r = sdbus.sd_bus_message_open_container(reply, 'a', "{sv}");
        if (r >= 0) {
            if (result.app_dbus_name) |value|
                r = appendVariantString(reply, "app-dbus-name", "s", value);
        }
        if (r >= 0) {
            if (result.toplevel_object_path) |value|
                r = appendVariantString(reply, "toplevel-object-path", "o", value);
        }
        if (r >= 0 and result.has_pid) r = appendVariantPid(reply, result.pid);
        if (r >= 0) r = sdbus.sd_bus_message_close_container(reply);
        if (r >= 0) r = sdbus.sd_bus_message_append(reply, "dd", result.rel_x, result.rel_y);
        if (r >= 0) r = sdbus.sd_bus_send(bus, reply, null);
        if (reply) |message| _ = sdbus.sd_bus_message_unref(message);
        return if (r < 0) r else 1;
    }

    fn finalizePending(self: *State, p: *PendingCall) void {
        if (p.credential_result != ok) {
            _ = self.replyError(p.message, p.credential_result);
            return;
        }
        if (!p.have_uid or !p.have_pid or p.pid <= 0 or p.uid != self.owner_uid) {
            _ = self.replyError(p.message, access_denied);
            return;
        }
        p.call.uid = p.uid;
        p.call.pid = p.pid;
        self.lookupSession(p);

        const method_cb = self.callbacks.method orelse {
            _ = self.replyError(p.message, failed);
            return;
        };

        if (p.is_pointer) {
            // Arming without a cancellation hook could leave a requester behind
            // when reply construction or sending fails.
            if (self.callbacks.pointer == null or self.callbacks.pointer_failed == null) {
                _ = self.replyError(p.message, failed);
                return;
            }
            const allowed = method_cb(self.callbacks.user, &p.call);
            if (allowed != ok) {
                _ = self.replyError(p.message, allowed);
                return;
            }
            const sender = p.call.sender orelse {
                _ = self.replyError(p.message, failed);
                return;
            };
            var result = PointerResult{};
            const queried = self.callbacks.pointer.?(self.callbacks.user, sender, &result);
            if (queried != ok) {
                _ = self.replyError(p.message, queried);
                return;
            }
            const reply = self.replyPointer(p, &result);
            if (reply < 0) {
                if (self.callbacks.pointer_failed) |cb| cb(self.callbacks.user, sender);
            }
            return;
        }

        const result = method_cb(self.callbacks.user, &p.call);
        if (result != ok) {
            _ = self.replyError(p.message, result);
            return;
        }
        if (p.message) |message| _ = sdbus.sd_bus_reply_method_return(message, null);
    }

    fn reapPending(self: *State) void {
        for (&self.pending) |*p| {
            if (!p.active or (!p.done and !p.cancelled)) continue;
            if (!p.cancelled and !self.destroying and self.connected and self.name_owned)
                self.finalizePending(p);
            pendingDispose(p);
        }
    }

    fn startPending(self: *State, message: ?*sdbus.sd_bus_message, is_pointer: bool) c_int {
        const m = message orelse return self.replyError(null, failed);
        const sender = Sdbus.cString(sdbus.sd_bus_message_get_sender(m)) orelse return self.replyError(m, failed);
        if (sender[0] != ':') return self.replyError(m, failed);
        const member = Sdbus.cString(sdbus.sd_bus_message_get_member(m)) orelse return self.replyError(m, failed);
        if (is_pointer and (self.callbacks.pointer == null or self.callbacks.pointer_failed == null))
            return self.replyError(m, failed);

        var pending: ?*PendingCall = null;
        for (&self.pending) |*candidate| {
            if (!candidate.active) {
                pending = candidate;
                break;
            }
        }
        const p = pending orelse return self.replyError(m, limit);

        p.* = .{
            .transport = self,
            .active = true,
            .is_pointer = is_pointer,
            .credential_result = failed,
            .process_fd = -1,
        };
        p.message = sdbus.sd_bus_message_ref(m);
        p.call = .{
            .sender = sender,
            .interface_name = if (is_pointer) pointer_interface else keyboard_interface,
            .member = member,
            .uid = 0,
            .pid = 0,
            .session = null,
            .modifiers = null,
            .modifier_count = 0,
            .keystrokes = null,
            .keystroke_count = 0,
        };

        if (!is_pointer and std.mem.eql(u8, std.mem.span(member), "SetKeyGrabs")) {
            var modifier_count: usize = 0;
            var keystroke_count: usize = 0;
            const status = readKeyGrabs(
                m,
                p.modifiers[0..],
                &modifier_count,
                p.keystrokes[0..],
                &keystroke_count,
            );
            if (status == .limit) {
                pendingDispose(p);
                return self.replyError(m, limit);
            }
            if (status != .ok) {
                pendingDispose(p);
                return self.replyError(m, failed);
            }
            p.call.modifiers = p.modifiers[0..].ptr;
            p.call.modifier_count = modifier_count;
            p.call.keystrokes = p.keystrokes[0..].ptr;
            p.call.keystroke_count = keystroke_count;
        }

        // Authorization identity is obtained asynchronously from the broker.
        // Never use synchronous sender credential or privilege queries here:
        // they can call the bus daemon from inside a method handler.
        if (self.bus) |bus| {
            var request: ?*sdbus.sd_bus_message = null;
            var r = sdbus.sd_bus_message_new_method_call(
                bus,
                &request,
                dbus_name,
                dbus_path,
                dbus_name,
                "GetConnectionCredentials",
            );
            if (r >= 0) r = sdbus.sd_bus_message_append(request, "s", sender);
            if (r >= 0) r = sdbus.sd_bus_call_async(
                bus,
                &p.credentials_slot,
                request,
                credentialsReplyCallback,
                p,
                credential_timeout_usec,
            );
            if (request) |msg| _ = sdbus.sd_bus_message_unref(msg);
            if (r < 0) {
                if (p.credentials_slot) |slot| {
                    _ = sdbus.sd_bus_slot_unref(slot);
                    p.credentials_slot = null;
                }
                p.credential_result = failed;
                p.done = true;
            }
        } else {
            p.credential_result = failed;
            p.done = true;
        }
        // The original method reply is deferred until reapPending().
        return 1;
    }

    fn start(self: *State) c_int {
        if (self.bus == null or self.connected or self.starting) return einval;
        self.starting = true;
        if (self.needs_start) {
            const r = sdbus.sd_bus_start(self.bus.?);
            if (r < 0) return self.startFailed(r);
            self.needs_start = false;
        }
        var unique: ?[*:0]const u8 = null;
        const unique_result = Sdbus.getUniqueName(self.bus.?, &unique);
        if (unique_result < 0 or unique == null) {
            const r = if (unique_result >= 0) enotconn else unique_result;
            return self.startFailed(r);
        }
        self.own_name = unique;
        self.connected = true;
        self.name_owned = false;
        self.bus_lost_notified = false;
        self.name_request_pending = false;
        self.name_retry_when_free = false;
        self.name_retry_requested = false;
        self.match_failed = false;

        self.vtable_context = .{ .user = self, .callback = methodCallback };
        self.keyboard_slot = null;
        self.pointer_slot = null;
        var r = aq_a11y_vtables_register(self.bus.?, &self.vtable_context, &self.keyboard_slot, &self.pointer_slot);
        if (r < 0) return self.startFailed(r);

        self.manager_match = null;
        r = sdbus.sd_bus_add_match_async(
            self.bus.?,
            &self.manager_match,
            name_owner_rule,
            managerChangedCallback,
            matchInstalledCallback,
            self,
        );
        if (r < 0) return self.startFailed(r);

        self.sender_match = null;
        r = sdbus.sd_bus_add_match_async(
            self.bus.?,
            &self.sender_match,
            name_owner_rule,
            senderChangedCallback,
            matchInstalledCallback,
            self,
        );
        if (r < 0) return self.startFailed(r);

        r = self.startNameRequest();
        if (r < 0) return self.startFailed(r);
        self.starting = false;
        return 0;
    }

    fn startFailed(self: *State, result: c_int) c_int {
        var r = result;
        if (r >= 0) r = eio;
        self.connected = false;
        self.name_owned = false;
        self.own_name = null;
        self.disposeAllPending();
        self.releaseSlots();
        self.name_retry_when_free = false;
        self.match_failed = false;
        self.starting = false;
        log.warn("aqueous a11y transport start failed: errno={d}", .{-r});
        return r;
    }

    fn process(self: *State) c_int {
        if (!self.connected or self.bus == null) return 0;
        const bus = self.bus.?;
        var i: usize = 0;
        while (i < max_messages) : (i += 1) {
            var message: ?*sdbus.sd_bus_message = null;
            const r = sdbus.sd_bus_process(bus, &message);
            if (message) |m| _ = sdbus.sd_bus_message_unref(m);
            if (r < 0) {
                if (r == eagain) {
                    self.serviceNameRequest();
                    self.reapPending();
                    return 0;
                }
                self.connected = false;
                self.cancelAllPending();
                self.reapPending();
                self.releaseSlots();
                self.notifyBusLost();
                return r;
            }
            if (self.match_failed) {
                self.match_failed = false;
                log.warn("aqueous a11y transport could not install manager matches", .{});
                self.connected = false;
                self.cancelAllPending();
                self.reapPending();
                self.releaseSlots();
                self.notifyBusLost();
                return econnreset;
            }
            self.serviceNameRequest();
            self.reapPending();
            if (r == 0) break;
        }
        self.serviceNameRequest();
        self.reapPending();
        return 0;
    }

    fn sendSignal(self: *State, destination: [:0]const u8, is_pointer: bool, event: Event) c_int {
        const bus = self.bus orelse return eshutdown;
        if (!self.connected or !self.name_owned or destination.len == 0) return eshutdown;
        var queued: u64 = 0;
        if (sdbus.sd_bus_get_n_queued_write(bus, &queued) >= 0 and queued >= max_queued_writes) {
            self.dropped_signals += 1;
            return ebusy;
        }
        var message: ?*sdbus.sd_bus_message = null;
        var r: c_int = undefined;
        if (is_pointer) {
            r = sdbus.sd_bus_message_new_signal_to(
                bus,
                &message,
                destination.ptr,
                manager_path,
                pointer_interface,
                "PointerPositionChanged",
            );
        } else {
            r = sdbus.sd_bus_message_new_signal_to(
                bus,
                &message,
                destination.ptr,
                manager_path,
                keyboard_interface,
                "KeyEvent",
            );
            if (r >= 0) r = sdbus.sd_bus_message_append(
                message,
                "buuuq",
                @as(c_int, @intFromBool(event.released)),
                @as(c_uint, event.state),
                @as(c_uint, event.keysym),
                @as(c_uint, event.unichar),
                @as(c_int, event.keycode),
            );
        }
        if (r >= 0) r = sdbus.sd_bus_send(bus, message, null);
        if (message) |msg| _ = sdbus.sd_bus_message_unref(msg);
        if (r == enobufs) self.dropped_signals += 1;
        if (r >= 0) {
            if (self.callbacks.events_changed) |cb| cb(self.callbacks.user);
        }
        return r;
    }
};

fn duplicateFd(descriptor: c_int) c_int {
    return fcntl(descriptor, @intCast(linux.F.DUPFD_CLOEXEC), @as(c_int, 3));
}

fn readKeyGrabs(
    message: ?*sdbus.sd_bus_message,
    modifiers: []u32,
    modifier_count: *usize,
    keystrokes: []Keystroke,
    keystroke_count: *usize,
) KeyGrabsResult {
    modifier_count.* = 0;
    keystroke_count.* = 0;
    var r = sdbus.sd_bus_message_enter_container(message, 'a', "u");
    if (r < 0) return .failed;
    while (true) {
        var modifier: u32 = 0;
        r = sdbus.sd_bus_message_read(message, "u", &modifier);
        if (r < 0) {
            _ = sdbus.sd_bus_message_exit_container(message);
            return .failed;
        }
        if (r == 0) break;
        if (modifier_count.* >= modifiers.len) {
            _ = sdbus.sd_bus_message_exit_container(message);
            return .limit;
        }
        modifiers[modifier_count.*] = modifier;
        modifier_count.* += 1;
    }
    r = sdbus.sd_bus_message_exit_container(message);
    if (r < 0) return .failed;
    r = sdbus.sd_bus_message_enter_container(message, 'a', "(uu)");
    if (r < 0) return .failed;
    while (true) {
        var keysym: u32 = 0;
        var mask: u32 = 0;
        r = sdbus.sd_bus_message_read(message, "(uu)", &keysym, &mask);
        if (r < 0) {
            _ = sdbus.sd_bus_message_exit_container(message);
            return .failed;
        }
        if (r == 0) break;
        if (keystroke_count.* >= keystrokes.len) {
            _ = sdbus.sd_bus_message_exit_container(message);
            return .limit;
        }
        keystrokes[keystroke_count.*] = .{ .keysym = keysym, .modifier_mask = mask };
        keystroke_count.* += 1;
    }
    r = sdbus.sd_bus_message_exit_container(message);
    if (r < 0) return .failed;
    return .ok;
}

fn readCredentials(
    message: ?*sdbus.sd_bus_message,
    uid: *u32,
    have_uid: *bool,
    pid: *u32,
    have_pid: *bool,
    process_fd: *i32,
) bool {
    var r = sdbus.sd_bus_message_enter_container(message, 'a', "{sv}");
    if (r < 0) return false;
    while (true) {
        r = sdbus.sd_bus_message_enter_container(message, 'e', "sv");
        if (r == 0 or r == enxio) break;
        if (r < 0) return false;
        var key_c: [*c]const u8 = null;
        r = sdbus.sd_bus_message_read(message, "s", &key_c);
        if (r <= 0) return false;
        const key = Sdbus.cSlice(key_c);
        if (std.mem.eql(u8, key, "UnixUserID")) {
            var value: u32 = 0;
            r = sdbus.sd_bus_message_read(message, "v", "u", &value);
            if (r <= 0) return false;
            uid.* = value;
            have_uid.* = true;
        } else if (std.mem.eql(u8, key, "ProcessID")) {
            var value: u32 = 0;
            r = sdbus.sd_bus_message_read(message, "v", "u", &value);
            if (r <= 0) return false;
            if (value == 0 or value > std.math.maxInt(i32)) return false;
            pid.* = value;
            have_pid.* = true;
        } else if (std.mem.eql(u8, key, "ProcessFD")) {
            var process_descriptor: c_int = -1;
            r = sdbus.sd_bus_message_read(message, "v", "h", &process_descriptor);
            if (r <= 0) return false;
            if (process_descriptor >= 0) {
                const duplicate = duplicateFd(process_descriptor);
                if (duplicate >= 0) {
                    if (process_fd.* >= 0) _ = linux.close(process_fd.*);
                    process_fd.* = duplicate;
                }
            }
        } else {
            r = sdbus.sd_bus_message_skip(message, "v");
            if (r < 0) return false;
        }
        r = sdbus.sd_bus_message_exit_container(message);
        if (r < 0) return false;
    }
    r = sdbus.sd_bus_message_exit_container(message);
    if (r < 0) return false;
    return have_uid.* and have_pid.*;
}

fn appendVariantString(
    reply: ?*sdbus.sd_bus_message,
    key: [*:0]const u8,
    signature: [*:0]const u8,
    value: [*:0]const u8,
) c_int {
    var r = sdbus.sd_bus_message_open_container(reply, 'e', "sv");
    if (r < 0) return r;
    r = sdbus.sd_bus_message_append(reply, "s", key);
    if (r >= 0) r = sdbus.sd_bus_message_open_container(reply, 'v', signature);
    if (r >= 0) r = sdbus.sd_bus_message_append(reply, signature, value);
    if (r >= 0) r = sdbus.sd_bus_message_close_container(reply);
    if (r >= 0) r = sdbus.sd_bus_message_close_container(reply);
    return r;
}

fn appendVariantPid(reply: ?*sdbus.sd_bus_message, pid: i32) c_int {
    var r = sdbus.sd_bus_message_open_container(reply, 'e', "sv");
    if (r < 0) return r;
    r = sdbus.sd_bus_message_append(reply, "s", "pid");
    if (r >= 0) r = sdbus.sd_bus_message_open_container(reply, 'v', "i");
    if (r >= 0) r = sdbus.sd_bus_message_append(reply, "i", @as(c_int, @intCast(pid)));
    if (r >= 0) r = sdbus.sd_bus_message_close_container(reply);
    if (r >= 0) r = sdbus.sd_bus_message_close_container(reply);
    return r;
}

fn monotonicMicroseconds() u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = std.Io.Clock.awake.now(io).toMicroseconds();
    return if (now < 0) 0 else @intCast(now);
}

fn methodCallback(user: ?*anyopaque, message: ?*sdbus.sd_bus_message, is_pointer: c_int) callconv(.c) c_int {
    const self: *State = @ptrCast(@alignCast(user orelse return failed));
    if (!self.connected or !self.name_owned) return self.replyError(message, unavailable);
    return self.startPending(message, is_pointer != 0);
}

fn managerChangedCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    if (self.starting or self.destroying) return 0;
    const changed_info = Sdbus.readNameOwnerChanged(message, true) orelse return 0;
    const changed = std.mem.span(changed_info.name);
    if (!std.mem.eql(u8, changed, manager_name)) return 0;
    const new_slice = std.mem.span(changed_info.new_owner);
    const own_slice = if (self.own_name) |own| std.mem.span(own) else "";
    const now_owned = own_slice.len != 0 and new_slice.len != 0 and std.mem.eql(u8, new_slice, own_slice);
    if (!now_owned and new_slice.len == 0 and self.name_retry_when_free and !self.name_request_pending)
        self.name_retry_requested = true;
    self.setNameOwned(now_owned);
    return 0;
}

fn senderChangedCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    if (self.starting or self.destroying) return 0;
    const changed_info = Sdbus.readNameOwnerChanged(message, true) orelse return 0;
    const name_ptr = changed_info.name;
    const changed = std.mem.span(name_ptr);
    const old_slice = std.mem.span(changed_info.old_owner);
    const new_slice = std.mem.span(changed_info.new_owner);
    // Only a unique name's own disappearance/replacement revokes a sender.
    // A well-known name changing owners does not disconnect its old peer.
    if (changed.len == 0 or changed[0] != ':' or
        !std.mem.eql(u8, changed, old_slice) or std.mem.eql(u8, old_slice, new_slice)) return 0;
    self.cancelPendingSender(changed);
    if (self.callbacks.sender_gone) |cb| cb(self.callbacks.user, name_ptr);
    return 0;
}

fn matchInstalledCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    if (self.destroying) return 0;
    if (message == null or sdbus.sd_bus_message_is_method_error(message, null) != 0)
        self.match_failed = true;
    return 0;
}

fn nameReplyCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    if (self.destroying) return 0;
    self.name_request_pending = false;
    if (!self.connected) return 0;

    var status = name_status_error;
    var reply: u32 = 0;
    if (message != null and sdbus.sd_bus_message_is_method_error(message, null) == 0) {
        if (sdbus.sd_bus_message_read(message, "u", &reply) >= 0)
            status = name_status_ok
        else
            status = name_status_malformed;
    }

    var acquired = false;
    if (status == name_status_ok) {
        acquired = reply == name_reply_primary_owner or reply == name_reply_already_owner;
        if (!acquired) log.warn(
            "aqueous a11y transport name request {s}: reply={d}; waiting for name release",
            .{ manager_name, reply },
        );
    } else if (status == name_status_malformed) {
        log.warn("aqueous a11y transport malformed name request reply for {s}", .{manager_name});
    } else if (status == name_status_error) {
        log.warn("aqueous a11y transport could not acquire {s}; waiting for name release", .{manager_name});
    } else {
        log.warn("aqueous a11y transport could not acquire {s}; waiting for name release", .{manager_name});
    }

    if (acquired) {
        self.name_retry_when_free = false;
        self.name_retry_requested = false;
        self.setNameOwned(true);
    } else {
        // Do not poll or repeatedly fight an existing owner. A replacement is
        // revoked through NameOwnerChanged; a failed initial acquisition waits
        // for the name to become free and then requests it again.
        self.name_retry_when_free = true;
    }
    return 0;
}

fn credentialsReplyCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const p: *PendingCall = @ptrCast(@alignCast(userdata orelse return 1));
    if (!p.active) return 1;
    const transport = p.transport orelse return 1;
    if (p.cancelled or transport.destroying) {
        p.done = true;
        return 1;
    }
    const m = message orelse {
        p.credential_result = access_denied;
        p.done = true;
        return 1;
    };
    if (sdbus.sd_bus_message_is_method_error(m, null) != 0) {
        p.credential_result = access_denied;
        p.done = true;
        return 1;
    }
    var uid: u32 = 0;
    var have_uid = false;
    var pid: u32 = 0;
    var have_pid = false;
    var process_fd: i32 = -1;
    if (!readCredentials(m, &uid, &have_uid, &pid, &have_pid, &process_fd)) {
        if (process_fd >= 0) _ = linux.close(process_fd);
        p.credential_result = access_denied;
    } else {
        p.uid = uid;
        p.pid = @intCast(pid);
        p.have_uid = have_uid;
        p.have_pid = have_pid;
        p.process_fd = process_fd;
        p.credential_result = ok;
    }
    p.done = true;
    return 1;
}

state: ?*State = null,

pub fn create(address: ?[:0]const u8, callbacks: *const Callbacks) !DbusTransport {
    const addr = address orelse return error.TransportCreateFailed;
    if (addr.len == 0) return error.TransportCreateFailed;
    const state = std.heap.page_allocator.create(State) catch return error.TransportCreateFailed;
    errdefer std.heap.page_allocator.destroy(state);
    state.* = .{
        .vtable_context = .{ .user = null, .callback = null },
        .callbacks = callbacks.*,
        .owner_uid = @intCast(linux.getuid()),
        .needs_start = true,
        .pending = @splat(.{}),
    };
    const bus = Sdbus.createClient(addr.ptr, credential_timeout_usec) orelse return error.TransportCreateFailed;
    state.bus = bus;
    return .{ .state = state };
}

pub fn deinit(self: *DbusTransport) void {
    if (self.state) |state| {
        state.destroy();
        std.heap.page_allocator.destroy(state);
    }
    self.state = null;
}

pub fn start(self: *DbusTransport) !void {
    const state = self.state orelse return error.TransportUnavailable;
    if (state.start() < 0) return error.TransportStartFailed;
}

pub fn process(self: *DbusTransport) !void {
    const state = self.state orelse return;
    if (state.process() < 0) return error.TransportProcessFailed;
}

pub fn fd(self: *const DbusTransport) c_int {
    const state = self.state orelse return -1;
    const bus = state.bus orelse return -1;
    return sdbus.sd_bus_get_fd(bus);
}

pub fn events(self: *const DbusTransport) FdEvents {
    const state = self.state orelse return .{};
    const bus = state.bus orelse return .{};
    return Sdbus.events(bus);
}

/// Null means that sd-bus has no pending timeout. The returned value is a
/// relative millisecond delay suitable for wl_event_source_timer_update().
pub fn timeoutMs(self: *const DbusTransport) ?c_int {
    const state = self.state orelse return null;
    const bus = state.bus orelse return null;
    var absolute: u64 = 0;
    if (sdbus.sd_bus_get_timeout(bus, &absolute) <= 0 or absolute == std.math.maxInt(u64)) return null;
    const now = monotonicMicroseconds();
    if (absolute <= now) return 0;
    const delta = absolute - now;
    const ms = delta / 1000 + @intFromBool(delta % 1000 != 0);
    return if (ms > @as(u64, std.math.maxInt(c_int))) std.math.maxInt(c_int) else @intCast(ms);
}

pub fn connected(self: *const DbusTransport) bool {
    const state = self.state orelse return false;
    return state.connected;
}

pub fn nameOwned(self: *const DbusTransport) bool {
    const state = self.state orelse return false;
    return state.connected and state.name_owned;
}

pub fn droppedSignals(self: *const DbusTransport) u64 {
    const state = self.state orelse return 0;
    return state.dropped_signals;
}

pub fn emitKey(self: *DbusTransport, destination: [:0]const u8, event: Event) !void {
    const state = self.state orelse return error.TransportUnavailable;
    if (state.sendSignal(destination, false, event) < 0)
        return error.SignalBackpressure;
}

pub fn emitPointer(self: *DbusTransport, destination: [:0]const u8) !void {
    const state = self.state orelse return error.TransportUnavailable;
    const empty = Event{ .released = false, .state = 0, .keysym = 0, .unichar = 0, .keycode = 0 };
    if (state.sendSignal(destination, true, empty) < 0)
        return error.SignalBackpressure;
}
