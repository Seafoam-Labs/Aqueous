// SPDX-License-Identifier: GPL-3.0-only
//! Accessibility manager lifecycle and compositor integration.

const Manager = @This();

const std = @import("std");
const linux = std.os.linux;
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const server = &@import("../main.zig").server;
const util = @import("../util.zig");
const types = @import("types.zig");
const KeyboardMonitor = @import("KeyboardMonitor.zig");
const DbusTransport = @import("DbusTransport.zig");
const PointerLocator = @import("PointerLocator.zig");

const log = std.log.scoped(.a11y);

pub const Policy = types.ScreenReaderPolicy;
pub const max_senders = KeyboardMonitor.max_clients;
const owner_status_filename = "a11y-screen-reader-owner";
const owner_runtime_mask: u32 = linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM |
    linux.IN.DELETE | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;
// Observe completed writes only: IN_MODIFY would race in-place truncating
// writers and could briefly publish an empty/unavailable state.
const owner_instance_mask: u32 = linux.IN.MOVED_TO | linux.IN.CLOSE_WRITE |
    linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF |
    linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;

const Sender = struct {
    id: KeyboardMonitor.ClientId,
    name: [:0]u8,
    uid: u32,
    pid: i32,
};

pub const StatusSnapshot = struct {
    state: []const u8,
    monitoring_enabled: bool,
    grab_active: bool,
    watcher_count: usize,
    pointer_requester_count: usize,
    screen_reader: []const u8,
    owner_state: []const u8,
};

launch_allowed: bool = false,
policy: Policy = .disabled,
monitoring_enabled: bool = false,
started: bool = false,
bus_available: bool = false,
transport: DbusTransport = .{},
fd_source: ?*wl.EventSource = null,
timer_source: ?*wl.EventSource = null,
resolver_fd_source: ?*wl.EventSource = null,
resolver_timer_source: ?*wl.EventSource = null,
resolver_fd: c_int = -1,
recovery_timer: ?*wl.EventSource = null,
recovery_pending: bool = false,
owner_watch_source: ?*wl.EventSource = null,
owner_watch_fd: c_int = -1,
owner_runtime_wd: i32 = -1,
owner_instance_wd: i32 = -1,
owner_state: types.ScreenReaderOwnerState = .unavailable,
keyboard: KeyboardMonitor = .{},
senders: [max_senders]?Sender = @splat(null),
pointer: PointerLocator = .{},
expected_session: ?[:0]const u8 = null,
last_dropped_signals: u64 = 0,
last_name_owned: bool = false,

pub fn init(self: *Manager, policy: Policy, launch_allowed: bool) void {
    self.* = .{
        .launch_allowed = launch_allowed,
        .policy = policy,
    };
    self.keyboard.init();
    self.pointer.init();
    self.expected_session = if (std.c.getenv("XDG_SESSION_ID")) |value| std.mem.span(value) else null;
    self.monitoring_enabled = self.policy == .enabled or (self.policy == .auto and self.autoMonitoringEnabled());
    self.syncOwnerWatch();
    self.writePolicyFile();
}

fn writePolicyFile(self: *const Manager) void {
    if (!self.launch_allowed or nestedSession() or !envEquals("AQUEOUS_A11Y_PRODUCTION", "1")) return;
    const runtime_ptr = std.c.getenv("XDG_RUNTIME_DIR") orelse return;
    const runtime = std.mem.span(runtime_ptr);
    if (runtime.len == 0 or runtime[0] != '/') return;
    const path = std.fmt.allocPrint(util.gpa, "{s}/{s}/a11y-screen-reader-policy", .{ runtime, @import("../Instance.zig").name }) catch return;
    defer util.gpa.free(path);
    const parent = std.fs.path.dirname(path) orelse return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().createDirPathOpen(io, parent, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } }) catch |err| {
        log.debug("unable to create accessibility policy directory: {}", .{err});
        return;
    };
    dir.close(io);
    var atomic = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = .fromMode(0o600) }) catch |err| {
        log.debug("unable to write accessibility policy file: {}", .{err});
        return;
    };
    defer atomic.deinit(io);
    const content = switch (self.policy) {
        .auto => "auto\n",
        .enabled => "enabled\n",
        .disabled => "disabled\n",
    };
    atomic.file.writeStreamingAll(io, content) catch return;
    atomic.file.sync(io) catch return;
    atomic.replace(io) catch return;
}

pub fn deinit(self: *Manager) void {
    self.stop();
    self.removeOwnerWatch();
    self.owner_state = .unavailable;
    self.pointer.deinit();
    self.keyboard = .{};
}

