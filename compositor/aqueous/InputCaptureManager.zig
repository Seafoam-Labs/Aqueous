// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! InputCapture bridge manager: the compositor side of
//! org.freedesktop.impl.portal.InputCapture. Owns session lifecycle, approval,
//! barrier arming, activation routing and the per-session EIS (libeis)
//! endpoint. Pure geometry/grant rules live in input_capture.zig.
//!
//! Input events never travel over the Wayland bridge; they are forwarded to
//! the passive libei client over the EIS connection whose fd is handed to the
//! Pearl portal backend by connect_eis.

const Manager = @This();
const std = @import("std");
const wl = @import("wayland").server.wl;
const aq = @import("wayland").server.aqueous;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const util = @import("util.zig");
const policy = @import("input_capture.zig");
const eis = @import("eis.zig");
const Bootstrap = @import("capture_bootstrap.zig").Bootstrap;
const Seat = @import("Seat.zig");
const Keyboard = @import("Keyboard.zig");
const KeyboardGroup = @import("KeyboardGroup.zig");
const InputDevice = @import("InputDevice.zig");
const server = &@import("main.zig").server;
const build_options = @import("build_options");
const linux = std.os.linux;
extern fn getenv([*:0]const u8) ?[*:0]const u8;

const log = std.log.scoped(.input_capture);
const Protocol = aq.InputCaptureManagerV1;
const SessionProtocol = aq.InputCaptureSessionV1;

const restore_vendor = "aqueous-input-capture";
const restore_version: u32 = 1;
const approval_timeout_ms: i64 = 60_000;
const max_sessions = 16;
const max_bindings = 16;
const key_esc: u32 = 1;
const key_enter: u32 = 28;
const key_r: u32 = 19;

pub const Point = policy.Point;

global: ?*wl.Global = null,
timer: ?*wl.EventSource = null,
bootstrap: ?*Bootstrap = null,
owner: ?*Binding = null,
bindings: usize = 0,
sessions: std.ArrayList(*Session) = .empty,
enabled_session: ?*Session = null,
activation_counter: u32 = 0,
zones: [policy.max_zones]policy.Zone = undefined,
zone_scales: [policy.max_zones]f64 = undefined,
zone_count: usize = 0,
zone_set: u32 = 0,
grants: std.ArrayList(GrantEntry) = .empty,
next_grant_id: u32 = 1,
pending_approval: ?*Session = null,
approval_deadline: i64 = 0,
session: ?*wlr.Session = null,
session_active: wl.Listener(void) = .init(activeChanged),
session_destroy: wl.Listener(*wlr.Session) = .init(sessionDestroyed),

const Binding = struct {
    manager: *Manager,
    resource: *Protocol,
    requests: u32 = 0,
    request_epoch: i64 = 0,

    fn admit(self: *Binding) bool {
        const time = nowMs();
        if (time - self.request_epoch >= 1000) {
            self.request_epoch = time;
            self.requests = 0;
        }
        self.requests += 1;
        if (self.requests <= 64) return true;
        self.resource.getClient().postImplementationError("input capture request limit exceeded");
        return false;
    }
};

const GrantEntry = struct {
    grant: policy.Grant,
    /// Mode-1 grants belong to the creating session's application instance.
    owner_session: ?*Session = null,
};

const Session = struct {
    manager: *Manager,
    resource: *SessionProtocol,
    binding: ?*Binding,
    live: bool = false,
    state: enum { created, starting, approved, enabled, active } = .created,
    app_id: [:0]const u8 = "",
    capabilities: u32 = 0,
    requested_capabilities: u32 = 0,
    requested_persist: u32 = 0,
    start_serial: u32 = 0,
    grant_id: u32 = 0,
    barriers: std.ArrayList(policy.Barrier) = .empty,
    barrier_zone_set: u32 = 0,

    eis_ctx: ?*eis.Eis = null,
    eis_source: ?*wl.EventSource = null,
    eis_seat: ?*eis.EisSeat = null,
    pointer_device: ?*eis.EisDevice = null,
    keyboard_device: ?*eis.EisDevice = null,
    devices_ready: bool = false,
    emulating: bool = false,
    activation_id: u32 = 0,
    pressed_buttons: [16]u32 = undefined,
    pressed_button_count: usize = 0,
    pressed_keys: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    absolute_baseline: ?Point = null,

    fn devicesReady(self: *Session) bool {
        if (self.capabilities & policy.cap_pointer != 0 and self.pointer_device == null) return false;
        if (self.capabilities & policy.cap_keyboard != 0 and self.keyboard_device == null) return false;
        return self.eis_ctx != null;
    }

    fn teardownEis(self: *Session) void {
        if (self.eis_source) |source| source.remove();
        self.eis_source = null;
        if (self.pointer_device) |d| {
            eis.eis_device_remove(d);
            _ = eis.eis_device_unref(d);
        }
        self.pointer_device = null;
        if (self.keyboard_device) |d| {
            eis.eis_device_remove(d);
            _ = eis.eis_device_unref(d);
        }
        self.keyboard_device = null;
        if (self.eis_seat) |s| {
            eis.eis_seat_remove(s);
            _ = eis.eis_seat_unref(s);
        }
        self.eis_seat = null;
        if (self.eis_ctx) |e| _ = eis.eis_unref(e);
        self.eis_ctx = null;
        self.devices_ready = false;
        self.emulating = false;
        self.pressed_button_count = 0;
        self.pressed_keys.clearRetainingCapacity();
        self.absolute_baseline = null;
    }

    fn destroy(self: *Session) void {
        const m = self.manager;
        if (m.enabled_session == self) m.enabled_session = null;
        if (m.pending_approval == self) m.pending_approval = null;
        self.teardownEis();
        // Expire transient grants owned by this session.
        var i: usize = 0;
        while (i < m.grants.items.len) {
            const entry = &m.grants.items[i];
            if (entry.owner_session == self) {
                m.freeGrant(entry);
                _ = m.grants.swapRemove(i);
            } else i += 1;
        }
        self.barriers.deinit(util.gpa);
        self.pressed_keys.deinit(util.gpa);
        util.gpa.free(self.app_id);
        for (m.sessions.items, 0..) |s, idx| if (s == self) {
            _ = m.sessions.swapRemove(idx);
            break;
        };
        util.gpa.destroy(self);
    }
};

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn nowUsec() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(@divTrunc(ts.nsec, 1000)));
}

