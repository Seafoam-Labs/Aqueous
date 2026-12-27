// SPDX-License-Identifier: GPL-3.0-only
//! Nonblocking AT-SPI discovery state machine.
//!
//! sd-bus is called directly through the translate-c bindings. Discovery
//! modes, retry/backoff, traversal, snapshots, and invalidation live here.

const AtSpiTransport = @This();

const std = @import("std");
const linux = std.os.linux;
const Sdbus = @import("Sdbus.zig");
const sdbus = Sdbus.sdbus;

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

pub const FdEvents = Sdbus.FdEvents;

const max_nodes_per_app = 128;
const max_depth = 6;
const max_children = 32;
const max_address = 2048;
const max_messages = 32;

const call_timeout_usec: u64 = 250000;
const connect_timeout_ms: u64 = 5000;
const enumeration_timeout_ms: u64 = 15000;
const refresh_interval_ms: u64 = 5000;
const max_retries: u32 = 8;

const registry_name = "org.a11y.atspi.Registry";
const registry_root = "/org/a11y/atspi/accessible/root";
const null_path = "/org/a11y/atspi/null";
const accessible_interface = "org.a11y.atspi.Accessible";
const component_interface = "org.a11y.atspi.Component";
const dbus_name = "org.freedesktop.DBus";
const dbus_path = "/org/freedesktop/DBus";
const bus_name = "org.a11y.Bus";
const bus_path = "/org/a11y/bus";
const bus_interface = "org.a11y.Bus";
const properties_interface = "org.freedesktop.DBus.Properties";
const name_owner_rule = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'";

const role_dialog: u32 = 16;
const role_filler: u32 = 20;
const role_frame: u32 = 23;
const role_internal_frame: u32 = 28;
const role_window: u32 = 69;

const ebusy = Sdbus.negErr(linux.E.BUSY);
const einval = Sdbus.negErr(linux.E.INVAL);
const eio = Sdbus.negErr(linux.E.IO);
const emsgsize = Sdbus.negErr(linux.E.MSGSIZE);
const enospc = Sdbus.negErr(linux.E.NOSPC);

const Mode = enum(u8) { session = 0, enumerating, retry, idle };
const Stage = enum(u8) { role = 0, role_name, name, app_id, extents, children, done };
const CallKind = enum(u8) { get_address = 0, root_children, pid, role, role_name, name, app_id, extents, children };

const Node = struct {
    candidate: Candidate,
    depth: usize,
    stage: Stage,
    root: bool,
    toplevel: bool,
    traverse: bool,
    role_unknown: bool,
};

const App = struct {
    public: Application,
    nodes: [max_nodes_per_app]Node,
    node_count: usize,
    current_node: usize,
    pid_done: bool,
    done: bool,
};

const CallArg = union(enum) {
    none,
    string: [*:0]const u8,
    two_strings: struct {
        first: [*:0]const u8,
        second: [*:0]const u8,
    },
    u32: u32,
};

const State = struct {
    bus: ?*sdbus.sd_bus,
    name_match: ?*sdbus.sd_bus_slot,
    call_slot: ?*sdbus.sd_bus_slot,
    call_kind: CallKind,
    call_app_index: i32,
    call_node_index: i32,
    call_generation: u64,
    call_active: bool,
    call_done: bool,
    callbacks: Callbacks,

    session_address: [max_address]u8,
    atspi_address: [max_address]u8,
    discovered_address: [max_address]u8,
    has_session_address: bool,
    has_atspi_address: bool,
    direct_atspi: bool,

    mode: Mode,
    started: bool,
    need_root: bool,
    root_done: bool,
    enumeration_complete: bool,
    retry_requested: bool,
    refresh_requested: bool,
    refresh_again: bool,
    address_call_started: bool,
    address_ready: bool,
    disconnected_notified: bool,
    name_match_failed: bool,
    generation: u64,
    enumeration_generation: u64,
    retry_count: u32,

    tracked_names: [max_apps][max_bus_name]u8,
    tracked_name_count: usize,

    apps: [max_apps]App,
    app_count: usize,
    current_app: usize,
    snapshot: Snapshot,

    retry_at: u64,
    refresh_at: u64,
    enumeration_deadline: u64,
    connect_deadline: u64,
};

fn monotonicMs() u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = std.Io.Clock.awake.now(io).toMilliseconds();
    return if (now < 0) 0 else @intCast(now);
}

fn deadlineAfter(delay_ms: u64) u64 {
    const now = monotonicMs();
    if (std.math.maxInt(u64) - now < delay_ms) return std.math.maxInt(u64);
    return now + delay_ms;
}