fn envEquals(name: [*:0]const u8, expected: []const u8) bool {
    const value = std.c.getenv(name) orelse return false;
    return std.mem.eql(u8, std.mem.span(value), expected);
}

fn envNonEmpty(name: [*:0]const u8) ?[:0]const u8 {
    const value = std.c.getenv(name) orelse return null;
    const text = std.mem.span(value);
    if (text.len == 0) return null;
    return text;
}

fn envBoolean(name: [*:0]const u8) ?bool {
    const value = std.c.getenv(name) orelse return null;
    const text = std.mem.span(value);
    if (std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "yes")) return true;
    if (std.mem.eql(u8, text, "0") or std.ascii.eqlIgnoreCase(text, "false") or std.ascii.eqlIgnoreCase(text, "no")) return false;
    return null;
}

fn autoMonitoringEnabled(self: *const Manager) bool {
    _ = self;
    if (envEquals("AQUEOUS_SCREEN_READER", "disabled")) return false;
    if (envEquals("AQUEOUS_SCREEN_READER", "enabled")) return true;
    return envBoolean("AQUEOUS_A11Y_ENABLED") orelse false;
}

fn nestedSession() bool {
    return envEquals("AQUEOUS_NESTED", "1") or envEquals("AQUEOUS_TEST_SESSION", "1") or envEquals("AQUEOUS_TEST", "1");
}

pub fn start(self: *Manager) !void {
    if (self.started or !self.launch_allowed or !self.monitoring_enabled) return;
    const nested = nestedSession();
    const nested_opt_in = envEquals("AQUEOUS_A11Y_SESSION", "1");
    if (nested and !nested_opt_in) {
        log.warn("accessibility manager disabled in nested/test session", .{});
        return;
    }
    const explicit_address = envNonEmpty("AQUEOUS_A11Y_BUS_ADDRESS");
    if (nested and explicit_address == null) {
        log.warn("nested accessibility manager requires AQUEOUS_A11Y_BUS_ADDRESS", .{});
        return;
    }
    const session_address = envNonEmpty("DBUS_SESSION_BUS_ADDRESS");
    const selection = types.selectSessionBus(.{
        .nested = nested,
        .nested_opt_in = nested_opt_in,
        .production = envEquals("AQUEOUS_A11Y_PRODUCTION", "1"),
        .explicit_bus = explicit_address != null,
        .session_bus = session_address != null,
    });
    const address: ?[:0]const u8 = switch (selection) {
        .explicit => explicit_address,
        .session => session_address,
        .none => null,
    };
    if (address == null) {
        log.warn("accessibility manager requires an explicit private bus or AQUEOUS_A11Y_PRODUCTION=1 with DBUS_SESSION_BUS_ADDRESS", .{});
        return;
    }
    const atspi_address = envNonEmpty("AT_SPI_BUS_ADDRESS");
    const callbacks = DbusTransport.Callbacks{
        .user = self,
        .method = methodCallback,
        .pointer = pointerCallback,
        .sender_gone = senderGoneCallback,
        .bus_lost = busLostCallback,
        .manager_changed = managerChangedCallback,
        .pointer_failed = pointerFailedCallback,
        .events_changed = eventsChangedCallback,
    };
    self.last_dropped_signals = 0;
    self.transport = try DbusTransport.create(address, &callbacks);
    errdefer {
        self.pointer.setTransport(null);
        self.transport.deinit();
    }
    self.pointer.setTransport(&self.transport);
    try self.transport.start();
    self.pointer.resolver.start(address, atspi_address);
    self.started = true;
    self.bus_available = true;
    self.addSources() catch |err| {
        self.stop();
        return err;
    };
    self.last_name_owned = false;
    server.shell_manager.dirty();
    log.info("accessibility manager starting bus_address={s} nested={}", .{ address.?, nested });
}

fn addSources(self: *Manager) !void {
    const loop = server.wl_server.getEventLoop();
    const fd = self.transport.fd();
    if (fd < 0) return error.TransportUnavailable;
    const events = self.transport.events();
    self.fd_source = try loop.addFd(*Manager, fd, .{ .readable = true, .writable = events.writable }, fdReady, self);
    errdefer {
        self.fd_source.?.remove();
        self.fd_source = null;
    }
    self.timer_source = try loop.addTimer(*Manager, timerReady, self);
    self.resolver_timer_source = try loop.addTimer(*Manager, resolverTimerReady, self);

    self.syncTimer();
    self.syncResolverSources();
}

