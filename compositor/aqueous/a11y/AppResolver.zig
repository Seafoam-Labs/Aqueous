// SPDX-License-Identifier: GPL-3.0-only
//! Cached, nonblocking application identity resolution for pointer queries.
//!
//! AT-SPI registry and tree traversal live in AtSpiTransport and run from the
//! manager's event loop. QueryPointer only reads this cache; an absent,
//! incomplete, or ambiguous result degrades to app+PID or PID only.

const AppResolver = @This();

const std = @import("std");
const Window = @import("../Window.zig");
const util = @import("../util.zig");
const identity_types = @import("Identity.zig");
const AtSpiTransport = @import("AtSpiTransport.zig");

const log = std.log.scoped(.a11y);

pub const max_entries = 32;
pub const max_applications = AtSpiTransport.max_apps;
pub const max_candidates_per_app = AtSpiTransport.max_candidates_per_app;

pub const Identity = struct {
    app_dbus_name: ?[:0]const u8 = null,
    toplevel_object_path: ?[:0]const u8 = null,
    pid: ?i32 = null,
};

const CachedCandidate = struct {
    path: ?[:0]u8 = null,
    name: ?[:0]u8 = null,
    app_id: ?[:0]u8 = null,
    role: u32 = 0,
    extents: ?identity_types.Rect = null,
};

const CachedApplication = struct {
    active: bool = false,
    bus_name: ?[:0]u8 = null,
    pid: i32 = 0,
    app_id: ?[:0]u8 = null,
    complete: bool = false,
    candidates: [max_candidates_per_app]CachedCandidate = @splat(.{}),
    candidate_count: usize = 0,
};

const Entry = struct {
    active: bool = false,
    ref: Window.Ref = undefined,
    pid: i32 = 0,

    title: ?[:0]u8 = null,
    app_id: ?[:0]u8 = null,
    box: identity_types.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    has_box: bool = false,
    metadata_valid: bool = false,
    explicit: bool = false,
    app_dbus_name: ?[:0]u8 = null,
    toplevel_object_path: ?[:0]u8 = null,
};

entries: [max_entries]Entry = @splat(.{}),
applications: [max_applications]CachedApplication = @splat(.{}),
transport: ?AtSpiTransport = null,
applications_ready: bool = false,
match_pending: bool = false,
refresh_pending: bool = false,

pub fn init(self: *AppResolver) void {
    self.* = .{};
}

pub fn deinit(self: *AppResolver) void {
    self.stop();
    self.clearEntries();
    self.* = .{};
}

fn clearIdentity(entry: *Entry) void {
    if (entry.app_dbus_name) |value| util.gpa.free(value);
    if (entry.toplevel_object_path) |value| util.gpa.free(value);
    entry.app_dbus_name = null;
    entry.toplevel_object_path = null;
}

fn clearMetadata(entry: *Entry) void {
    if (entry.title) |value| util.gpa.free(value);
    if (entry.app_id) |value| util.gpa.free(value);
    entry.title = null;
    entry.app_id = null;
    entry.metadata_valid = false;
}

fn clearCandidate(candidate: *CachedCandidate) void {
    if (candidate.path) |value| util.gpa.free(value);
    if (candidate.name) |value| util.gpa.free(value);
    if (candidate.app_id) |value| util.gpa.free(value);
    candidate.* = .{};
}

fn clearApplication(application: *CachedApplication) void {
    if (application.bus_name) |value| util.gpa.free(value);
    if (application.app_id) |value| util.gpa.free(value);
    for (&application.candidates) |*candidate| clearCandidate(candidate);
    application.* = .{};
}

fn clearApplications(self: *AppResolver) void {
    for (&self.applications) |*application| clearApplication(application);
    self.applications_ready = false;
}

fn clearEntries(self: *AppResolver) void {
    for (&self.entries) |*entry| {
        clearIdentity(entry);
        clearMetadata(entry);
        entry.* = .{};
    }
}

fn removeAt(self: *AppResolver, index: usize) void {
    clearIdentity(&self.entries[index]);
    clearMetadata(&self.entries[index]);
    self.entries[index] = .{};
}

fn metadataTooLong(value: ?[*:0]const u8) bool {
    const pointer = value orelse return false;
    return std.mem.span(pointer).len >= AtSpiTransport.max_string;
}

fn metadataStringEqual(stored: ?[:0]const u8, current: ?[*:0]const u8) bool {
    if (stored == null or current == null) return stored == null and current == null;
    return std.mem.eql(u8, stored.?, std.mem.span(current.?));
}