fn writeAllFd(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        const n: isize = @bitCast(rc);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn fixedFromDouble(d: f64) wl.Fixed {
    const clamped = std.math.clamp(if (std.math.isFinite(d)) d else 0, -8_000_000, 8_000_000);
    return wl.Fixed.fromDouble(clamped);
}

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

pub fn init(self: *Manager) !void {
    self.* = .{};
    if (comptime !build_options.input_capture) return;
    self.timer = try server.wl_server.getEventLoop().addTimer(*Manager, tick, self);
    errdefer if (self.timer) |t| t.remove();
    self.global = try wl.Global.create(server.wl_server, Protocol, 1, *Manager, self, bind);
    self.session = server.session;
    if (self.session) |session| {
        session.events.active.add(&self.session_active);
        session.events.destroy.add(&self.session_destroy);
    }
    self.refreshZones();
    self.loadGrants();
    try self.timer.?.timerUpdate(100);
}

pub fn start(self: *Manager, ipc: [:0]const u8) void {
    if (comptime !build_options.input_capture) return;
    self.bootstrap = Bootstrap.create(ipc, build_options.input_capture_portal_unit, build_options.input_capture_portal_exe);
    if (self.bootstrap == null) log.warn("input-capture authorization endpoint unavailable", .{});
}

pub fn stop(self: *Manager) void {
    if (comptime !build_options.input_capture) return;
    while (self.sessions.items.len != 0) {
        const s = self.sessions.items[0];
        s.resource.sendClosed();
        s.destroy();
    }
    self.sessions.deinit(util.gpa);
    for (self.grants.items) |*entry| self.freeGrant(entry);
    self.grants.deinit(util.gpa);
    if (self.timer) |timer| timer.remove();
    self.timer = null;
    if (self.bootstrap) |b| b.destroy();
    self.bootstrap = null;
    if (self.global) |g| g.destroy();
    self.global = null;
    if (self.session != null) {
        self.session_active.link.remove();
        self.session_destroy.link.remove();
        self.session = null;
    }
}

fn activeChanged(listener: *wl.Listener(void)) void {
    const self: *Manager = @fieldParentPtr("session_active", listener);
    self.checkSafety();
}

fn sessionDestroyed(listener: *wl.Listener(*wlr.Session), _: *wlr.Session) void {
    const self: *Manager = @fieldParentPtr("session_destroy", listener);
    self.session_active.link.remove();
    self.session_destroy.link.remove();
    self.session = null;
    self.checkSafety();
}

fn tick(self: *Manager) c_int {
    if (self.bootstrap) |b| b.tick();
    if (self.owner != null and (self.bootstrap == null or !self.bootstrap.?.ownerAlive())) {
        self.revokeOwner();
    }
    self.refreshZones();
    self.checkSafety();
    if (self.pending_approval) |s| {
        if (nowMs() >= self.approval_deadline) self.resolveApproval(s, .cancel);
    }
    if (self.timer) |timer| timer.timerUpdate(if (self.enabled_session != null or self.pending_approval != null) 100 else 250) catch {};
    return 0;
}

fn checkSafety(self: *Manager) void {
    const s = self.enabled_session orelse return;
    if (server.lock_manager.state != .unlocked) {
        self.suspendSession(s, .lock);
    } else if (self.session) |session| {
        if (!session.active) self.suspendSession(s, .session_inactive);
    }
}

fn revokeOwner(self: *Manager) void {
    // Bridge loss expires transient grants and retires live sessions.
    var i: usize = 0;
    while (i < self.grants.items.len) {
        const entry = &self.grants.items[i];
        if (entry.grant.persist_mode == 1) {
            self.freeGrant(entry);
            _ = self.grants.swapRemove(i);
        } else i += 1;
    }
    for (self.sessions.items) |s| {
        if (s.live) self.retire(s, .transport);
    }
    self.owner = null;
    if (self.bootstrap) |b| b.revoke();
}

// ---------------------------------------------------------------------------
// Zones
// ---------------------------------------------------------------------------

fn refreshZones(self: *Manager) void {
    var zones: [policy.max_zones]policy.Zone = undefined;
    var scales: [policy.max_zones]f64 = undefined;
    var count: usize = 0;
    var it = server.om.outputs.iterator(.forward);
    while (it.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        var box: wlr.Box = undefined;
        server.om.output_layout.getBox(wlr_output, &box);
        if (box.empty()) continue;
        if (count == policy.max_zones) break;
        zones[count] = .{
            .width = @intCast(@max(0, box.width)),
            .height = @intCast(@max(0, box.height)),
            .x = box.x,
            .y = box.y,
        };
        scales[count] = wlr_output.scale;
        count += 1;
    }
    var changed = count != self.zone_count;
    if (!changed) {
        for (zones[0..count], 0..) |z, i| {
            const old = self.zones[i];
            if (z.width != old.width or z.height != old.height or z.x != old.x or z.y != old.y or scales[i] != self.zone_scales[i]) {
                changed = true;
                break;
            }
        }
    }
    if (!changed) return;
    const previous = self.zone_set;
    @memcpy(self.zones[0..count], zones[0..count]);
    @memcpy(self.zone_scales[0..count], scales[0..count]);
    self.zone_count = count;
    self.zone_set +%= 1;
    if (previous == 0) return; // initial population
    for (self.sessions.items) |s| {
        if (!s.live) continue;
        s.barriers.clearRetainingCapacity();
        if (self.enabled_session == s) self.suspendSession(s, .outputs_changed);
        s.resource.sendZonesChanged(previous);
    }
}

fn sendZones(self: *Manager, s: *Session, serial: u32) void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(util.gpa);
    for (self.zones[0..self.zone_count]) |z| {
        var record: [16]u8 = undefined;
        std.mem.writeInt(u32, record[0..4], z.width, .little);
        std.mem.writeInt(u32, record[4..8], z.height, .little);
        std.mem.writeInt(i32, record[8..12], z.x, .little);
        std.mem.writeInt(i32, record[12..16], z.y, .little);
        bytes.appendSlice(util.gpa, &record) catch {
            sendEmptyZones(s, serial, self.zone_set);
            return;
        };
    }
    var array = wl.Array{ .size = bytes.items.len, .alloc = bytes.items.len, .data = bytes.items.ptr };
    s.resource.sendZones(serial, self.zone_set, &array);
}