fn removeManagerSources(self: *Manager) void {
    if (self.fd_source) |source| source.remove();
    if (self.timer_source) |source| source.remove();
    self.fd_source = null;
    self.timer_source = null;
}

fn removeResolverSources(self: *Manager) void {
    if (self.resolver_fd_source) |source| source.remove();
    if (self.resolver_timer_source) |source| source.remove();
    self.resolver_fd_source = null;
    self.resolver_timer_source = null;
    self.resolver_fd = -1;
}

fn removeSources(self: *Manager) void {
    self.removeManagerSources();
    self.removeResolverSources();
}

fn removeRecoveryTimer(self: *Manager) void {
    if (self.recovery_timer) |timer| timer.remove();
    self.recovery_timer = null;
    self.recovery_pending = false;
}

fn scheduleRecovery(self: *Manager) void {
    if (!self.launch_allowed or self.policy == .disabled) return;
    self.recovery_pending = true;
    if (self.recovery_timer == null) {
        self.recovery_timer = server.wl_server.getEventLoop().addTimer(*Manager, recoveryReady, self) catch |err| {
            self.recovery_pending = false;
            log.warn("unable to schedule accessibility manager recovery: {}", .{err});
            return;
        };
    }
    self.recovery_timer.?.timerUpdate(250) catch {};
}

fn recoveryReady(self: *Manager) c_int {
    self.recovery_pending = false;
    if (!self.launch_allowed or self.policy == .disabled) return 0;
    self.recover();
    return 0;
}

fn recover(self: *Manager) void {
    // This runs from a timer, never from inside an sd-bus callback. Drop the
    // old connection before requesting the well-known name again.
    self.removeSources();
    self.started = false;
    self.bus_available = false;
    self.clearClients();
    self.pointer.cancelAll();
    self.pointer.setTransport(null);
    self.pointer.resolver.stop();
    self.transport.deinit();
    self.last_name_owned = false;
    self.last_dropped_signals = 0;
    self.start() catch |err| {
        log.warn("unable to restart accessibility manager: {}", .{err});
        self.scheduleRecovery();
    };
}

fn updateTimer(timer: *wl.EventSource, timeout: ?c_int) void {
    const delay = timeout orelse {
        // A zero Wayland timer delay disarms the source.
        timer.timerUpdate(0) catch {};
        return;
    };
    // sd-bus uses zero for an already-expired timeout; arm Wayland for the
    // next event-loop pass instead of accidentally disarming it.
    timer.timerUpdate(if (delay == 0) 1 else delay) catch {};
}

fn syncTimer(self: *Manager) void {
    const timer = self.timer_source orelse return;
    updateTimer(timer, self.transport.timeoutMs());
}

fn syncResolverSources(self: *Manager) void {
    const resolver = &self.pointer.resolver;
    const loop = server.wl_server.getEventLoop();
    const fd = resolver.fd();
    if (self.resolver_fd_source) |source| {
        if (fd < 0 or self.resolver_fd != fd) {
            source.remove();
            self.resolver_fd_source = null;
        }
    }
    if (fd >= 0 and self.resolver_fd_source == null) {
        const events = resolver.events();
        self.resolver_fd_source = loop.addFd(*Manager, fd, .{ .readable = true, .writable = events.writable }, resolverFdReady, self) catch |err| blk: {
            log.warn("unable to watch AT-SPI bus fd: {}", .{err});
            self.resolver_fd = -1;
            break :blk null;
        };
        if (self.resolver_fd_source != null) self.resolver_fd = fd;
    } else if (fd < 0) {
        self.resolver_fd = -1;
    }
    if (self.resolver_fd_source) |source| {
        const events = resolver.events();
        source.fdUpdate(.{ .readable = true, .writable = events.writable }) catch {};
    }
    if (self.resolver_timer_source) |timer| {
        const timeout: ?c_int = if (resolver.pending()) @as(?c_int, 1) else resolver.timeoutMs();
        updateTimer(timer, timeout);
    }
}

fn resolverProcess(self: *Manager) void {
    self.pointer.resolver.process();
    self.syncResolverSources();
}

fn resolverFdReady(_: c_int, _: wl.EventMask, self: *Manager) c_int {
    self.resolverProcess();
    return 0;
}

fn resolverTimerReady(self: *Manager) c_int {
    self.resolverProcess();
    return 0;
}