fn metadataMatches(entry: *const Entry, window: *Window) bool {
    if (metadataTooLong(window.getTitle()) or metadataTooLong(window.getAppId())) return false;
    return entry.metadata_valid and
        metadataStringEqual(entry.title, window.getTitle()) and
        metadataStringEqual(entry.app_id, window.getAppId());
}

fn dupeBounded(value: []const u8, comptime maximum: usize) ![:0]u8 {
    if (value.len >= maximum) return error.StringTooLong;
    return util.gpa.dupeSentinel(u8, value, 0);
}

fn find(self: *AppResolver, ref: Window.Ref) ?usize {
    for (&self.entries, 0..) |*entry, index| {
        if (entry.active and std.meta.eql(entry.ref, ref)) return index;
    }
    return null;
}

fn newEntry(self: *AppResolver) ?usize {
    for (&self.entries, 0..) |*entry, index| {
        if (!entry.active) {
            entry.* = .{ .active = true };
            return index;
        }
    }
    return null;
}

fn dupeOptional(value: ?[*:0]const u8) !?[:0]u8 {
    const pointer = value orelse return null;
    return try dupeBounded(std.mem.span(pointer), AtSpiTransport.max_string);
}

fn updateEntry(self: *AppResolver, entry: *Entry, window: *Window) void {
    _ = self;
    clearIdentity(entry);
    clearMetadata(entry);
    entry.ref = window.ref;
    entry.pid = window.unreliablePid();

    entry.box = .{
        .x = window.box.x,
        .y = window.box.y,
        .width = window.box.width,
        .height = window.box.height,
    };
    entry.has_box = window.box.width > 0 and window.box.height > 0;
    entry.explicit = false;

    entry.title = dupeOptional(window.getTitle()) catch {
        entry.metadata_valid = false;
        return;
    };
    entry.app_id = dupeOptional(window.getAppId()) catch {
        if (entry.title) |value| util.gpa.free(value);
        entry.title = null;
        entry.metadata_valid = false;
        return;
    };
    entry.metadata_valid = true;
}

/// Register an optional explicit AT-SPI identity. The strings are copied and
/// remain valid until the window metadata changes, lifecycle invalidation, or
/// resolver destruction.
pub fn register(
    self: *AppResolver,
    window: *Window,
    app_dbus_name: [:0]const u8,
    toplevel_object_path: [:0]const u8,
) !void {
    const index = self.find(window.ref) orelse self.newEntry() orelse return error.TooManyWindows;
    const entry = &self.entries[index];
    updateEntry(self, entry, window);
    if (!entry.metadata_valid) return error.InvalidWindowMetadata;
    const app_copy = try dupeBounded(app_dbus_name, AtSpiTransport.max_bus_name);
    errdefer util.gpa.free(app_copy);
    const path_copy = try dupeBounded(toplevel_object_path, AtSpiTransport.max_path);
    errdefer util.gpa.free(path_copy);
    entry.explicit = true;
    entry.app_dbus_name = app_copy;
    entry.toplevel_object_path = path_copy;
}

/// Invalidate all identity state for a window. A later resolve may still return
/// its PID, but never a stale AT-SPI object path.
pub fn invalidate(self: *AppResolver, ref: Window.Ref) void {
    if (self.find(ref)) |index| self.removeAt(index);
    self.match_pending = true;
    self.refresh_pending = true;
}

fn transportDisconnected(self: *AppResolver) void {
    self.clearApplications();
    for (&self.entries) |*entry| {
        // Explicit registration is independent of registry availability. It
        // must survive a transient AT-SPI disconnect; discovered identities
        // are the only ones that need to be revoked here.
        if (!entry.explicit) clearIdentity(entry);
    }
    self.match_pending = true;
    self.refresh_pending = false;
}

fn snapshotCallback(user: ?*anyopaque, snapshot: *const AtSpiTransport.Snapshot) callconv(.c) void {
    const self: *AppResolver = @ptrCast(@alignCast(user orelse return));
    self.replaceApplications(snapshot);
}

fn disconnectedCallback(user: ?*anyopaque) callconv(.c) void {
    const self: *AppResolver = @ptrCast(@alignCast(user orelse return));
    self.transportDisconnected();
}

fn copyCachedString(destination: *?[:0]u8, source: []const u8) !void {
    destination.* = try dupeBounded(source, AtSpiTransport.max_path);
}