pub fn bytes(array: []const u8) []const u8 {
    return std.mem.sliceTo(array, 0);
}

fn cstr(buf: anytype) [*:0]const u8 {
    return @ptrCast(buf);
}

fn copyInto(destination: []u8, source: []const u8) bool {
    if (source.len >= destination.len) return false;
    @memcpy(destination[0..source.len], source);
    destination[source.len] = 0;
    return true;
}

fn roleIsToplevel(role: u32, depth: usize) bool {
    // Qt exposes a top-level QWidget as a depth-one filler whose accessible
    // name is the window title. Nested fillers are ordinary layout containers.
    return role == role_frame or role == role_window or role == role_dialog or
        role == role_internal_frame or (role == role_filler and depth == 1);
}

fn roleFromName(name: []const u8) u32 {
    if (name.len == 0 or std.mem.eql(u8, name, "unknown") or std.mem.eql(u8, name, "invalid")) return 0;
    if (std.mem.eql(u8, name, "frame")) return role_frame;
    if (std.mem.eql(u8, name, "window")) return role_window;
    if (std.mem.eql(u8, name, "dialog")) return role_dialog;
    if (std.mem.eql(u8, name, "filler")) return role_filler;
    if (std.mem.eql(u8, name, "internal-frame") or
        std.mem.eql(u8, name, "internal_frame") or
        std.mem.eql(u8, name, "internal frame")) return role_internal_frame;
    if (std.mem.eql(u8, name, "application")) return 75;
    if (std.mem.eql(u8, name, "panel")) return 39;
    return 0;
}

fn notifyDisconnected(self: *State) void {
    if (self.disconnected_notified) return;
    self.disconnected_notified = true;
    if (self.callbacks.disconnected) |cb| cb(self.callbacks.user);
}

fn cancelCall(self: *State) void {
    const slot = self.call_slot;
    self.call_slot = null;
    self.call_active = false;
    self.call_done = false;
    self.generation += 1;
    if (slot) |handle| _ = sdbus.sd_bus_slot_unref(handle);
}

fn scheduleRefresh(self: *State) void {
    self.refresh_requested = true;
    self.refresh_again = true;
    if (self.mode != .enumerating and self.mode != .idle) return;

    // Invalidate the old walk before cancelling its only async slot.
    cancelCall(self);
    self.mode = .idle;
    self.need_root = true;
    self.root_done = false;
    self.enumeration_deadline = 0;
    self.refresh_at = monotonicMs();
}

fn closeBus(self: *State) void {
    cancelCall(self);
    if (self.name_match) |handle| {
        _ = sdbus.sd_bus_slot_unref(handle);
        self.name_match = null;
    }
    if (self.bus) |bus| {
        Sdbus.closeUnref(bus);
        self.bus = null;
    }
}

fn openBus(address: [*:0]const u8) ?*sdbus.sd_bus {
    return Sdbus.openClient(address, call_timeout_usec);
}

fn startEnumeration(self: *State) void {
    cancelCall(self);
    self.enumeration_generation = self.generation;
    self.refresh_requested = false;
    self.refresh_again = false;
    @memset(std.mem.asBytes(&self.apps), 0);
    self.app_count = 0;
    self.current_app = 0;
    self.need_root = true;
    self.root_done = false;
    self.enumeration_complete = true;
    self.enumeration_deadline = deadlineAfter(enumeration_timeout_ms);
    self.mode = .enumerating;
}

fn requestRetry(self: *State) void {
    self.retry_requested = true;
}

fn beginRetry(self: *State) void {
    if (self.call_active) return;
    closeBus(self);
    notifyDisconnected(self);
    self.retry_requested = false;
    self.address_ready = false;
    self.address_call_started = false;
    self.need_root = false;
    self.root_done = false;
    self.app_count = 0;
    self.current_app = 0;
    self.mode = .retry;
    self.retry_count += 1;
    var delay: u64 = undefined;
    if (self.retry_count > max_retries) {
        self.retry_count = 0;
        delay = 30000;
    } else {
        delay = 250;
        var i: u32 = 1;
        while (i < self.retry_count and delay < 5000) : (i += 1) delay *= 2;
        if (delay > 5000) delay = 5000;
    }
    self.retry_at = deadlineAfter(delay);
}