fn fdReady(_: c_int, mask: wl.EventMask, self: *Manager) c_int {
    if (mask.hangup or mask.@"error") {
        self.handleBusLost();
        self.removeManagerSources();
        self.resolverProcess();
        return 0;
    }
    self.service();
    return 0;
}

fn timerReady(self: *Manager) c_int {
    self.service();
    return 0;
}

fn syncManagerFdEvents(self: *Manager) void {
    const source = self.fd_source orelse return;
    const events = self.transport.events();
    source.fdUpdate(.{ .readable = true, .writable = events.writable }) catch {};
}

fn service(self: *Manager) void {
    if (!self.started) return;
    var manager_ready = true;
    self.transport.process() catch {
        self.handleBusLost();
        self.removeManagerSources();
        manager_ready = false;
    };
    if (manager_ready and self.bus_available) {
        self.syncManagerFdEvents();
        self.syncTimer();
        const name_owned = self.transport.nameOwned();
        if (name_owned != self.last_name_owned) {
            self.last_name_owned = name_owned;
            if (name_owned) log.info("accessibility manager acquired org.freedesktop.a11y.Manager", .{}) else log.warn("accessibility manager lost the session D-Bus name", .{});
            server.shell_manager.dirty();
        }
        const dropped = self.transport.droppedSignals();
        if (dropped != self.last_dropped_signals) {
            const delta = if (dropped >= self.last_dropped_signals) dropped - self.last_dropped_signals else dropped;
            log.warn("accessibility signal queue backpressure dropped={d}", .{delta});
            self.last_dropped_signals = dropped;
        }
    } else if (!self.bus_available) {
        self.removeManagerSources();
    }
    self.resolverProcess();
}

pub fn stop(self: *Manager) void {
    if (self.started or self.bus_available) log.debug("stopping accessibility manager", .{});
    self.removeRecoveryTimer();
    self.removeSources();
    self.started = false;
    self.bus_available = false;
    self.clearClients();
    self.pointer.cancelAll();
    self.pointer.setTransport(null);
    self.pointer.resolver.stop();
    self.transport.deinit();
    self.last_name_owned = false;
    self.last_dropped_signals = 0;
    server.shell_manager.dirty();
}

fn clearClients(self: *Manager) void {
    for (&self.senders) |*slot| {
        if (slot.*) |sender| {
            _ = self.keyboard.removeClient(sender.id);
            util.gpa.free(sender.name);
            slot.* = null;
        }
    }
}

fn handleBusLost(self: *Manager) void {
    if (!self.bus_available) return;
    self.bus_available = false;
    self.clearClients();
    self.pointer.cancelAll();
    self.last_name_owned = false;
    server.shell_manager.dirty();
    log.warn("accessibility bus/name lost; watches and grabs cleared", .{});
    self.scheduleRecovery();
}

fn managerChangedCallback(user: ?*anyopaque, owned: bool) callconv(.c) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    if (owned) return;
    self.handleBusLost();
}

fn pointerFailedCallback(user: ?*anyopaque, sender: [*:0]const u8) callconv(.c) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    const name = std.mem.span(sender);
    log.debug("pointer query reply failed for sender={s}", .{name});
    self.pointer.remove(name);
    server.shell_manager.dirty();
}

fn eventsChangedCallback(user: ?*anyopaque) callconv(.c) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    self.syncManagerFdEvents();
}

fn busLostCallback(user: ?*anyopaque) callconv(.c) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    self.handleBusLost();
}

fn senderGoneCallback(user: ?*anyopaque, sender: [*:0]const u8) callconv(.c) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    self.removeSender(std.mem.span(sender));
}

fn removeSender(self: *Manager, name: []const u8) void {
    for (&self.senders) |*slot| {
        if (slot.*) |sender| {
            if (std.mem.eql(u8, sender.name, name)) {
                _ = self.keyboard.removeClient(sender.id);
                self.pointer.remove(sender.name);
                log.debug("accessibility client disconnected pid={d}", .{sender.pid});
                util.gpa.free(sender.name);
                slot.* = null;
                server.shell_manager.dirty();
                return;
            }
        }
    }
    self.pointer.remove(name);
    server.shell_manager.dirty();
}

fn findSender(self: *Manager, id: KeyboardMonitor.ClientId) ?*Sender {
    if (id.slot >= max_senders) return null;
    if (self.senders[id.slot]) |*sender| {
        if (sender.id.slot == id.slot and sender.id.generation == id.generation) return sender;
    }
    return null;
}