fn sendEmptyZones(s: *Session, serial: u32, zone_set: u32) void {
    var empty = wl.Array{ .size = 0, .alloc = 0, .data = null };
    s.resource.sendZones(serial, zone_set, &empty);
}

// ---------------------------------------------------------------------------
// Grants
// ---------------------------------------------------------------------------

fn freeGrant(self: *Manager, entry: *GrantEntry) void {
    _ = self;
    util.gpa.free(entry.grant.app_id);
    util.gpa.free(entry.grant.credential);
}

fn newCredential() [policy.credential_len:0]u8 {
    var bytes: [32]u8 = undefined;
    if (linux.getrandom(&bytes, bytes.len, 0) != bytes.len) {
        // Degraded entropy must never produce a predictable credential.
        @memset(&bytes, 0);
    }
    const hex = std.fmt.bytesToHex(bytes, .lower);
    var out: [policy.credential_len:0]u8 = undefined;
    @memcpy(out[0..policy.credential_len], &hex);
    out[policy.credential_len] = 0;
    return out;
}

fn grantsPath(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state = if (getenv("XDG_STATE_HOME")) |s| std.mem.span(s) else blk: {
        const home = getenv("HOME") orelse return null;
        break :blk std.fmt.bufPrint(&state_buf, "{s}/.local/state", .{std.mem.span(home)}) catch return null;
    };
    const path = std.fmt.bufPrint(buf, "{s}/aqueous/input-capture-grants.json", .{state}) catch return null;
    return path;
}

fn loadGrants(self: *Manager) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = grantsPath(&buf) orelse return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, util.gpa, .limited(256 * 1024)) catch return;
    defer util.gpa.free(bytes);
    const grants = policy.parseGrants(util.gpa, bytes) catch {
        log.warn("ignoring malformed input-capture grant store", .{});
        return;
    };
    for (grants) |g| {
        if (g.persist_mode != 2) {
            util.gpa.free(g.app_id);
            util.gpa.free(g.credential);
            continue;
        }
        self.grants.append(util.gpa, .{ .grant = g }) catch {
            util.gpa.free(g.app_id);
            util.gpa.free(g.credential);
            continue;
        };
        if (g.id >= self.next_grant_id) self.next_grant_id = g.id + 1;
    }
    util.gpa.free(grants);
}

fn saveGrants(self: *Manager) void {
    var durable: std.ArrayList(policy.Grant) = .empty;
    defer durable.deinit(util.gpa);
    for (self.grants.items) |entry| {
        if (entry.grant.persist_mode == 2) durable.append(util.gpa, entry.grant) catch return;
    }
    const bytes = policy.serializeGrants(util.gpa, durable.items) catch return;
    defer util.gpa.free(bytes);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = grantsPath(&buf) orelse return;
    const dir_path = std.fs.path.dirname(path) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir_path}, 0) catch return;
    // The store must never be world-readable; tighten the directory too.
    _ = linux.mkdirat(linux.AT.FDCWD, dir_z.ptr, 0o700);
    _ = linux.fchmodat(linux.AT.FDCWD, dir_z.ptr, 0o700);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return;
    var tmp_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const tmp_z = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{path}, 0) catch return;
    const fd = std.posix.openatZ(linux.AT.FDCWD, tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600) catch return;
    defer _ = std.c.close(fd);
    if (!writeAllFd(fd, bytes)) return;
    _ = linux.fchmod(fd, 0o600);
    if (linux.renameat(linux.AT.FDCWD, tmp_z.ptr, linux.AT.FDCWD, path_z.ptr) != 0) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp_z.ptr, 0);
    }
}

fn findGrant(self: *Manager, id: u32) ?*GrantEntry {
    for (self.grants.items) |*entry| if (entry.grant.id == id) return entry;
    return null;
}

fn revokeGrant(self: *Manager, id: u32) void {
    const entry = self.findGrant(id) orelse return;
    const durable = entry.grant.persist_mode == 2;
    self.freeGrant(entry);
    for (self.grants.items, 0..) |e, i| if (e.grant.id == id) {
        _ = self.grants.swapRemove(i);
        break;
    };
    if (durable) self.saveGrants();
    for (self.sessions.items) |s| {
        if (s.grant_id == id and s.live) self.retire(s, .grant_revoked);
    }
    if (self.owner) |b| b.resource.sendGrantRevoked(id);
}

// ---------------------------------------------------------------------------
// Wayland bridge: manager
// ---------------------------------------------------------------------------

fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
    if (self.bindings >= max_bindings) {
        client.postImplementationError("input capture manager limit exceeded");
        return;
    }
    const resource = Protocol.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    const b = util.gpa.create(Binding) catch {
        resource.destroy();
        client.postNoMemory();
        return;
    };
    b.* = .{ .manager = self, .resource = resource };
    self.bindings += 1;
    resource.setHandler(*Binding, request, bindingDestroyed, b);
}

fn bindingDestroyed(_: *Protocol, b: *Binding) void {
    const self = b.manager;
    if (self.owner == b) self.revokeOwner();
    for (self.sessions.items) |s| {
        if (s.binding == b) s.binding = null;
    }
    self.bindings -= 1;
    util.gpa.destroy(b);
}