fn initApp(self: *State, index: usize, bus_name_slice: []const u8, root_path_slice: []const u8) void {
    const app = &self.apps[index];
    @memset(std.mem.asBytes(app), 0);
    if (!copyInto(app.public.bus_name[0..], bus_name_slice) or
        !copyInto(app.public.root_path[0..], root_path_slice))
    {
        app.public.complete = false;
        self.enumeration_complete = false;
        return;
    }
    app.public.complete = true;
    app.node_count = 1;
    const root = &app.nodes[0];
    @memset(std.mem.asBytes(root), 0);
    root.root = true;
    root.stage = .role;
    root.traverse = true;
    if (!copyInto(root.candidate.path[0..], root_path_slice))
        self.enumeration_complete = false;
}

fn connectAtspi(self: *State, address: [*:0]const u8) c_int {
    closeBus(self);
    const bus = openBus(address) orelse {
        requestRetry(self);
        return eio;
    };
    self.bus = bus;
    self.name_match_failed = false;
    self.name_match = null;
    const r = sdbus.sd_bus_add_match_async(
        bus,
        &self.name_match,
        name_owner_rule,
        nameOwnerChangedCallback,
        nameMatchInstalledCallback,
        self,
    );
    if (r < 0) {
        closeBus(self);
        requestRetry(self);
        return r;
    }
    self.disconnected_notified = false;
    startEnumeration(self);
    return 0;
}

fn connectSession(self: *State) c_int {
    if (!self.has_session_address) {
        requestRetry(self);
        return einval;
    }
    closeBus(self);
    const bus = openBus(cstr(&self.session_address)) orelse {
        requestRetry(self);
        return eio;
    };
    self.bus = bus;
    self.mode = .session;
    self.address_call_started = false;
    self.address_ready = false;
    self.connect_deadline = deadlineAfter(connect_timeout_ms);
    self.disconnected_notified = false;
    return 0;
}

fn isTrackedName(self: *const State, name: []const u8) bool {
    if (name.len == 0) return false;
    var i: usize = 0;
    while (i < self.tracked_name_count) : (i += 1) {
        if (std.mem.eql(u8, name, bytes(&self.tracked_names[i]))) return true;
    }
    i = 0;
    while (i < self.app_count and i < max_apps) : (i += 1) {
        if (std.mem.eql(u8, name, bytes(&self.apps[i].public.bus_name))) return true;
    }
    return false;
}

fn rememberSnapshotNames(self: *State) void {
    self.tracked_name_count = 0;
    var i: usize = 0;
    while (i < self.app_count and i < max_apps) : (i += 1) {
        const name = bytes(&self.apps[i].public.bus_name);
        if (name.len == 0 or self.tracked_name_count >= max_apps) continue;
        if (!copyInto(self.tracked_names[self.tracked_name_count][0..], name)) {
            self.enumeration_complete = false;
            continue;
        }
        self.tracked_name_count += 1;
    }
}

fn emitSnapshot(self: *State) void {
    if (self.mode != .enumerating) return;
    if (self.enumeration_generation != self.generation or self.refresh_requested or self.refresh_again) {
        scheduleRefresh(self);
        return;
    }

    var count: usize = 0;
    @memset(std.mem.asBytes(&self.snapshot), 0);
    var i: usize = 0;
    while (i < self.app_count and count < max_apps) : (i += 1) {
        if (!self.apps[i].public.complete) self.enumeration_complete = false;
        self.snapshot.apps[count] = self.apps[i].public;
        count += 1;
    }
    self.snapshot.app_count = count;
    rememberSnapshotNames(self);
    self.snapshot.complete = self.enumeration_complete;
    self.disconnected_notified = false;
    self.mode = .idle;
    self.need_root = false;
    self.root_done = true;
    self.enumeration_deadline = 0;
    self.retry_count = 0;
    self.refresh_at = deadlineAfter(refresh_interval_ms);
    if (self.callbacks.snapshot) |cb| cb(self.callbacks.user, &self.snapshot);
}

fn addCandidate(app: *App, node: *const Node) void {
    if (app.public.candidate_count >= max_candidates_per_app) {
        app.public.complete = false;
        return;
    }
    app.public.candidates[app.public.candidate_count] = node.candidate;
    app.public.candidate_count += 1;
}

fn addNode(self: *State, app: *App, parent_index: usize, path: []const u8) c_int {
    _ = self;
    const parent = &app.nodes[parent_index];
    if (path.len == 0 or std.mem.eql(u8, path, null_path)) return 0;
    if (path.len >= max_path) {
        app.public.complete = false;
        return emsgsize;
    }
    for (app.nodes[0..app.node_count]) |*existing| {
        if (std.mem.eql(u8, bytes(&existing.candidate.path), path)) return 0;
    }
    if (app.node_count >= max_nodes_per_app) {
        app.public.complete = false;
        return enospc;
    }
    const node = &app.nodes[app.node_count];
    app.node_count += 1;
    @memset(std.mem.asBytes(node), 0);
    node.depth = parent.depth + 1;
    node.stage = .role;
    node.traverse = true;
    if (!copyInto(node.candidate.path[0..], path)) {
        app.node_count -= 1;
        app.public.complete = false;
        return emsgsize;
    }
    return 0;
}