fn executableForPid(pid: i32, buffer: []u8) ?[]const u8 {
    if (pid <= 0 or buffer.len == 0) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const length = linux.readlink(path, buffer.ptr, buffer.len);
    if (linux.errno(length) != .SUCCESS or length == 0 or length >= buffer.len) return null;
    return buffer[0..@intCast(length)];
}

fn authorize(self: *Manager, method: *const DbusTransport.Method, keyboard: bool) DbusTransport.Result {
    if (!self.started or !self.bus_available or !self.transport.nameOwned()) return DbusTransport.unavailable;
    if (method.uid != linux.getuid()) return DbusTransport.access_denied;
    if (keyboard and !self.monitoring_enabled) return DbusTransport.access_denied;
    if (keyboard) {
        if (self.expected_session) |expected| {
            const actual = method.session orelse return DbusTransport.access_denied;
            if (!std.mem.eql(u8, std.mem.span(actual), expected)) return DbusTransport.access_denied;
        }
    }
    var executable_buffer: [512]u8 = undefined;
    const executable = executableForPid(method.pid, &executable_buffer) orelse "unknown";
    log.debug("accessibility client pid={d} uid={d} session={s} exe={s} keyboard={}", .{
        method.pid,
        method.uid,
        if (method.session) |value| std.mem.span(value) else "unknown",
        executable,
        keyboard,
    });
    return DbusTransport.ok;
}

fn ensureSender(self: *Manager, method: *const DbusTransport.Method) !KeyboardMonitor.ClientId {
    const name = std.mem.span(method.sender orelse return error.InvalidSender);
    for (&self.senders) |*slot| {
        if (slot.*) |sender| if (std.mem.eql(u8, sender.name, name)) return sender.id;
    }
    const id = try self.keyboard.registerClient();
    errdefer _ = self.keyboard.removeClient(id);
    const owned_name = try util.gpa.dupeSentinel(u8, name, 0);
    errdefer util.gpa.free(owned_name);
    const slot = for (&self.senders) |*candidate| {
        if (candidate.* == null) break candidate;
    } else return error.ClientLimit;
    slot.* = .{
        .id = id,
        .name = owned_name,
        .uid = method.uid,
        .pid = method.pid,
    };
    log.debug("accessibility client connected pid={d} sender={s}", .{ method.pid, name });
    return id;
}

fn methodCallback(user: ?*anyopaque, method: *const DbusTransport.Method) callconv(.c) DbusTransport.Result {
    const self: *Manager = @ptrCast(@alignCast(user orelse return DbusTransport.failed));
    return self.handleMethod(method);
}

fn handleMethod(self: *Manager, method: *const DbusTransport.Method) DbusTransport.Result {
    const interface = std.mem.span(method.interface_name orelse return DbusTransport.failed);
    const member = std.mem.span(method.member orelse return DbusTransport.failed);
    const is_pointer = std.mem.eql(u8, interface, "org.freedesktop.a11y.PointerLocator");
    if (!is_pointer and !std.mem.eql(u8, interface, "org.freedesktop.a11y.KeyboardMonitor")) return DbusTransport.failed;
    const allowed = self.authorize(method, !is_pointer);
    if (allowed != DbusTransport.ok) return allowed;
    if (is_pointer) return if (std.mem.eql(u8, member, "QueryPointer")) DbusTransport.ok else DbusTransport.failed;

    if (!std.mem.eql(u8, member, "GrabKeyboard") and
        !std.mem.eql(u8, member, "UngrabKeyboard") and
        !std.mem.eql(u8, member, "WatchKeyboard") and
        !std.mem.eql(u8, member, "UnwatchKeyboard") and
        !std.mem.eql(u8, member, "SetKeyGrabs")) return DbusTransport.failed;
    const id = self.ensureSender(method) catch |err| return switch (err) {
        error.ClientLimit, error.ClientIdExhausted => DbusTransport.limit,
        else => DbusTransport.failed,
    };
    log.debug("accessibility keyboard method={s} sender={s} pid={d}", .{ member, std.mem.span(method.sender orelse ""), method.pid });
    if (std.mem.eql(u8, member, "GrabKeyboard")) {
        self.keyboard.grabKeyboard(id) catch return DbusTransport.failed;
    } else if (std.mem.eql(u8, member, "UngrabKeyboard")) {
        self.keyboard.ungrabKeyboard(id) catch return DbusTransport.failed;
    } else if (std.mem.eql(u8, member, "WatchKeyboard")) {
        self.keyboard.watchKeyboard(id) catch return DbusTransport.failed;
    } else if (std.mem.eql(u8, member, "UnwatchKeyboard")) {
        self.keyboard.unwatchKeyboard(id) catch return DbusTransport.failed;
    } else if (std.mem.eql(u8, member, "SetKeyGrabs")) {
        const modifier_count = method.modifier_count;
        const stroke_count = method.keystroke_count;
        if (modifier_count > KeyboardMonitor.max_modifier_grabs or stroke_count > KeyboardMonitor.max_keystroke_grabs) return DbusTransport.limit;
        var strokes: [KeyboardMonitor.max_keystroke_grabs]KeyboardMonitor.Keystroke = undefined;
        const raw_strokes = method.keystrokes orelse return DbusTransport.failed;
        for (raw_strokes[0..stroke_count], 0..) |raw, index| {
            strokes[index] = .{ .keysym = raw.keysym, .modifier_mask = raw.modifier_mask };
        }
        const modifiers = method.modifiers orelse return DbusTransport.failed;
        self.keyboard.setKeyGrabs(id, modifiers[0..modifier_count], strokes[0..stroke_count]) catch |err| return switch (err) {
            error.TooManyModifierGrabs, error.TooManyKeystrokeGrabs => DbusTransport.limit,
            else => DbusTransport.failed,
        };
    } else return DbusTransport.failed;
    server.shell_manager.dirty();
    return DbusTransport.ok;
}