fn request(resource: *Protocol, req: Protocol.Request, b: *Binding) void {
    const self = b.manager;
    // FDs must be closed even when admission fails, but only after claim has
    // validated the file identity.
    defer {
        if (req == .authorize) _ = std.c.close(req.authorize.capability);
    }
    if (req == .destroy) {
        resource.destroy();
        return;
    }
    if (!b.admit()) return;
    switch (req) {
        .destroy => unreachable,
        .authorize => |args| {
            var pid: c_int = 0;
            var uid: u32 = 0;
            var gid: u32 = 0;
            wl_client_get_credentials(resource.getClient(), &pid, &uid, &gid);
            if (self.owner == null and server.security_context_manager.lookupClient(resource.getClient()) == null and
                self.bootstrap != null and self.bootstrap.?.claim(args.capability, pid))
            {
                self.owner = b;
                resource.sendAuthorization(.available);
            } else if (self.bootstrap == null) {
                resource.sendAuthorization(.unsupported);
            } else {
                resource.sendAuthorization(.permission_denied);
            }
        },
        .get_session => |args| {
            if (self.sessions.items.len >= max_sessions) {
                resource.getClient().postImplementationError("input capture session limit exceeded");
                return;
            }
            const session_resource = SessionProtocol.create(resource.getClient(), 1, args.id) catch {
                resource.postNoMemory();
                return;
            };
            const s = util.gpa.create(Session) catch {
                session_resource.destroy();
                resource.postNoMemory();
                return;
            };
            s.* = .{
                .manager = self,
                .resource = session_resource,
                .binding = b,
                .live = self.owner == b,
            };
            self.sessions.append(util.gpa, s) catch {
                util.gpa.destroy(s);
                session_resource.destroy();
                resource.postNoMemory();
                return;
            };
            session_resource.setHandler(*Session, sessionRequest, sessionResourceDestroyed, s);
        },
        .list_grants => |args| {
            for (self.grants.items) |entry| {
                const app_z = util.gpa.dupeSentinel(u8, entry.grant.app_id, 0) catch continue;
                defer util.gpa.free(app_z);
                b.resource.sendGrant(args.serial, entry.grant.id, app_z.ptr, entry.grant.capabilities, entry.grant.persist_mode);
            }
            b.resource.sendGrantsDone(args.serial);
        },
        .revoke_grant => |args| self.revokeGrant(args.grant_id),
    }
}

extern fn wl_client_get_credentials(*wl.Client, *c_int, *u32, *u32) void;

// ---------------------------------------------------------------------------
// Wayland bridge: session
// ---------------------------------------------------------------------------

fn sessionResourceDestroyed(_: *SessionProtocol, s: *Session) void {
    s.destroy();
}

fn sessionRequest(resource: *SessionProtocol, req: SessionProtocol.Request, s: *Session) void {
    const self = s.manager;
    if (req == .destroy) {
        resource.destroy();
        return;
    }
    if (s.binding) |b| {
        if (!b.admit()) return;
    }
    if (!s.live) {
        switch (req) {
            .start => |args| resource.sendStarted(args.serial, .@"error", 0, "", 0, ""),
            .get_zones => |args| self.sendZones(s, args.serial),
            .enable => |args| resource.sendResult(args.serial, .@"error"),
            .disable => |args| resource.sendResult(args.serial, .@"error"),
            .release => |args| resource.sendResult(args.serial, .@"error"),
            .connect_eis => |args| resource.sendResult(args.serial, .@"error"),
            .cancel_start, .set_pointer_barriers => {},
            .destroy => unreachable,
        }
        return;
    }
    switch (req) {
        .destroy => unreachable,
        .start => |args| self.handleStart(s, args.serial, std.mem.span(args.app_id), args.capabilities, std.mem.span(args.restore_vendor), args.restore_version, std.mem.span(args.restore_credential), args.persist_mode),
        .cancel_start => |args| {
            if (self.pending_approval == s and s.state == .starting and s.start_serial == args.serial) {
                self.resolveApproval(s, .cancel);
            }
        },
        .get_zones => |args| {
            self.refreshZones();
            self.sendZones(s, args.serial);
        },
        .set_pointer_barriers => |args| self.handleBarriers(s, args.serial, args.zone_set, args.barriers),
        .enable => |args| {
            if (s.state != .approved or s.eis_ctx == null) {
                resource.sendResult(args.serial, .@"error");
                return;
            }
            if (self.enabled_session != null and self.enabled_session != s) {
                resource.sendResult(args.serial, .@"error");
                return;
            }
            s.state = .enabled;
            self.enabled_session = s;
            resource.sendResult(args.serial, .success);
        },
        .disable => |args| {
            if (s.state == .active) self.deactivate(s, null);
            if (self.enabled_session == s) self.enabled_session = null;
            if (s.state == .enabled or s.state == .active) s.state = .approved;
            resource.sendResult(args.serial, .success);
        },
        .release => |args| {
            if (s.state != .active or args.activation_id != s.activation_id) {
                resource.sendResult(args.serial, .@"error");
                return;
            }
            self.deactivate(s, null);
            if (args.have_position != 0) {
                const seat = server.input_manager.defaultSeat();
                seat.cursor.warpForPolicy(@intFromFloat(args.cursor_x.toDouble()), @intFromFloat(args.cursor_y.toDouble()));
            }
            resource.sendResult(args.serial, .success);
        },
        .connect_eis => |args| self.handleConnectEis(s, args.serial),
    }
}

fn handleStart(self: *Manager, s: *Session, serial: u32, app_id: []const u8, capabilities: u32, vendor: []const u8, version: u32, credential: []const u8, persist_mode: u32) void {
    if (s.state != .created or capabilities == 0 or capabilities & ~policy.cap_supported != 0 or persist_mode > 2 or app_id.len > policy.max_app_id_len) {
        s.resource.sendStarted(serial, .@"error", 0, "", 0, "");
        return;
    }
    s.app_id = util.gpa.dupeSentinel(u8, app_id, 0) catch {
        s.resource.sendStarted(serial, .@"error", 0, "", 0, "");
        return;
    };
    s.requested_capabilities = capabilities;
    s.requested_persist = persist_mode;
    s.start_serial = serial;

    if (std.mem.eql(u8, vendor, restore_vendor) and version == restore_version and policy.validCredential(credential)) {
        for (self.grants.items) |*entry| {
            if (!policy.restoreMatches(entry.grant, app_id, capabilities, persist_mode, credential)) continue;
            s.capabilities = capabilities;
            s.state = .approved;
            if (persist_mode == 0) {
                // Allow-once restore consumes the stored grant entirely.
                const gid = entry.grant.id;
                s.grant_id = 0;
                self.freeGrant(entry);
                for (self.grants.items, 0..) |e, i| if (e.grant.id == gid) {
                    _ = self.grants.swapRemove(i);
                    break;
                };
                self.saveGrants();
                s.resource.sendStarted(serial, .success, capabilities, "", 0, "");
            } else {
                const fresh = newCredential();
                util.gpa.free(entry.grant.credential);
                entry.grant.credential = util.gpa.dupe(u8, &fresh) catch {
                    s.resource.sendStarted(serial, .@"error", 0, "", 0, "");
                    return;
                };
                entry.owner_session = if (entry.grant.persist_mode == 1) s else null;
                s.grant_id = entry.grant.id;
                if (entry.grant.persist_mode == 2) self.saveGrants();
                s.resource.sendStarted(serial, .success, capabilities, restore_vendor, restore_version, &fresh);
            }
            return;
        }
    }

    if (self.pending_approval != null) {
        s.resource.sendStarted(serial, .@"error", 0, "", 0, "");
        return;
    }
    s.state = .starting;
    self.pending_approval = s;
    self.approval_deadline = nowMs() + approval_timeout_ms;
    s.resource.sendApprovalPending(serial, capabilities);
}