fn finishUnknownRole(app: *App, node: *Node) void {
    node.role_unknown = true;
    node.toplevel = false;
    // The application root is not itself a toplevel candidate. Its role is
    // optional; an unknown descendant role, on the other hand, means the
    // bounded walk may have missed a candidate and must suppress paths.
    if (!node.root) app.public.complete = false;
    if (node.root) {
        node.stage = .app_id;
    } else {
        node.traverse = node.depth < max_depth;
        node.stage = .children;
    }
}

fn afterRole(app: *App, node: *Node) void {
    _ = app;
    if (node.toplevel) {
        node.stage = .name;
    } else if (node.root) {
        node.stage = .app_id;
    } else {
        node.traverse = node.depth < max_depth;
        node.stage = .children;
    }
}

fn afterAppId(app: *App, node: *Node) void {
    _ = app;
    if (node.toplevel) {
        node.stage = .extents;
    } else {
        node.traverse = node.depth < max_depth;
        node.stage = .children;
    }
}

fn startCall(
    self: *State,
    kind: CallKind,
    app_index: i32,
    node_index: i32,
    destination: [*:0]const u8,
    path: [*:0]const u8,
    interface_name: [*:0]const u8,
    member: [*:0]const u8,
    arg: CallArg,
) c_int {
    const bus = self.bus orelse return ebusy;
    if (self.call_active) return ebusy;
    var message: ?*sdbus.sd_bus_message = null;
    var r = sdbus.sd_bus_message_new_method_call(bus, &message, destination, path, interface_name, member);
    if (r >= 0) {
        switch (arg) {
            .none => {},
            .string => |value| r = sdbus.sd_bus_message_append(message, "s", value),
            .two_strings => |value| r = sdbus.sd_bus_message_append(message, "ss", value.first, value.second),
            .u32 => |value| r = sdbus.sd_bus_message_append(message, "u", @as(c_uint, @intCast(value))),
        }
    }
    if (r < 0) {
        if (message) |msg| _ = sdbus.sd_bus_message_unref(msg);
        return r;
    }
    self.call_slot = null;
    r = sdbus.sd_bus_call_async(bus, &self.call_slot, message, callReplyCallback, self, call_timeout_usec);
    if (message) |msg| _ = sdbus.sd_bus_message_unref(msg);
    if (r < 0) {
        if (self.call_slot) |slot| {
            _ = sdbus.sd_bus_slot_unref(slot);
            self.call_slot = null;
        }
        self.call_active = false;
        self.call_done = false;
        return r;
    }
    self.call_kind = kind;
    self.call_app_index = app_index;
    self.call_node_index = node_index;
    self.call_generation = self.generation;
    self.call_active = true;
    self.call_done = false;
    return 0;
}

fn reapCall(self: *State) void {
    if (!self.call_active or !self.call_done) return;
    const slot = self.call_slot;
    self.call_slot = null;
    self.call_active = false;
    self.call_done = false;
    if (slot) |handle| _ = sdbus.sd_bus_slot_unref(handle);
}

fn readString(message: ?*sdbus.sd_bus_message, value: *?[*:0]const u8, length: *usize) bool {
    value.* = null;
    length.* = 0;
    var text: [*c]const u8 = null;
    const r = sdbus.sd_bus_message_read(message, "s", &text);
    if (r <= 0) return false;
    const result = Sdbus.cString(text) orelse return false;
    value.* = result;
    length.* = std.mem.span(result).len;
    return true;
}

fn readStringVariant(message: ?*sdbus.sd_bus_message, value: *?[*:0]const u8, length: *usize) bool {
    value.* = null;
    length.* = 0;
    var r = sdbus.sd_bus_message_enter_container(message, 'v', "s");
    if (r < 0) return false;
    var text: [*c]const u8 = null;
    r = sdbus.sd_bus_message_read(message, "s", &text);
    const exit_r = sdbus.sd_bus_message_exit_container(message);
    if (r <= 0 or exit_r < 0) return false;
    const result = Sdbus.cString(text) orelse return false;
    value.* = result;
    length.* = std.mem.span(result).len;
    return true;
}