fn pointerCallback(user: ?*anyopaque, sender: [*:0]const u8, result: *DbusTransport.PointerResult) callconv(.c) DbusTransport.Result {
    const self: *Manager = @ptrCast(@alignCast(user orelse return DbusTransport.failed));
    const query = self.pointer.queryAndArm(std.mem.span(sender)) catch |err| {
        log.debug("pointer query failed sender={s}: {}", .{ std.mem.span(sender), err });
        return switch (err) {
            error.UnknownToplevel => DbusTransport.unknown_toplevel,
            error.TooManyPointerRequesters => DbusTransport.limit,
            else => DbusTransport.failed,
        };
    };
    result.* = .{
        .app_dbus_name = if (query.app_dbus_name) |value| value.ptr else null,
        .toplevel_object_path = if (query.toplevel_object_path) |value| value.ptr else null,
        .pid = query.pid orelse 0,
        .has_pid = query.pid != null,
        .rel_x = query.rel_x,
        .rel_y = query.rel_y,
    };
    server.shell_manager.dirty();
    return DbusTransport.ok;
}

fn emitKeyCallback(user: ?*anyopaque, id: KeyboardMonitor.ClientId, event: KeyboardMonitor.KeyEvent) void {
    const self: *Manager = @ptrCast(@alignCast(user orelse return));
    if (!self.started or !self.bus_available or !self.transport.nameOwned()) return;
    const sender = self.findSender(id) orelse return;
    self.transport.emitKey(sender.name, .{
        .released = event.released,
        .state = event.state,
        .keysym = event.keysym,
        .unichar = event.unichar,
        .keycode = event.keycode,
    }) catch {};
}

/// Called synchronously from KeyboardGroup's wlroots key listener, before
/// wlroots updates XKB state. The returned decision is also stored by the
/// group's normal press bookkeeping for the matching release.
pub fn processKey(self: *Manager, group: anytype, event: *const wlr.Keyboard.event.Key) types.Decision {
    // Accessibility monitoring/grabs cover the single default seat only. Other
    // protocol-created seats are outside the accessibility contract.
    if (group.seat != server.input_manager.defaultSeat()) return .pass;
    if (!self.keyboard.needsProcessing()) return .pass;
    if (!self.launch_allowed and self.keyboard.pressed_count == 0) return .pass;
    if (self.policy == .disabled and self.keyboard.pressed_count == 0) return .pass;
    const state = group.state.xkb_state orelse return .pass;
    const xkb_keycode = event.keycode + 8;
    const snapshot = types.KeySnapshot{
        .keycode = event.keycode,
        .keysym = @backingInt(state.keyGetOneSym(xkb_keycode)),
        .timestamp_ms = event.time_msec,
        .repeat_delay_ms = group.config.repeat_delay,
        .unichar = state.keyGetUtf32(xkb_keycode),
        .modifier_mask = @bitCast(group.state.getModifiers()),
        .released = event.state == .released,
    };
    return self.keyboard.processKey(snapshot, self, emitKeyCallback);
}

pub fn pointerMoved(self: *Manager) void {
    if (!self.started or !self.bus_available or self.pointer.requesterCount() == 0) return;
    self.pointer.notifyMotion();
    server.shell_manager.dirty();
}