const ApprovalDecision = enum { once, remember, cancel };

fn resolveApproval(self: *Manager, s: *Session, decision: ApprovalDecision) void {
    if (self.pending_approval != s) return;
    self.pending_approval = null;
    if (decision == .cancel) {
        s.state = .created;
        s.resource.sendStarted(s.start_serial, .cancelled, 0, "", 0, "");
        return;
    }
    s.capabilities = s.requested_capabilities;
    s.state = .approved;
    if (decision == .remember and s.requested_persist >= 1) {
        const fresh = newCredential();
        const entry = GrantEntry{
            .grant = .{
                .id = self.next_grant_id,
                .app_id = util.gpa.dupe(u8, s.app_id) catch {
                    s.resource.sendStarted(s.start_serial, .success, s.capabilities, "", 0, "");
                    return;
                },
                .capabilities = s.capabilities,
                .persist_mode = s.requested_persist,
                .credential = util.gpa.dupe(u8, &fresh) catch {
                    s.resource.sendStarted(s.start_serial, .success, s.capabilities, "", 0, "");
                    return;
                },
            },
            .owner_session = if (s.requested_persist == 1) s else null,
        };
        self.grants.append(util.gpa, entry) catch {
            util.gpa.free(entry.grant.app_id);
            util.gpa.free(entry.grant.credential);
            s.resource.sendStarted(s.start_serial, .success, s.capabilities, "", 0, "");
            return;
        };
        self.next_grant_id += 1;
        s.grant_id = entry.grant.id;
        if (s.requested_persist == 2) self.saveGrants();
        s.resource.sendStarted(s.start_serial, .success, s.capabilities, restore_vendor, restore_version, &fresh);
    } else {
        s.resource.sendStarted(s.start_serial, .success, s.capabilities, "", 0, "");
    }
}

fn handleBarriers(self: *Manager, s: *Session, serial: u32, zone_set: u32, array: *wl.Array) void {
    s.barriers.clearRetainingCapacity();
    var failed: std.ArrayList(u32) = .empty;
    defer failed.deinit(util.gpa);
    const bytes = array.slice(u8);
    if (zone_set != self.zone_set or bytes.len % 20 != 0) {
        // Every id in a stale or malformed set fails.
        var i: usize = 0;
        while (i + 20 <= bytes.len) : (i += 20) {
            failed.append(util.gpa, std.mem.readInt(u32, bytes[i..][0..4], .little)) catch {};
        }
    } else {
        var i: usize = 0;
        while (i + 20 <= bytes.len) : (i += 20) {
            const b = policy.Barrier{
                .id = std.mem.readInt(u32, bytes[i..][0..4], .little),
                .x1 = std.mem.readInt(i32, bytes[i + 4 ..][0..4], .little),
                .y1 = std.mem.readInt(i32, bytes[i + 8 ..][0..4], .little),
                .x2 = std.mem.readInt(i32, bytes[i + 12 ..][0..4], .little),
                .y2 = std.mem.readInt(i32, bytes[i + 16 ..][0..4], .little),
            };
            var duplicate = false;
            for (s.barriers.items) |existing| if (existing.id == b.id) {
                duplicate = true;
                break;
            };
            if (duplicate or !policy.validateBarrier(self.zones[0..self.zone_count], b) or s.barriers.items.len >= policy.max_barriers) {
                failed.append(util.gpa, b.id) catch {};
                continue;
            }
            s.barriers.append(util.gpa, b.normalized()) catch {
                failed.append(util.gpa, b.id) catch {};
            };
        }
        s.barrier_zone_set = zone_set;
    }
    var out = wl.Array.fromArrayList(u32, failed);
    s.resource.sendBarriersResult(serial, &out);
}

fn handleConnectEis(self: *Manager, s: *Session, serial: u32) void {
    _ = self;
    if (s.eis_ctx != null or s.state == .created or s.state == .starting) {
        s.resource.sendResult(serial, .@"error");
        return;
    }
    const ctx = eis.eis_new(s) orelse {
        s.resource.sendResult(serial, .@"error");
        return;
    };
    if (eis.eis_setup_backend_fd(ctx) < 0) {
        _ = eis.eis_unref(ctx);
        s.resource.sendResult(serial, .@"error");
        return;
    }
    const client_fd = eis.eis_backend_fd_add_client(ctx);
    if (client_fd < 0) {
        _ = eis.eis_unref(ctx);
        s.resource.sendResult(serial, .@"error");
        return;
    }
    const fd = eis.eis_get_fd(ctx);
    s.eis_source = server.wl_server.getEventLoop().addFd(*Session, fd, .{ .readable = true }, eisReadable, s) catch {
        _ = std.c.close(client_fd);
        _ = eis.eis_unref(ctx);
        s.resource.sendResult(serial, .@"error");
        return;
    };
    s.eis_ctx = ctx;
    s.resource.sendEisFd(serial, client_fd);
    _ = std.c.close(client_fd);
}