fn onCallReply(self: *State, message: ?*sdbus.sd_bus_message) c_int {
    const m = message orelse return 0;
    if (!self.call_active or self.call_generation != self.generation) return 0;
    // The callback error out-parameter is not a substitute for inspecting the
    // reply message. In particular, never parse an error body as a value.
    const has_error = sdbus.sd_bus_message_is_method_error(m, null) != 0;
    defer self.call_done = true;

    if (self.call_kind == .get_address) {
        if (has_error) {
            requestRetry(self);
            return 0;
        }
        var value: ?[*:0]const u8 = null;
        var length: usize = 0;
        if (!readString(m, &value, &length) or length == 0 or
            !copyInto(self.discovered_address[0..], value.?[0..length]))
        {
            requestRetry(self);
            return 0;
        }
        if (copyInto(self.atspi_address[0..], self.discovered_address[0..length]))
            self.has_atspi_address = true;
        self.address_ready = true;
        self.address_call_started = false;
        return 0;
    }

    if (self.call_kind == .root_children) {
        if (has_error) {
            requestRetry(self);
            return 0;
        }
        self.app_count = 0;
        var root_invalid = false;
        var root_count: usize = 0;
        if (sdbus.sd_bus_message_enter_container(m, 'a', "(so)") < 0) {
            requestRetry(self);
            return 0;
        }
        while (true) {
            var child_bus: [*c]const u8 = null;
            var child_path: [*c]const u8 = null;
            const r = sdbus.sd_bus_message_read(m, "(so)", &child_bus, &child_path);
            if (r < 0) {
                root_invalid = true;
                break;
            }
            if (r == 0) break;
            root_count += 1;
            if (root_count > max_apps) {
                root_invalid = true;
                break;
            }
            const bus_ptr = Sdbus.cString(child_bus) orelse {
                root_invalid = true;
                continue;
            };
            const path_ptr = Sdbus.cString(child_path) orelse {
                root_invalid = true;
                continue;
            };
            const bus_slice = std.mem.span(bus_ptr);
            const path_slice = std.mem.span(path_ptr);
            if (bus_slice.len == 0 or path_slice.len == 0 or
                std.mem.eql(u8, path_slice, null_path))
            {
                root_invalid = true;
                continue;
            }
            if (self.app_count >= max_apps or bus_slice.len >= max_bus_name or
                path_slice.len >= max_path)
            {
                root_invalid = true;
                continue;
            }
            const index = self.app_count;
            self.app_count += 1;
            initApp(self, index, bus_slice, path_slice);
        }
        _ = sdbus.sd_bus_message_exit_container(m);
        if (root_invalid) {
            requestRetry(self);
            return 0;
        }
        self.need_root = false;
        self.root_done = true;
        self.current_app = 0;
        return 0;
    }

    if (self.call_app_index < 0 or @as(usize, @intCast(self.call_app_index)) >= self.app_count) return 0;
    const app = &self.apps[@intCast(self.call_app_index)];

    if (self.call_kind == .pid) {
        var pid: u32 = 0;
        const read_result = sdbus.sd_bus_message_read(m, "u", &pid);
        if (has_error or read_result <= 0 or pid == 0 or pid > std.math.maxInt(i32)) {
            app.public.complete = false;
            app.public.pid = 0;
            app.public.has_pid = false;
            app.done = true;
        } else {
            app.public.pid = @intCast(pid);
            app.public.has_pid = true;
            app.pid_done = true;
        }
        return 0;
    }

    if (self.call_node_index < 0 or @as(usize, @intCast(self.call_node_index)) >= app.node_count) return 0;
    const node = &app.nodes[@intCast(self.call_node_index)];

    if (self.call_kind == .role) {
        var role: u32 = 0;
        const read_result = sdbus.sd_bus_message_read(m, "u", &role);
        if (has_error or read_result <= 0 or role == 0) {
            node.role_unknown = true;
            node.stage = .role_name;
        } else {
            node.candidate.role = role;
            node.toplevel = roleIsToplevel(role, node.depth);
            afterRole(app, node);
        }
        return 0;
    }

    if (self.call_kind == .role_name) {
        if (!has_error) {
            var value: ?[*:0]const u8 = null;
            var length: usize = 0;
            if (readString(m, &value, &length)) {
                const role = roleFromName(value.?[0..length]);
                if (role != 0) {
                    node.candidate.role = role;
                    node.toplevel = roleIsToplevel(role, node.depth);
                    node.role_unknown = false;
                    afterRole(app, node);
                    return 0;
                }
            }
        }
        finishUnknownRole(app, node);
        return 0;
    }

    if (self.call_kind == .name) {
        if (!has_error) {
            var value: ?[*:0]const u8 = null;
            var length: usize = 0;
            if (readStringVariant(m, &value, &length)) {
                if (copyInto(node.candidate.name[0..], value.?[0..length])) {
                    node.candidate.has_name = true;
                } else {
                    node.candidate.name[0] = 0;
                }
            }
        }
        node.stage = .app_id;
        return 0;
    }

    if (self.call_kind == .app_id) {
        if (!has_error) {
            var value: ?[*:0]const u8 = null;
            var length: usize = 0;
            if (readStringVariant(m, &value, &length) and length != 0) {
                if (copyInto(node.candidate.app_id[0..], value.?[0..length])) {
                    node.candidate.has_app_id = true;
                    if (node.root) {
                        if (copyInto(app.public.app_id[0..], value.?[0..length]))
                            app.public.has_app_id = true;
                    }
                } else {
                    node.candidate.app_id[0] = 0;
                }
            }
        }
        afterAppId(app, node);
        return 0;
    }

    if (self.call_kind == .extents) {
        var x: i32 = 0;
        var y: i32 = 0;
        var width: i32 = 0;
        var height: i32 = 0;
        const read_result = sdbus.sd_bus_message_read(m, "(iiii)", &x, &y, &width, &height);
        if (!has_error and read_result >= 0) {
            node.candidate.has_extents = true;
            node.candidate.x = x;
            node.candidate.y = y;
            node.candidate.width = width;
            node.candidate.height = height;
        }
        addCandidate(app, node);
        node.stage = .done;
        return 0;
    }

    if (self.call_kind == .children) {
        if (has_error) {
            // Keep the application/PID fallback, but withhold every path
            // because this subtree could not be proven complete.
            app.public.complete = false;
            node.stage = .done;
            return 0;
        }
        if (sdbus.sd_bus_message_enter_container(m, 'a', "(so)") < 0) {
            app.public.complete = false;
            node.stage = .done;
            return 0;
        }
        var child_count: usize = 0;
        while (true) {
            var child_bus: [*c]const u8 = null;
            var child_path: [*c]const u8 = null;
            const r = sdbus.sd_bus_message_read(m, "(so)", &child_bus, &child_path);
            if (r < 0) {
                app.public.complete = false;
                break;
            }
            if (r == 0) break;
            child_count += 1;
            if (child_count > max_children) {
                app.public.complete = false;
                break;
            }
            const path_ptr = Sdbus.cString(child_path) orelse {
                app.public.complete = false;
                continue;
            };
            const path_slice = std.mem.span(path_ptr);
            if (path_slice.len == 0) {
                app.public.complete = false;
                continue;
            }
            if (std.mem.eql(u8, path_slice, null_path)) continue;
            if (node.depth >= max_depth) {
                app.public.complete = false;
                continue;
            }
            // A (so) reference can name another process or bus. Never query
            // its path on the application bus and discard child_bus. Keep the
            // app/PID fallback, but honestly mark the unvisited subtree incomplete.
            const bus_ptr = Sdbus.cString(child_bus) orelse {
                app.public.complete = false;
                continue;
            };
            const bus_slice = std.mem.span(bus_ptr);
            if (bus_slice.len == 0 or !std.mem.eql(u8, bus_slice, bytes(&app.public.bus_name))) {
                app.public.complete = false;
                continue;
            }
            if (addNode(self, app, @intCast(self.call_node_index), path_slice) < 0)
                app.public.complete = false;
        }
        _ = sdbus.sd_bus_message_exit_container(m);
        node.stage = .done;
        return 0;
    }

    return 0;
}