pub fn setPolicy(self: *Manager, policy: Policy) void {
    self.policy = policy;
    self.writePolicyFile();
    self.monitoring_enabled = policy == .enabled or (policy == .auto and self.autoMonitoringEnabled());
    log.info("accessibility policy={s} monitoring_enabled={}", .{ @tagName(policy), self.monitoring_enabled });
    self.syncOwnerWatch();
    if (!self.monitoring_enabled) {
        self.stop();
        return;
    }
    server.shell_manager.dirty();
    if (self.launch_allowed and !self.started) {
        if (self.recovery_pending) {
            self.scheduleRecovery();
        } else self.start() catch |err| log.warn("unable to restart accessibility manager: {}", .{err});
    }
}

fn ownerWatchEnabled(self: *const Manager) bool {
    return self.launch_allowed and self.monitoring_enabled;
}

fn syncOwnerWatch(self: *Manager) void {
    if (!self.ownerWatchEnabled()) {
        self.removeOwnerWatch();
        if (self.owner_state != .unavailable) {
            self.owner_state = .unavailable;
            server.shell_manager.dirty();
        }
        return;
    }
    if (!self.ensureOwnerWatch()) {
        if (self.owner_state != .unavailable) {
            self.owner_state = .unavailable;
            server.shell_manager.dirty();
        }
        return;
    }
    if (self.refreshOwnerState()) server.shell_manager.dirty();
}

fn ensureOwnerWatch(self: *Manager) bool {
    if (self.owner_watch_source == null) {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) {
            log.debug("unable to initialize accessibility owner inotify watch", .{});
            return false;
        }
        const fd: c_int = @intCast(rc);
        const source = server.wl_server.getEventLoop().addFd(*Manager, fd, .{ .readable = true }, ownerFdReady, self) catch |err| {
            log.debug("unable to register accessibility owner inotify watch: {}", .{err});
            _ = linux.close(fd);
            return false;
        };
        self.owner_watch_fd = fd;
        self.owner_watch_source = source;
    }
    self.syncOwnerWatchTargets();
    return true;
}

fn removeOwnerWatch(self: *Manager) void {
    if (self.owner_watch_source) |source| source.remove();
    self.owner_watch_source = null;
    if (self.owner_watch_fd >= 0) _ = linux.close(self.owner_watch_fd);
    self.owner_watch_fd = -1;
    self.owner_runtime_wd = -1;
    self.owner_instance_wd = -1;
}

fn addOwnerWatch(fd: c_int, path: [*:0]const u8, mask: u32) i32 {
    const rc = linux.inotify_add_watch(fd, path, mask);
    if (linux.errno(rc) != .SUCCESS) return -1;
    return @intCast(rc);
}

fn syncOwnerWatchTargets(self: *Manager) void {
    if (self.owner_watch_fd < 0) return;
    if (self.owner_instance_wd < 0) {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (ownerDirectoryPath(&path_buffer)) |path| {
            self.owner_instance_wd = addOwnerWatch(self.owner_watch_fd, path, owner_instance_mask);
        }
    }
    if (self.owner_instance_wd >= 0) {
        self.dropOwnerRuntimeWatch();
        return;
    }
    if (self.owner_runtime_wd < 0) {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (runtimeDirectoryPath(&path_buffer)) |path| {
            self.owner_runtime_wd = addOwnerWatch(self.owner_watch_fd, path, owner_runtime_mask);
        }
    }
}

fn dropOwnerRuntimeWatch(self: *Manager) void {
    if (self.owner_runtime_wd < 0) return;
    if (self.owner_watch_fd >= 0) _ = linux.inotify_rm_watch(self.owner_watch_fd, self.owner_runtime_wd);
    self.owner_runtime_wd = -1;
}

fn dropOwnerInstanceWatch(self: *Manager) void {
    if (self.owner_instance_wd < 0) return;
    if (self.owner_watch_fd >= 0) _ = linux.inotify_rm_watch(self.owner_watch_fd, self.owner_instance_wd);
    self.owner_instance_wd = -1;
}

fn ownerFdReady(_: c_int, _: wl.EventMask, self: *Manager) c_int {
    self.processOwnerEvents();
    return 0;
}