fn eisReadable(fd: c_int, mask: wl.EventMask, s: *Session) c_int {
    _ = fd;
    _ = mask;
    const ctx = s.eis_ctx orelse return 0;
    if (eis.eis_dispatch(ctx) < 0) {
        s.manager.eisFailed(s, .transport);
        return 0;
    }
    while (eis.eis_get_event(ctx)) |event| {
        const kind = eis.eis_event_get_type(event);
        switch (kind) {
            eis.EVENT_CLIENT_CONNECT => {
                if (eis.eis_event_get_client(event)) |client| {
                    eis.eis_client_connect(client);
                    if (eis.eis_client_new_seat(client, "default")) |seat| {
                        if (s.capabilities & policy.cap_pointer != 0) {
                            eis.eis_seat_configure_capability(seat, eis.CAP_POINTER);
                            eis.eis_seat_configure_capability(seat, eis.CAP_BUTTON);
                            eis.eis_seat_configure_capability(seat, eis.CAP_SCROLL);
                        }
                        if (s.capabilities & policy.cap_keyboard != 0) {
                            eis.eis_seat_configure_capability(seat, eis.CAP_KEYBOARD);
                        }
                        eis.eis_seat_add(seat);
                        s.eis_seat = seat;
                    }
                }
            },
            eis.EVENT_SEAT_BIND => {
                if (eis.eis_event_get_seat(event)) |seat| {
                    if (s.capabilities & policy.cap_pointer != 0 and s.pointer_device == null and
                        eis.eis_event_seat_has_capability(event, eis.CAP_POINTER))
                    {
                        s.pointer_device = createPointerDevice(s, seat);
                    }
                    if (s.capabilities & policy.cap_keyboard != 0 and s.keyboard_device == null and
                        eis.eis_event_seat_has_capability(event, eis.CAP_KEYBOARD))
                    {
                        s.keyboard_device = createKeyboardDevice(s, seat);
                    }
                    s.devices_ready = s.devicesReady();
                }
            },
            eis.EVENT_CLIENT_DISCONNECT => {
                _ = eis.eis_event_unref(event);
                s.manager.eisFailed(s, .transport);
                return 0;
            },
            eis.EVENT_DEVICE_CLOSED => {
                const device = eis.eis_event_get_device(event);
                if (device != null and device == s.pointer_device) {
                    _ = eis.eis_device_unref(s.pointer_device.?);
                    s.pointer_device = null;
                } else if (device != null and device == s.keyboard_device) {
                    _ = eis.eis_device_unref(s.keyboard_device.?);
                    s.keyboard_device = null;
                }
                s.devices_ready = s.devicesReady();
                if (!s.devices_ready and s.state == .active) s.manager.suspendSession(s, .device);
            },
            else => {},
        }
        _ = eis.eis_event_unref(event);
    }
    return 0;
}

fn createPointerDevice(s: *Session, seat: *eis.EisSeat) ?*eis.EisDevice {
    const m = s.manager;
    const device = eis.eis_seat_new_device(seat) orelse return null;
    eis.eis_device_configure_type(device, eis.DEVICE_TYPE_VIRTUAL);
    eis.eis_device_configure_name(device, "aqueous-capture-pointer");
    eis.eis_device_configure_capability(device, eis.CAP_POINTER);
    eis.eis_device_configure_capability(device, eis.CAP_BUTTON);
    eis.eis_device_configure_capability(device, eis.CAP_SCROLL);
    // EI region offsets are unsigned: translate to the layout minimum while
    // portal zones keep signed layout coordinates.
    var min_x: i32 = 0;
    var min_y: i32 = 0;
    for (m.zones[0..m.zone_count], 0..) |z, i| {
        if (i == 0 or z.x < min_x) min_x = z.x;
        if (i == 0 or z.y < min_y) min_y = z.y;
    }
    for (m.zones[0..m.zone_count], 0..) |z, i| {
        const region = eis.eis_device_new_region(device) orelse continue;
        eis.eis_region_set_size(region, z.width, z.height);
        eis.eis_region_set_offset(region, @intCast(z.x - min_x), @intCast(z.y - min_y));
        eis.eis_region_set_physical_scale(region, m.zone_scales[i]);
        eis.eis_region_add(region);
        _ = eis.eis_region_unref(region);
    }
    eis.eis_device_add(device);
    eis.eis_device_resume(device);
    return device;
}

fn createKeyboardDevice(_: *Session, seat: *eis.EisSeat) ?*eis.EisDevice {
    const wlr_keyboard = server.input_manager.defaultSeat().wlr_seat.getKeyboard() orelse return null;
    const group: *KeyboardGroup = @ptrCast(@alignCast(wlr_keyboard.data));
    const keymap = group.config.keymap orelse return null;
    const str = keymap.getAsString(.text_v1) orelse return null;
    defer std.heap.c_allocator.free(std.mem.span(str));
    const span = std.mem.span(str);
    const fd = std.posix.memfd_create("aqueous-capture-keymap", 0) catch return null;
    defer _ = std.c.close(fd);
    if (!writeAllFd(fd, span)) return null;
    const device = eis.eis_seat_new_device(seat) orelse return null;
    eis.eis_device_configure_type(device, eis.DEVICE_TYPE_VIRTUAL);
    eis.eis_device_configure_name(device, "aqueous-capture-keyboard");
    eis.eis_device_configure_capability(device, eis.CAP_KEYBOARD);
    const km = eis.eis_device_new_keymap(device, eis.KEYMAP_TYPE_XKB, fd, span.len) orelse {
        _ = eis.eis_device_unref(device);
        return null;
    };
    eis.eis_keymap_add(km);
    _ = eis.eis_keymap_unref(km);
    eis.eis_device_add(device);
    eis.eis_device_resume(device);
    return device;
}

fn eisFailed(self: *Manager, s: *Session, reason: SessionProtocol.DisabledReason) void {
    if (s.state == .active) self.deactivate(s, null);
    if (self.enabled_session == s) self.enabled_session = null;
    if (s.state == .enabled) s.state = .approved;
    s.teardownEis();
    if (s.live) s.resource.sendDisabled(reason);
}

// ---------------------------------------------------------------------------
// Activation
// ---------------------------------------------------------------------------