fn pump(self: *State) void {
    if (!self.started or self.call_active) return;
    if (self.retry_requested) {
        beginRetry(self);
        return;
    }

    if (self.mode == .retry) {
        if (monotonicMs() < self.retry_at) return;
        if (self.direct_atspi or (self.has_atspi_address and self.retry_count < 2)) {
            _ = connectAtspi(self, cstr(&self.atspi_address));
        } else {
            _ = connectSession(self);
        }
        return;
    }

    if (self.mode == .session) {
        if (self.address_ready) {
            self.address_ready = false;
            _ = connectAtspi(self, cstr(&self.discovered_address));
            return;
        }
        if (monotonicMs() >= self.connect_deadline) {
            requestRetry(self);
            beginRetry(self);
            return;
        }
        if (!self.address_call_started) {
            self.address_call_started = true;
            const r = startCall(self, .get_address, -1, -1, bus_name, bus_path, bus_interface, "GetAddress", .none);
            if (r < 0) {
                requestRetry(self);
                beginRetry(self);
            }
        }
        return;
    }

    if (self.mode == .idle) {
        if (!self.refresh_requested and monotonicMs() < self.refresh_at) return;
        self.refresh_requested = false;
        self.refresh_again = false;
        if (self.bus == null) {
            requestRetry(self);
            beginRetry(self);
            return;
        }
        startEnumeration(self);
        return;
    }

    if (self.mode != .enumerating) return;
    if (monotonicMs() >= self.enumeration_deadline) {
        requestRetry(self);
        beginRetry(self);
        return;
    }
    if (self.need_root) {
        const r = startCall(self, .root_children, -1, -1, registry_name, registry_root, accessible_interface, "GetChildren", .none);
        if (r < 0) {
            requestRetry(self);
            beginRetry(self);
        }
        return;
    }

    while (self.current_app < self.app_count) {
        const app = &self.apps[self.current_app];
        if (app.done) {
            self.current_app += 1;
            continue;
        }
        if (!app.pid_done) {
            const r = startCall(
                self,
                .pid,
                @intCast(self.current_app),
                -1,
                dbus_name,
                dbus_path,
                dbus_name,
                "GetConnectionUnixProcessID",
                .{ .string = cstr(&app.public.bus_name) },
            );
            if (r < 0) {
                requestRetry(self);
                beginRetry(self);
            }
            return;
        }
        if (app.current_node >= app.node_count) {
            app.done = true;
            if (!app.public.complete) self.enumeration_complete = false;
            self.current_app += 1;
            continue;
        }
        const node = &app.nodes[app.current_node];
        if (node.stage == .done) {
            app.current_node += 1;
            continue;
        }

        const destination = cstr(&app.public.bus_name);
        const path = cstr(&node.candidate.path);
        const r: c_int = switch (node.stage) {
            .role => startCall(self, .role, @intCast(self.current_app), @intCast(app.current_node), destination, path, accessible_interface, "GetRole", .none),
            .role_name => startCall(self, .role_name, @intCast(self.current_app), @intCast(app.current_node), destination, path, accessible_interface, "GetRoleName", .none),
            .name => startCall(self, .name, @intCast(self.current_app), @intCast(app.current_node), destination, path, properties_interface, "Get", .{ .two_strings = .{ .first = accessible_interface, .second = "Name" } }),
            .app_id => startCall(self, .app_id, @intCast(self.current_app), @intCast(app.current_node), destination, path, properties_interface, "Get", .{ .two_strings = .{ .first = accessible_interface, .second = "AccessibleId" } }),
            .extents => startCall(self, .extents, @intCast(self.current_app), @intCast(app.current_node), destination, path, component_interface, "GetExtents", .{ .u32 = 0 }),
            .children => startCall(self, .children, @intCast(self.current_app), @intCast(app.current_node), destination, path, accessible_interface, "GetChildren", .none),
            .done => return,
        };
        if (r < 0) {
            requestRetry(self);
            beginRetry(self);
        }
        return;
    }

    if (self.root_done) emitSnapshot(self);
}