fn replaceApplications(self: *AppResolver, snapshot: *const AtSpiTransport.Snapshot) void {
    self.clearApplications();
    const count = @min(snapshot.app_count, max_applications);
    for (snapshot.apps[0..count], 0..) |*source, index| {
        var application = &self.applications[index];
        application.* = .{ .active = true, .pid = if (source.has_pid) source.pid else 0, .complete = source.complete };
        if (AtSpiTransport.bytes(&source.bus_name).len != 0) {
            copyCachedString(&application.bus_name, AtSpiTransport.bytes(&source.bus_name)) catch {
                application.complete = false;
            };
        } else {
            application.complete = false;
        }
        if (source.has_app_id) {
            copyCachedString(&application.app_id, AtSpiTransport.bytes(&source.app_id)) catch {
                application.complete = false;
            };
        }
        const candidate_count = @min(source.candidate_count, max_candidates_per_app);
        application.candidate_count = candidate_count;
        for (source.candidates[0..candidate_count], 0..) |*source_candidate, candidate_index| {
            var candidate = &application.candidates[candidate_index];
            copyCachedString(&candidate.path, AtSpiTransport.bytes(&source_candidate.path)) catch {
                application.complete = false;
                continue;
            };
            if (source_candidate.has_name) {
                copyCachedString(&candidate.name, AtSpiTransport.bytes(&source_candidate.name)) catch {
                    application.complete = false;
                };
            }
            if (source_candidate.has_app_id) {
                copyCachedString(&candidate.app_id, AtSpiTransport.bytes(&source_candidate.app_id)) catch {
                    application.complete = false;
                };
            }
            candidate.role = source_candidate.role;
            if (source_candidate.has_extents) candidate.extents = .{
                .x = source_candidate.x,
                .y = source_candidate.y,
                .width = source_candidate.width,
                .height = source_candidate.height,
            };
        }
    }
    self.applications_ready = true;
    for (&self.entries) |*entry| {
        if (!entry.explicit) clearIdentity(entry);
    }
    self.match_pending = true;
    self.refresh_pending = false;
}

fn assignIdentity(entry: *Entry, result: identity_types.Match) void {
    clearIdentity(entry);
    const app_name = result.app_dbus_name orelse return;
    const app_copy = dupeBounded(app_name, AtSpiTransport.max_bus_name) catch return;
    if (result.toplevel_object_path) |path| {
        const path_copy = dupeBounded(path, AtSpiTransport.max_path) catch {
            util.gpa.free(app_copy);
            return;
        };
        entry.app_dbus_name = app_copy;
        entry.toplevel_object_path = path_copy;
    } else {
        entry.app_dbus_name = app_copy;
    }
}

fn matchEntry(self: *AppResolver, entry: *Entry) identity_types.Match {
    var candidate_storage: [max_applications][max_candidates_per_app]identity_types.Candidate = undefined;
    var application_storage: [max_applications]identity_types.Application = undefined;
    var application_count: usize = 0;
    for (&self.applications) |*application| {
        if (!application.active) continue;
        const view_index = application_count;
        const candidate_count = @min(application.candidate_count, max_candidates_per_app);
        for (application.candidates[0..candidate_count], 0..) |*candidate, candidate_index| {
            candidate_storage[view_index][candidate_index] = .{
                .path = candidate.path orelse "",
                .name = candidate.name,
                .app_id = candidate.app_id,
                .role = candidate.role,
                .extents = candidate.extents,
            };
        }
        application_storage[view_index] = .{
            .bus_name = application.bus_name orelse "",
            .pid = application.pid,
            .app_id = application.app_id,
            .complete = application.complete,
            .candidates = candidate_storage[view_index][0..candidate_count],
        };
        application_count += 1;
    }
    return identity_types.match(application_storage[0..application_count], .{
        .pid = entry.pid,
        .title = entry.title,
        .app_id = entry.app_id,
        .box = if (entry.has_box) entry.box else null,
    });
}

fn matchPending(self: *AppResolver) void {
    if (!self.match_pending) return;
    self.match_pending = false;
    for (&self.entries) |*entry| {
        if (!entry.active or entry.explicit or !entry.metadata_valid) continue;
        assignIdentity(entry, self.matchEntry(entry));
    }
}