fn activate(self: *Manager, s: *Session, seat: *Seat, crossing: policy.Crossing, target: Point) void {
    s.state = .active;
    self.activation_counter +%= 1;
    s.activation_id = self.activation_counter;
    s.emulating = true;
    s.pressed_button_count = 0;
    s.pressed_keys.clearRetainingCapacity();
    s.absolute_baseline = null;

    // Freeze the local cursor at the intersection; Activated reports the
    // unclipped target so the application keeps the overshoot.
    seat.cursor.warpForPolicy(@intFromFloat(crossing.point.x), @intFromFloat(crossing.point.y));
    seat.wlr_seat.keyboardNotifyClearFocus();
    seat.wlr_seat.pointerNotifyClearFocus();

    if (s.pointer_device) |d| eis.eis_device_start_emulating(d, s.activation_id);
    if (s.keyboard_device) |d| {
        eis.eis_device_start_emulating(d, s.activation_id);
        self.sendModifiers(s);
        // Transfer eligible physically held keys to the remote side.
        if (seat.wlr_seat.getKeyboard()) |wlr_keyboard| {
            const group: *KeyboardGroup = @ptrCast(@alignCast(wlr_keyboard.data));
            for (group.pressed.keys()) |code| {
                eis.eis_device_keyboard_key(d, code, true);
                s.pressed_keys.put(util.gpa, code, {}) catch {};
            }
        }
        eis.eis_device_frame(d, nowUsec());
    }
    s.resource.sendActivated(s.activation_id, fixedFromDouble(target.x), fixedFromDouble(target.y), crossing.barrier_id);
}

fn deactivate(self: *Manager, s: *Session, reason: ?SessionProtocol.DisabledReason) void {
    _ = self;
    if (s.state != .active) return;
    if (s.emulating) {
        if (s.pointer_device) |d| {
            for (s.pressed_buttons[0..s.pressed_button_count]) |button| eis.eis_device_button_button(d, button, false);
            eis.eis_device_stop_emulating(d);
        }
        if (s.keyboard_device) |d| {
            for (s.pressed_keys.keys()) |code| eis.eis_device_keyboard_key(d, code, false);
            eis.eis_device_stop_emulating(d);
        }
        s.emulating = false;
    }
    s.pressed_button_count = 0;
    s.pressed_keys.clearRetainingCapacity();
    const seat = server.input_manager.defaultSeat();
    s.resource.sendDeactivated(s.activation_id, fixedFromDouble(seat.cursor.wlr_cursor.x), fixedFromDouble(seat.cursor.wlr_cursor.y));
    s.state = if (reason == null) .enabled else .approved;
    // Restore local delivery focus; keys still physically held were consumed
    // by the remote side and are not re-delivered locally.
    seat.resyncKeyboardFocus();
    seat.cursor.updateState();
}

fn suspendSession(self: *Manager, s: *Session, reason: SessionProtocol.DisabledReason) void {
    if (s.state == .active) self.deactivate(s, reason);
    if (self.enabled_session == s) self.enabled_session = null;
    if (s.state == .enabled) s.state = .approved;
    s.resource.sendDisabled(reason);
}

fn retire(self: *Manager, s: *Session, reason: SessionProtocol.DisabledReason) void {
    if (s.state == .active) self.deactivate(s, reason);
    if (self.enabled_session == s) self.enabled_session = null;
    if (self.pending_approval == s) self.pending_approval = null;
    s.teardownEis();
    s.live = false;
    s.state = .created;
    s.resource.sendClosed();
}

fn sendModifiers(_: *Manager, s: *Session) void {
    const device = s.keyboard_device orelse return;
    const wlr_keyboard = server.input_manager.defaultSeat().wlr_seat.getKeyboard() orelse return;
    const group: *KeyboardGroup = @ptrCast(@alignCast(wlr_keyboard.data));
    const mods = group.state.modifiers;
    eis.eis_device_keyboard_send_xkb_modifiers(device, mods.depressed, mods.latched, mods.locked, mods.group);
}

fn emergencyChord(_: *Manager, keyboard: *Keyboard) bool {
    const group = keyboard.group orelse return false;
    _ = group.config.keymap orelse return false;
    const mods = group.state.getModifiers();
    return mods.ctrl and mods.alt;
}

fn maybeActivate(self: *Manager, s: *Session, seat: *Seat, from: Point, to: Point) bool {
    if (!s.devices_ready or s.barrier_zone_set != self.zone_set) {
        return false;
    }
    const crossing = policy.findCrossing(self.zones[0..self.zone_count], s.barriers.items, from, to) orelse {
        return false;
    };
    self.activate(s, seat, crossing, to);
    return true;
}

// ---------------------------------------------------------------------------
// Input interception (called from Seat.processEvents)
// ---------------------------------------------------------------------------