fn processOwnerEvents(self: *Manager) void {
    if (self.owner_watch_fd < 0) return;
    var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    var refresh = false;
    var resync = false;
    while (true) {
        const rc = linux.read(self.owner_watch_fd, buffer[0..].ptr, buffer.len);
        const err = linux.errno(rc);
        if (err == .AGAIN) break;
        if (err == .INTR) continue;
        if (err != .SUCCESS) {
            log.debug("accessibility owner inotify read failed", .{});
            break;
        }
        const length: usize = @intCast(rc);
        if (length == 0) break;
        var offset: usize = 0;
        while (offset + @sizeOf(linux.inotify_event) <= length) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(buffer[offset..].ptr));
            const event_size: usize = @sizeOf(linux.inotify_event) + @as(usize, event.len);
            if (offset + event_size > length) break;
            const name = event.getName();
            if (event.mask & linux.IN.Q_OVERFLOW != 0) {
                refresh = true;
                resync = true;
            } else if (event.wd == self.owner_instance_wd) {
                if (event.mask & linux.IN.IGNORED != 0) {
                    self.owner_instance_wd = -1;
                    refresh = true;
                    resync = true;
                } else if (event.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.UNMOUNT) != 0) {
                    self.dropOwnerInstanceWatch();
                    refresh = true;
                    resync = true;
                } else if (name) |event_name| {
                    if (std.mem.eql(u8, event_name, owner_status_filename)) refresh = true;
                }
            } else if (event.wd == self.owner_runtime_wd) {
                if (event.mask & linux.IN.IGNORED != 0) {
                    self.owner_runtime_wd = -1;
                    refresh = true;
                    resync = true;
                } else if (event.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.UNMOUNT) != 0) {
                    self.dropOwnerRuntimeWatch();
                    refresh = true;
                    resync = true;
                } else if (name) |event_name| {
                    if (std.mem.eql(u8, event_name, @import("../Instance.zig").name)) {
                        if (event.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) {
                            refresh = true;
                            resync = true;
                        } else if (event.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0) {
                            self.dropOwnerInstanceWatch();
                            refresh = true;
                            resync = true;
                        }
                    }
                }
            }
            offset += event_size;
        }
    }
    if (resync) self.syncOwnerWatchTargets();
    if (refresh and self.refreshOwnerState()) server.shell_manager.dirty();
}

fn refreshOwnerState(self: *Manager) bool {
    const next = readOwnerState();
    if (next == self.owner_state) return false;
    self.owner_state = next;
    return true;
}

fn runtimeDirectory() ?[]const u8 {
    const runtime_ptr = std.c.getenv("XDG_RUNTIME_DIR") orelse return null;
    const runtime = std.mem.span(runtime_ptr);
    if (runtime.len == 0 or runtime[0] != '/') return null;
    return runtime;
}

fn runtimeDirectoryPath(buffer: []u8) ?[:0]const u8 {
    const runtime = runtimeDirectory() orelse return null;
    return std.mem.printSentinel(buffer, "{s}", .{runtime}, 0) catch null;
}

fn ownerDirectoryPath(buffer: []u8) ?[:0]const u8 {
    const runtime = runtimeDirectory() orelse return null;
    return std.mem.printSentinel(buffer, "{s}/{s}", .{ runtime, @import("../Instance.zig").name }, 0) catch null;
}

fn ownerStatusPath(buffer: []u8) ?[:0]const u8 {
    const runtime = runtimeDirectory() orelse return null;
    return std.mem.printSentinel(buffer, "{s}/{s}/{s}", .{ runtime, @import("../Instance.zig").name, owner_status_filename }, 0) catch null;
}

fn readOwnerState() types.ScreenReaderOwnerState {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = ownerStatusPath(&path_buffer) orelse return .unavailable;
    var data_buffer: [32]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    const data = std.Io.Dir.cwd().readFile(io, path, &data_buffer) catch return .unavailable;
    if (data.len == data_buffer.len) return .unavailable;
    return types.ScreenReaderOwnerState.parse(data);
}

pub fn status(self: *const Manager) StatusSnapshot {
    const disabled = !self.launch_allowed or self.policy == .disabled or
        (self.policy == .auto and !self.monitoring_enabled);
    const state: []const u8 = if (disabled)
        "disabled"
    else if (self.started and self.bus_available and self.transport.nameOwned())
        "active"
    else
        "unavailable";
    return .{
        .state = state,
        .monitoring_enabled = self.monitoring_enabled,
        .grab_active = self.keyboard.grabActive(),
        .watcher_count = self.keyboard.watcherCount(),
        .pointer_requester_count = self.pointer.requesterCount(),
        .screen_reader = @tagName(self.policy),
        .owner_state = @tagName(self.owner_state),
    };
}