fn processState(self: *State) c_int {
    if (!self.started) return 0;
    pump(self);
    var i: usize = 0;
    while (i < max_messages and self.bus != null) : (i += 1) {
        var message: ?*sdbus.sd_bus_message = null;
        const r = sdbus.sd_bus_process(self.bus.?, &message);
        if (message) |m| _ = sdbus.sd_bus_message_unref(m);
        reapCall(self);
        if (r < 0) {
            if (self.call_active) cancelCall(self);
            requestRetry(self);
            break;
        }
        if (self.name_match_failed) {
            self.name_match_failed = false;
            if (self.call_active) cancelCall(self);
            requestRetry(self);
            break;
        }
        pump(self);
        if (r == 0) break;
    }
    // sd-bus processing drives queued output nonblockingly. Never block here.
    pump(self);
    return 0;
}

fn timeoutMsState(self: *State) ?c_int {
    if (!self.started) return null;
    const now = monotonicMs();
    var best: u64 = std.math.maxInt(u64);
    if (self.refresh_requested) best = now;
    const deadline: ?u64 = switch (self.mode) {
        .retry => self.retry_at,
        .session => self.connect_deadline,
        .enumerating => self.enumeration_deadline,
        .idle => self.refresh_at,
    };
    if (deadline) |value| {
        if (value < best) best = value;
    }
    if (self.bus) |bus| {
        var absolute: u64 = 0;
        if (sdbus.sd_bus_get_timeout(bus, &absolute) > 0) {
            const value = absolute / 1000;
            if (value < best) best = value;
        }
    }
    if (best == std.math.maxInt(u64)) return null;
    if (best <= now) return 0;
    const delta = best - now;
    const ms = std.math.add(u64, delta, 1) catch std.math.maxInt(u64);
    return if (ms > @as(u64, std.math.maxInt(c_int))) std.math.maxInt(c_int) else @intCast(ms);
}