pub fn intercept(self: *Manager, seat: *Seat, event: Seat.Event) bool {
    if (comptime !build_options.input_capture) return false;
    if (seat != server.input_manager.defaultSeat()) return false;

    // Approval decisions are physical-keyboard-only and precede everything.
    if (self.pending_approval) |s| {
        if (event == .keyboard_key) {
            const ev = event.keyboard_key;
            if (!ev.keyboard.device.virtual) {
                const code = ev.key.keycode;
                if (code == key_enter or code == key_esc or code == key_r) {
                    if (ev.key.state == .pressed) {
                        if (code == key_esc) {
                            self.resolveApproval(s, .cancel);
                        } else if (code == key_r) {
                            self.resolveApproval(s, if (s.requested_persist >= 1) .remember else .once);
                        } else {
                            self.resolveApproval(s, .once);
                        }
                    }
                    ev.keyboard.dropEvent();
                    return true;
                }
            }
        }
    }

    const s = self.enabled_session orelse return false;
    if (!s.live) return false;
    if (server.lock_manager.state != .unlocked) {
        self.suspendSession(s, .lock);
        return false;
    }
    if (server.session) |session| {
        if (!session.active) {
            self.suspendSession(s, .session_inactive);
            return false;
        }
    }
    if (seat.drag != .none or server.aqueous.interactiveDragActive()) {
        if (s.state == .active) self.suspendSession(s, .device);
        return false;
    }

    if (s.state == .active) {
        switch (event) {
            .keyboard_key => |ev| {
                if (ev.keyboard.device.virtual) return false;
                // The emergency chord stays compositor-controlled regardless
                // of which capabilities the session captured.
                if (ev.key.state == .pressed and ev.key.keycode == key_esc and self.emergencyChord(ev.keyboard)) {
                    self.suspendSession(s, .emergency);
                    ev.keyboard.dropEvent();
                    return true;
                }
                if (s.capabilities & policy.cap_keyboard == 0) return false;
                self.forwardKey(s, ev);
                ev.keyboard.dropEvent();
                return true;
            },
            .keyboard_modifiers => |ev| {
                if (!ev.keyboard.device.virtual and s.capabilities & policy.cap_keyboard != 0) {
                    if (s.keyboard_device) |d| {
                        eis.eis_device_keyboard_send_xkb_modifiers(d, ev.modifiers.depressed, ev.modifiers.latched, ev.modifiers.locked, ev.modifiers.group);
                    }
                }
                return false; // normal dispatch keeps physical XKB/LED state in sync
            },
            .keyboard_keymap => {
                self.suspendSession(s, .keymap);
                return false;
            },
            .pointer_motion_relative => |ev| {
                if (ev.virtual) return false;
                if (s.pointer_device) |d| {
                    eis.eis_device_pointer_motion(d, ev.delta_x, ev.delta_y);
                    eis.eis_device_frame(d, @as(u64, ev.time_msec) * 1000);
                }
                s.absolute_baseline = null;
                return true;
            },
            .pointer_motion_absolute => |ev| {
                if (ev.virtual) return false;
                var mapping = ev.mapping;
                if (mapping.empty()) server.om.output_layout.getBox(null, &mapping);
                const target = Point{
                    .x = @as(f64, @floatFromInt(mapping.x)) + @as(f64, @floatFromInt(mapping.width)) * ev.x,
                    .y = @as(f64, @floatFromInt(mapping.y)) + @as(f64, @floatFromInt(mapping.height)) * ev.y,
                };
                if (s.absolute_baseline) |prev| {
                    if (s.pointer_device) |d| {
                        eis.eis_device_pointer_motion(d, target.x - prev.x, target.y - prev.y);
                        eis.eis_device_frame(d, @as(u64, ev.time_msec) * 1000);
                    }
                }
                s.absolute_baseline = target;
                return true;
            },
            .pointer_button => |ev| {
                if (ev.virtual) return false;
                if (s.pointer_device) |d| {
                    eis.eis_device_button_button(d, ev.button, ev.state == .pressed);
                    eis.eis_device_frame(d, @as(u64, ev.time_msec) * 1000);
                }
                if (ev.state == .pressed) {
                    if (s.pressed_button_count < s.pressed_buttons.len) {
                        s.pressed_buttons[s.pressed_button_count] = ev.button;
                        s.pressed_button_count += 1;
                    }
                } else {
                    for (s.pressed_buttons[0..s.pressed_button_count], 0..) |button, i| if (button == ev.button) {
                        s.pressed_button_count -= 1;
                        s.pressed_buttons[i] = s.pressed_buttons[s.pressed_button_count];
                        break;
                    };
                }
                return true;
            },
            .pointer_axis => |ev| {
                if (ev.virtual) return false;
                if (s.pointer_device) |d| {
                    const horizontal = ev.orientation == .horizontal_scroll;
                    if (ev.delta_discrete != 0) {
                        eis.eis_device_scroll_discrete(d, if (horizontal) ev.delta_discrete else 0, if (horizontal) 0 else ev.delta_discrete);
                    } else if (ev.delta != 0) {
                        eis.eis_device_scroll_delta(d, if (horizontal) ev.delta else 0, if (horizontal) 0 else ev.delta);
                    } else {
                        eis.eis_device_scroll_stop(d, horizontal, !horizontal);
                    }
                    eis.eis_device_frame(d, @as(u64, ev.time_msec) * 1000);
                }
                return true;
            },
            .pointer_frame => {
                if (s.pointer_device) |d| eis.eis_device_frame(d, nowUsec());
                return true;
            },
            else => {
                // Gestures and other local-control input restore local control.
                self.suspendSession(s, .device);
                return false;
            },
        }
    }

    // Armed but not active: detect barrier crossings on unclipped motion.
    switch (event) {
        .pointer_motion_relative => |ev| {
            if (ev.virtual) return false;
            const from = Point{ .x = seat.cursor.wlr_cursor.x, .y = seat.cursor.wlr_cursor.y };
            const to = Point{ .x = from.x + ev.delta_x, .y = from.y + ev.delta_y };
            return self.maybeActivate(s, seat, from, to);
        },
        .pointer_motion_absolute => |ev| {
            if (ev.virtual) return false;
            var mapping = ev.mapping;
            if (mapping.empty()) server.om.output_layout.getBox(null, &mapping);
            const from = Point{ .x = seat.cursor.wlr_cursor.x, .y = seat.cursor.wlr_cursor.y };
            const to = Point{
                .x = @as(f64, @floatFromInt(mapping.x)) + @as(f64, @floatFromInt(mapping.width)) * ev.x,
                .y = @as(f64, @floatFromInt(mapping.y)) + @as(f64, @floatFromInt(mapping.height)) * ev.y,
            };
            return self.maybeActivate(s, seat, from, to);
        },
        else => return false,
    }
}

fn forwardKey(self: *Manager, s: *Session, ev: Seat.KeyboardKey) void {
    const press = ev.key.state == .pressed;
    if (s.keyboard_device) |d| {
        eis.eis_device_keyboard_key(d, ev.key.keycode, press);
    }
    // Keep physical XKB state and per-keyboard held-key bookkeeping in sync
    // without bindings, input-method grabs or local client delivery.
    if (ev.keyboard.group) |group| {
        if (group.state.xkb_state) |state| _ = state.updateKey(ev.key.keycode + 8, if (press) .down else .up);
    }
    if (press) {
        if (ev.keyboard.pressed.count() < KeyboardGroup.pressed_count_max) {
            ev.keyboard.pressed.putAssumeCapacity(ev.key.keycode, {});
        }
        s.pressed_keys.put(util.gpa, ev.key.keycode, {}) catch {};
    } else {
        _ = ev.keyboard.pressed.swapRemove(ev.key.keycode);
        _ = s.pressed_keys.swapRemove(ev.key.keycode);
    }
    self.sendModifiers(s);
    if (s.keyboard_device) |d| eis.eis_device_frame(d, @as(u64, ev.key.time_msec) * 1000);
}

/// Touch/tablet input restores local control (called from Cursor.zig).
pub fn noteLocalControl(self: *Manager) void {
    if (comptime !build_options.input_capture) return;
    const s = self.enabled_session orelse return;
    if (s.state == .active) self.suspendSession(s, .device);
}

pub fn testOwner(self: *Manager, pid: c_int) void {
    if (comptime build_options.input_capture_testing) {
        if (self.bootstrap) |b| b.testOwner(pid);
    }
}