/// Start lazy discovery. Failure is intentionally nonfatal: pointer queries
/// continue with their cached/PID-only results.
pub fn start(self: *AppResolver, session_address: ?[:0]const u8, atspi_address: ?[:0]const u8) void {
    if (self.transport) |*transport| transport.deinit();
    self.transport = null;
    self.clearApplications();
    for (&self.entries) |*entry| {
        if (!entry.explicit) clearIdentity(entry);
    }
    self.match_pending = true;
    self.refresh_pending = false;
    if (session_address == null and atspi_address == null) return;
    const callbacks = AtSpiTransport.Callbacks{
        .user = self,
        .snapshot = snapshotCallback,
        .disconnected = disconnectedCallback,
    };
    self.transport = AtSpiTransport.create(session_address, atspi_address, &callbacks) catch |err| {
        log.debug("AT-SPI transport unavailable: {}", .{err});
        return;
    };
    self.transport.?.start() catch |err| {
        log.debug("AT-SPI discovery unavailable: {}", .{err});
        self.transport.?.deinit();
        self.transport = null;
    };
}

pub fn stop(self: *AppResolver) void {
    if (self.transport) |*transport| transport.deinit();
    self.transport = null;
    self.clearApplications();
    for (&self.entries) |*entry| {
        // A temporary manager stop must not discard cooperating clients'
        // explicit registrations. Full teardown uses deinit/clearEntries.
        if (entry.explicit) continue;
        clearIdentity(entry);
        clearMetadata(entry);
        entry.* = .{};
    }
    self.match_pending = false;
    self.refresh_pending = false;
}

pub fn process(self: *AppResolver) void {
    if (self.transport) |*transport| {
        transport.process() catch self.transportDisconnected();
        if (self.refresh_pending) {
            self.refresh_pending = false;
            transport.refresh();
        }
    } else {
        self.refresh_pending = false;
    }
    self.matchPending();
}

pub fn fd(self: *const AppResolver) c_int {
    if (self.transport) |*transport| return transport.fd();
    return -1;
}

pub fn events(self: *const AppResolver) AtSpiTransport.FdEvents {
    if (self.transport) |*transport| return transport.events();
    return .{};
}

pub fn timeoutMs(self: *const AppResolver) ?c_int {
    if (self.transport) |*transport| return transport.timeoutMs();
    return null;
}

pub fn connected(self: *const AppResolver) bool {
    if (self.transport) |*transport| return transport.connected();
    return false;
}

pub fn pending(self: *const AppResolver) bool {
    return self.match_pending or self.refresh_pending;
}

/// Resolve the application portion of a non-window client surface. There is
/// no trustworthy toplevel path without window metadata, so only a unique
/// application identity is returned in addition to the PID.
pub fn resolvePid(self: *AppResolver, pid: i32) Identity {
    if (pid <= 0) return .{ .pid = null };
    var found: ?*CachedApplication = null;
    var matches: usize = 0;
    for (&self.applications) |*application| {
        if (!application.active) continue;
        // As in Identity.match, an unknown PID prevents proving uniqueness
        // across the complete registry snapshot.
        if (application.pid <= 0) return .{ .pid = pid };
        if (application.pid == pid) {
            matches += 1;
            found = application;
        }
    }
    if (matches != 1) return .{ .pid = pid };
    const application = found orelse return .{ .pid = pid };
    return .{
        .app_dbus_name = application.bus_name,
        .pid = pid,
    };
}

/// Resolve only from cached data. New or changed windows are matched by the
/// next manager process pass; this function never performs D-Bus or tree I/O.
pub fn resolve(self: *AppResolver, window: *Window) ?Identity {
    if (window.state != .mapped or window.impl == .destroying) {
        self.invalidate(window.ref);
        return null;
    }
    const existing = self.find(window.ref);
    const pid = window.unreliablePid();
    if (pid <= 0) {
        if (existing) |index| {
            const entry = &self.entries[index];
            if (entry.explicit and entry.metadata_valid and metadataMatches(entry, window)) {
                return .{
                    .app_dbus_name = entry.app_dbus_name,
                    .toplevel_object_path = entry.toplevel_object_path,
                    .pid = null,
                };
            }
        }
        self.invalidate(window.ref);
        return null;
    }

    const index = existing orelse self.newEntry() orelse return .{ .pid = pid };
    const entry = &self.entries[index];
    if (existing == null or !metadataMatches(entry, window) or entry.pid != pid) {
        updateEntry(self, entry, window);
        self.match_pending = true;
        if (!self.applications_ready) self.refresh_pending = true;
    }
    return .{
        .app_dbus_name = if (entry.app_dbus_name) |value| value else null,
        .toplevel_object_path = if (entry.toplevel_object_path) |value| value else null,
        .pid = pid,
    };
}