fn connectedState(self: *State) bool {
    const bus = self.bus orelse return false;
    if (self.mode != .enumerating and self.mode != .idle) return false;
    return sdbus.sd_bus_is_ready(bus) > 0;
}

fn callReplyCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    return onCallReply(self, message);
}

fn nameMatchInstalledCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 0));
    if (message == null or sdbus.sd_bus_message_is_method_error(message, null) != 0)
        self.name_match_failed = true;
    return 0;
}

fn nameOwnerChangedCallback(
    message: ?*sdbus.sd_bus_message,
    userdata: ?*anyopaque,
    sd_error: [*c]sdbus.sd_bus_error,
) callconv(.c) c_int {
    _ = sd_error;
    const self: *State = @ptrCast(@alignCast(userdata orelse return 1));
    const changed = Sdbus.readNameOwnerChanged(message, false) orelse return 1;
    const name_slice = std.mem.span(changed.name);
    const old_slice = std.mem.span(changed.old_owner);
    const new_slice = std.mem.span(changed.new_owner);
    const tracked = std.mem.eql(u8, name_slice, registry_name) or
        isTrackedName(self, name_slice) or isTrackedName(self, old_slice);
    if (tracked) {
        // Cancel the old walk before notifying the consumer, so its invalidation
        // cannot be followed by a snapshot from the cancelled generation.
        scheduleRefresh(self);
        // Revoke cached identities when an owner disappears or is replaced.
        // Initial acquisition only schedules discovery.
        if (new_slice.len == 0 or old_slice.len != 0) notifyDisconnected(self);
    }
    return 1;
}

state: ?*State = null,

pub fn create(session_address: ?[:0]const u8, atspi_address: ?[:0]const u8, callbacks: *const Callbacks) !AtSpiTransport {
    const has_session = if (session_address) |value| value.len != 0 else false;
    const has_atspi = if (atspi_address) |value| value.len != 0 else false;
    if (!has_session and !has_atspi) return error.TransportCreateFailed;
    const state = std.heap.page_allocator.create(State) catch return error.TransportCreateFailed;
    errdefer std.heap.page_allocator.destroy(state);
    @memset(std.mem.asBytes(state), 0);
    state.callbacks = callbacks.*;
    state.has_session_address = has_session;
    state.has_atspi_address = has_atspi;
    state.direct_atspi = has_atspi;
    if (has_session) {
        const value: []const u8 = session_address.?;
        if (!copyInto(state.session_address[0..], value)) return error.TransportCreateFailed;
    }
    if (has_atspi) {
        const value: []const u8 = atspi_address.?;
        if (!copyInto(state.atspi_address[0..], value)) return error.TransportCreateFailed;
        if (!copyInto(state.discovered_address[0..], value)) return error.TransportCreateFailed;
    }
    state.mode = .retry;
    state.call_app_index = -1;
    state.call_node_index = -1;
    return .{ .state = state };
}

pub fn deinit(self: *AtSpiTransport) void {
    if (self.state) |state| {
        state.started = false;
        closeBus(state);
        std.heap.page_allocator.destroy(state);
    }
    self.state = null;
}

pub fn start(self: *AtSpiTransport) !void {
    const state = self.state orelse return error.TransportUnavailable;
    if (state.started or (!state.has_session_address and !state.has_atspi_address)) return error.InvalidState;
    state.started = true;
    state.retry_count = 0;
    state.disconnected_notified = false;
    if (state.direct_atspi) {
        _ = connectAtspi(state, cstr(&state.atspi_address));
    } else {
        _ = connectSession(state);
    }
    pump(state);
}

pub fn refresh(self: *AtSpiTransport) void {
    const state = self.state orelse return;
    if (!state.started) return;
    scheduleRefresh(state);
}

pub fn process(self: *AtSpiTransport) !void {
    const state = self.state orelse return;
    _ = processState(state);
}

pub fn fd(self: *const AtSpiTransport) c_int {
    const state = self.state orelse return -1;
    const bus = state.bus orelse return -1;
    return sdbus.sd_bus_get_fd(bus);
}

pub fn events(self: *const AtSpiTransport) FdEvents {
    const state = self.state orelse return .{};
    const bus = state.bus orelse return .{};
    return Sdbus.events(bus);
}

pub fn timeoutMs(self: *const AtSpiTransport) ?c_int {
    const state = self.state orelse return null;
    return timeoutMsState(state);
}

pub fn connected(self: *const AtSpiTransport) bool {
    const state = self.state orelse return false;
    return connectedState(state);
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
