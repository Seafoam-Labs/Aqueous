// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
const ShellManager = @This();
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const protocol = @import("wayland").server.aqueous.ShellManagerV1;
const aqueous = @import("wayland").server.aqueous;
const server = &@import("main.zig").server;
const util = @import("util.zig");
const Decoration = @import("Decoration.zig");
const Window = @import("Window.zig");
const Workspace = @import("Workspace.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Types = @import("ShellCommand.zig");
const Commands = @import("ShellCommands.zig");
const Map = std.StringHashMapUnmanaged([]const u8);
const limit = 4 * 1024 * 1024;

pub const Status = Types.Status;
global: *wl.Global = undefined,
initialized: bool = false,
idle: ?*wl.EventSource = null,
clients: wl.list.Head(Client, .link) = undefined,
client_count: usize = 0,
/// Wayland-bound clients at version >= 4 which may draw shell decorations.
decoration_clients: u32 = 0,
sequence: u64 = 0,
session: [32:0]u8 = undefined,
state: Map = .empty,
server_destroy: wl.Listener(*wl.Server) = .init(destroy),

pub const Client = struct {
    resource: ?*protocol = null,
    socket: ?*@import("IpcServer.zig").Client = null,
    snapshot: bool = false,
    link: wl.list.Link = undefined,
    subscribed: bool = false,
    include_unmanaged: bool = false,
    initial: bool = true,
    inflight: bool = false,
    serial: u32 = 0,
    sequence: u64 = 0,
    previous: Map = .empty,
    pending: ?u32 = null,
    queued: ?Types.Command = null,
    queued_id: u32 = 0,
};

pub fn init(manager: *ShellManager) !void {
    manager.* = .{};
    manager.clients.init();
    var random: [16]u8 = undefined;
    std.Io.random(std.Io.Threaded.global_single_threaded.io(), &random);
    const hex = std.fmt.bytesToHex(random, .lower);
    @memcpy(manager.session[0..32], &hex);
    manager.session[32] = 0;
    manager.global = try wl.Global.create(server.wl_server, protocol, 5, *ShellManager, manager, bind);
    manager.initialized = true;
    server.wl_server.addDestroyListener(&manager.server_destroy);
}

fn clear(map: *Map) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        util.gpa.free(entry.key_ptr.*);
        util.gpa.free(entry.value_ptr.*);
    }
    map.deinit(util.gpa);
    map.* = .empty;
}

fn destroy(listener: *wl.Listener(*wl.Server), _: *wl.Server) void {
    const manager: *ShellManager = @fieldParentPtr("server_destroy", listener);
    manager.initialized = false;
    if (manager.idle) |idle| idle.remove();
    manager.global.destroy();
    clear(&manager.state);
}

fn bind(client: *wl.Client, manager: *ShellManager, version: u32, id: u32) void {
    if (manager.client_count >= 16) {
        client.postImplementationError("Aqueous shell client limit exceeded");
        return;
    }
    const resource = protocol.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    const state = util.gpa.create(Client) catch {
        resource.destroy();
        client.postNoMemory();
        return;
    };
    state.* = .{ .resource = resource };
    manager.clients.append(state);
    manager.client_count += 1;
    if (version >= 4) manager.decoration_clients += 1;
    resource.setHandler(*Client, request, clientDestroy, state);
    var arena = std.heap.ArenaAllocator.init(util.gpa);
    defer arena.deinit();
    const json = std.json.Stringify.valueAlloc(arena.allocator(), .{
        .schema = 1,
        .session = manager.session[0..32],
        .max_batch_bytes = limit,
        .state = true,
        .commands = server.aqueous.mode == .internal,
        .keyboard = server.aqueous.mode == .internal,
        .overview = server.aqueous.mode == .internal,
        .semantic_state_v1 = true,
        .accessibility = true,
        .config_reload = server.aqueous.mode == .internal and version >= 2,
        .shortcut_inhibition = true,
        .icon_metadata = true,
        .window_order = true,
        .unmanaged_windows = version >= 3,
        .window_decorations = server.aqueous.mode == .internal and version >= 4,
        .pinboard = server.aqueous.mode == .internal and version >= 5,
        .geometry = "committed-content-global-logical",
    }, .{}) catch {
        client.postNoMemory();
        return;
    };
    const z = arena.allocator().dupeSentinel(u8, json, 0) catch {
        client.postNoMemory();
        return;
    };
    resource.sendCapabilities(z);
}

fn clientDestroy(_: *protocol, client: *Client) void {
    detach(client);
}

pub fn detach(client: *Client) void {
    const switcher = &server.window_switcher;
    if (switcher.owner == @as(*anyopaque, @ptrCast(client)) or
        (switcher.handoff != null and switcher.handoff.?.owner == @as(*anyopaque, @ptrCast(client)))) switcher.dismiss();
    if (client.resource) |resource| {
        if (resource.getVersion() >= 4) server.shell_manager.decoration_clients -= 1;
        // The shell renderer is gone: drop its decorations so the compositor
        // border fallback returns in the next transaction.
        destroyOwnedDecorations(resource.getClient());
    }
    client.link.remove();
    server.shell_manager.client_count -= 1;
    clear(&client.previous);
    if (client.queued) |cmd| cmd.deinit(util.gpa);
    util.gpa.destroy(client);
    server.shell_manager.dirty();
}

fn destroyOwnedDecorations(owner: *wl.Client) void {
    var destroyed = false;
    var windows = server.wm.windows.iterator();
    while (windows.next()) |window| {
        inline for (.{ &window.decorations_above, &window.decorations_below }) |decorations| {
            var it = decorations.safeIterator(.forward);
            while (it.next()) |decoration| {
                if (!decoration.shell or decoration.owner != owner) continue;
                if (decoration.shell_object) |object| {
                    // Resource destroy runs Decoration.handleShellDestroy,
                    // which clears the object and frees the decoration.
                    object.destroy();
                } else if (decoration.object) |object| {
                    object.destroy();
                } else {
                    decoration.destroy();
                }
                destroyed = true;
            }
        }
    }
    if (destroyed) server.wm.dirtyWindowing();
}

/// True when a v4 shell client is connected and configuration selects the
/// shell as the SSD renderer. Integrated policy then configures SSD for
/// eligible windows and Pearl draws the decorations.
pub fn shellSsdActive(manager: *const ShellManager) bool {
    return manager.decoration_clients > 0 and
        server.aqueous.mode == .internal and
        server.aqueous.config.wm.decoration_renderer == .shell;
}

pub fn dirty(manager: *ShellManager) void {
    if (!manager.initialized or manager.client_count == 0 or manager.idle != null) return;
    manager.idle = server.wl_server.getEventLoop().addIdle(*ShellManager, publish, manager) catch return;
}

fn settled() bool {
    return server.wm.state == .idle and !server.wm.scheduled.dirty and
        !server.wm.scheduled.dirty_lazy and !server.wm.rendering_scheduled.dirty and
        server.workspace_manager.publish_idle == null;
}

fn publish(manager: *ShellManager) void {
    manager.idle = null;
    // Transaction completion and workspace publication schedule us again.
    if (!settled()) return;
    var queued = manager.clients.iterator(.forward);
    while (queued.next()) |client| {
        if (client.socket) |socket| if (socket.failed) continue;
        const cmd = client.queued orelse continue;
        client.queued = null;
        defer cmd.deinit(util.gpa);
        if (client.socket) |socket| if (!socket.validateSession()) continue;
        const status = Commands.execute(cmd);
        if (status == .applied and (cmd.action == .switcher_next or cmd.action == .switcher_previous or cmd.action == .switcher_select) and server.window_switcher.output != null) server.window_switcher.owner = client;
        if (status != .applied) {
            result(client, client.queued_id, status);
        } else if (cmd.action == .session_exit) {
            result(client, client.queued_id, .accepted);
            if (client.socket) |socket| {
                socket.exitAfterFlush();
            } else {
                server.wl_server.flushClients();
                server.wl_server.terminate();
            }
            return;
        } else client.pending = client.queued_id;
        if (!settled()) return;
    }
    manager.refresh() catch {
        var clients = manager.clients.iterator(.forward);
        while (clients.next()) |client| fail(client, "Aqueous shell state exceeds limits or allocation failed");
        return;
    };
    var clients = manager.clients.iterator(.forward);
    while (clients.next()) |client| {
        if (client.socket) |socket| if (socket.failed) continue;
        if (client.snapshot) {
            client.snapshot = false;
            manager.sendSnapshot(client) catch fail(client, "Unable to construct snapshot");
        }
        if (client.subscribed and !client.inflight and (client.initial or client.sequence != manager.sequence)) {
            manager.sendBatch(client) catch {
                fail(client, "Aqueous shell batch exceeds limits or allocation failed");
                continue;
            };
        }
        if (client.pending) |id| {
            result(client, id, .applied);
            client.pending = null;
        }
    }
}

fn idString(a: std.mem.Allocator, id: u64) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{id});
}
fn optionalId(a: std.mem.Allocator, id: ?u64) !?[]const u8 {
    return if (id) |value| try idString(a, value) else null;
}
fn span(value: ?[*:0]const u8) ?[]const u8 {
    return if (value) |v| std.mem.span(v) else null;
}
fn windowId(window: *Window) ?[]const u8 {
    return if (window.foreign_toplevel_handle) |h| std.mem.span(h.identifier) else null;
}
fn add(map: *Map, total: *usize, kind: []const u8, id: []const u8, value: anytype) !void {
    const key = try std.fmt.allocPrint(util.gpa, "{s}:{s}", .{ kind, id });
    errdefer util.gpa.free(key);
    const json = try std.json.Stringify.valueAlloc(util.gpa, value, .{});
    errdefer util.gpa.free(json);
    const size = key.len + json.len + 64;
    if (size > limit / 2 - total.*) return error.StateTooLarge;
    try map.put(util.gpa, key, json);
    total.* += size;
}

fn refresh(manager: *ShellManager) !void {
    var next: Map = .empty;
    var total: usize = 0;
    errdefer clear(&next);
    var arena = std.heap.ArenaAllocator.init(util.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const id = try idString(a, output.shell_id);
        try add(&next, &total, "output", id, .{ .kind = "output", .id = id, .name = output.policyName(), .enabled = output.current.state == .enabled or output.current.state == .disabled_soft, .powered = output.current.state == .enabled, .bounds = output.current.box(), .usable_bounds = output.policyUsableBox(), .scale = output.current.scale, .transform = @tagName(output.current.transform), .active_workspace = try optionalId(a, if (output.active_workspace) |ws| ws.id else null) });
        var workspaces = output.workspaces.iterator(.forward);
        while (workspaces.next()) |ws| {
            const ws_id = try idString(a, ws.id);
            const number = ws.policyNumber();
            try add(&next, &total, "workspace", ws_id, .{ .kind = "workspace", .id = ws_id, .output = id, .name = if (ws.name.len > 0) ws.name else try idString(a, number), .number = number, .active = ws.isActive(), .urgent = ws.urgent });
        }
    }
    var windows = server.wm.windows.iterator();
    while (windows.next()) |window| {
        if (window.state != .mapped) continue;
        const id = windowId(window) orelse continue;
        const info = window.infoSnapshot();
        const ws = window.workspace;
        const border = window.rendering_requested.border;
        const left: i32 = if (!info.fullscreen and border.edges.left) @intCast(border.width) else 0;
        const right: i32 = if (!info.fullscreen and border.edges.right) @intCast(border.width) else 0;
        const top: i32 = if (!info.fullscreen and border.edges.top) @intCast(border.width) else 0;
        const bottom: i32 = if (!info.fullscreen and border.edges.bottom) @intCast(border.width) else 0;
        const outer = .{ .x = @as(i64, info.geometry.x) - left, .y = @as(i64, info.geometry.y) - top, .width = @as(i64, info.geometry.width) + left + right, .height = @as(i64, info.geometry.height) + top + bottom };
        const freeform = window.policy_state.clientFreeform(server.aqueous.clientWindowUsesFloatingLayout(@bitCast(window.ref)));
        const layout_index = if (freeform or info.floating or info.minimized or info.maximized or info.fullscreen) null else server.aqueous.clientWindowLayoutIndex(@bitCast(window.ref));
        try add(&next, &total, "window", id, .{ .kind = "window", .id = id, .layout_index = layout_index, .backend = @tagName(info.backend), .app_id = span(info.app_id), .class = span(info.class), .title = span(info.title), .tag = span(info.tag), .description = span(info.description), .icon = if (window.impl == .toplevel) try window.impl.toplevel.icon.metadata(a) else null, .workspace = try optionalId(a, if (ws) |v| v.id else null), .output = try optionalId(a, if (ws) |v| v.output.shell_id else null), .geometry = info.geometry, .outer_geometry = outer, .focused = info.focused, .visible = info.visible, .floating = info.floating, .minimized = info.minimized, .maximized = info.maximized, .fullscreen = info.fullscreen, .skip_taskbar = info.skip_taskbar, .skip_switcher = info.skip_switcher, .always_above = info.always_above, .always_below = info.always_below, .snapped = info.snapped, .fixed_position = info.fixed_position, .layout = info.layout, .switcher_eligible = if (ws) |workspace| @import("WindowSwitcher.zig").eligible(window, workspace) else false, .decoration = window.decorationSnapshot(), .ssd_renderer = @as([]const u8, if (window.wm_requested.ssd and manager.shellSsdActive()) "shell" else "compositor"), .operation = @tagName(window.interactive), .can_minimize = freeform, .can_maximize = freeform, .can_activate = window.wm_scheduled.accepts_focus and window.policy_state.focus_allowed });
    }
    if (@import("build_options").xwayland) {
        var cursor = @import("XwaylandOverrideRedirect.zig").first;
        while (cursor) |popup| : (cursor = popup.next) {
            if (popup.surface_tree == null) continue;
            const record = try popup.snapshot(a);
            try add(&next, &total, "unmanaged_window", record.id, record);
        }
    }
    var devices = server.input_manager.devices.iterator(.forward);
    while (devices.next()) |device| {
        if (device.wlr_device.type != .keyboard) continue;
        const keyboard: *@import("Keyboard.zig") = @fieldParentPtr("device", device);
        const id = try idString(a, device.shell_id);
        try add(&next, &total, "keyboard_device", id, .{ .kind = "keyboard_device", .id = id, .name = span(device.wlr_device.name), .seat = std.mem.span(device.seat.wlr_seat.name), .group = try optionalId(a, if (keyboard.group) |g| g.shell_id else null), .virtual = device.virtual });
    }
    var seat_count: usize = 0;
    var default_seat: ?[]const u8 = null;
    var seats = server.input_manager.seats.iterator(.forward);
    while (seats.next()) |seat| {
        const name = std.mem.span(seat.wlr_seat.name);
        seat_count += 1;
        default_seat = name;
        var active_group: ?u64 = null;
        var groups = seat.keyboard_groups.iterator(.forward);
        while (groups.next()) |group| {
            if (seat.wlr_seat.getKeyboard() == &group.state) active_group = group.shell_id;
            const keymap = group.state.keymap orelse continue;
            const names = try a.alloc([]const u8, keymap.numLayouts());
            for (names, 0..) |*name_ptr, i| name_ptr.* = span(keymap.layoutGetName(@intCast(i))) orelse "";
            const id = try idString(a, group.shell_id);
            try add(&next, &total, "keyboard", id, .{ .kind = "keyboard", .id = id, .seat = name, .layouts = names, .index = if (group.state.xkb_state) |state| state.serializeLayout(@fromBackingInt(@intCast(1 << 7))) else 0 });
        }
        const kb_focus = seat.wlr_seat.keyboard_state.focused_surface;
        try add(&next, &total, "seat", name, .{ .kind = "seat", .id = name, .output = try optionalId(a, if (seat.selected_output) |o| o.shell_id else null), .window = if (seat.focused == .window) windowId(seat.focused.window) else null, .focus_kind = @tagName(seat.focused), .keyboard = try optionalId(a, active_group), .kb_focus_null = kb_focus == null, .kb_focus_match = kb_focus != null and kb_focus == seat.focused.surface(), .kb_grab = seat.wlr_seat.keyboard_state.grab != seat.wlr_seat.keyboard_state.default_grab });
    }
    const switcher = &server.window_switcher;
    const switcher_meta = try switcher.metadata(a);
    var overview_output: ?u64 = null;
    var overview_window: ?[]const u8 = null;
    var overview_kind: ?[]const u8 = null;
    var overview_cards: std.ArrayListUnmanaged([]const u8) = .empty;
    var overview_index: ?usize = null;
    var overview_serial = server.overview.selection_serial;
    if (server.aqueous.overview) |*overview_state| {
        overview_kind = "overview";
        var it = server.om.outputs.iterator(.forward);
        while (it.next()) |output| if (output.policyId() == overview_state.output_id) {
            overview_output = output.shell_id;
            break;
        };
        const ref: Window.Ref = @bitCast(overview_state.selected);
        if (ref.get()) |window| overview_window = windowId(window);
        for (overview_state.cards.items) |card| {
            const card_ref: Window.Ref = @bitCast(card.handle);
            const card_window = card_ref.get() orelse continue;
            const card_id = windowId(card_window) orelse continue;
            if (card.handle == overview_state.selected) overview_index = overview_cards.items.len;
            try overview_cards.append(a, card_id);
        }
    } else if (switcher.output) |output| {
        overview_kind = "switcher";
        overview_output = output.shell_id;
        overview_serial = switcher.serial;
        const selected = switcher.selected orelse 0;
        const selected_ref: Window.Ref = @bitCast(selected);
        if (selected_ref.get()) |window| overview_window = windowId(window);
        for (server.overview.entries.items) |entry| {
            const entry_ref: Window.Ref = @bitCast(entry.handle);
            const entry_window = entry_ref.get() orelse continue;
            const entry_id = windowId(entry_window) orelse continue;
            if (entry.handle == selected) overview_index = overview_cards.items.len;
            try overview_cards.append(a, entry_id);
        }
    }
    const switcher_window: ?[]const u8 = if (switcher.selected) |handle| blk: {
        const ref: Window.Ref = @bitCast(handle);
        break :blk if (ref.get()) |window| windowId(window) else null;
    } else null;
    const a11y_status = server.a11y.status();
    try add(&next, &total, "session", "session", .{
        .kind = "session",
        .id = "session",
        .locked = server.lock_manager.state != .unlocked,
        .default_seat = if (seat_count == 1) default_seat else null,
        .overview_output = try optionalId(a, overview_output),
        .overview_window = overview_window,
        .overview_cards = try overview_cards.toOwnedSlice(a),
        .overview_index = overview_index,
        .overview_kind = overview_kind,
        .overview_serial = overview_serial,
        .switcher_output = try optionalId(a, if (switcher.output) |output| output.shell_id else null),
        .switcher_window = switcher_window,
        .switcher_position = switcher.position,
        .switcher_total = switcher.total,
        .switcher_serial = switcher.serial,
        .switcher_scope = switcher_meta.scope,
        .switcher_seat = switcher_meta.seat,
        .switcher_workspace = switcher_meta.workspace,
        .switcher_destination_output = switcher_meta.output,
        .switcher_pending = switcher_meta.pending,
        .switcher_ring = switcher_meta.ring,
        .switcher_index = switcher_meta.index,
        .a11y_manager = a11y_status.state,
        .a11y_monitoring_enabled = a11y_status.monitoring_enabled,
        .a11y_grab_active = a11y_status.grab_active,
        .a11y_watcher_count = a11y_status.watcher_count,
        .a11y_pointer_requester_count = a11y_status.pointer_requester_count,
        .a11y_screen_reader = a11y_status.screen_reader,
        .a11y_screen_reader_owner = a11y_status.owner_state,
    });
    var changed = next.count() != manager.state.count();
    var it = next.iterator();
    while (it.next()) |entry| {
        const old = manager.state.get(entry.key_ptr.*);
        if (old == null or !std.mem.eql(u8, old.?, entry.value_ptr.*)) changed = true;
    }
    if (changed or manager.sequence == 0) {
        clear(&manager.state);
        manager.state = next;
        manager.sequence += 1;
    } else clear(&next);
}

fn writeBatch(manager: *ShellManager, client: *Client, buffer: *std.Io.Writer.Allocating) !void {
    const w = &buffer.writer;
    try w.print("{{\"schema\":1,\"session\":\"{s}\",\"sequence\":\"{d}\",\"base_sequence\":", .{ manager.session, manager.sequence });
    if (client.initial) try w.writeAll("null") else try w.print("\"{d}\"", .{client.sequence});
    try w.print(",\"type\":\"{s}\",\"upsert\":[", .{if (client.initial) @as([]const u8, "snapshot") else "delta"});
    var first = true;
    var it = manager.state.iterator();
    while (it.next()) |entry| {
        if (!client.include_unmanaged and std.mem.startsWith(u8, entry.key_ptr.*, "unmanaged_window:")) continue;
        const old = client.previous.get(entry.key_ptr.*);
        if (!client.initial and old != null and std.mem.eql(u8, old.?, entry.value_ptr.*)) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll(entry.value_ptr.*);
    }
    try w.writeAll("],\"removed\":[");
    first = true;
    it = client.previous.iterator();
    while (it.next()) |entry| if (!manager.state.contains(entry.key_ptr.*)) {
        if (!first) try w.writeByte(',');
        first = false;
        try std.json.Stringify.value(entry.key_ptr.*, .{}, w);
    };
    try w.writeAll("]}");
    const bytes = buffer.written();
    if (bytes.len > limit) return error.StateTooLarge;
}

fn sendSnapshot(manager: *ShellManager, client: *Client) !void {
    var fresh: Client = .{ .include_unmanaged = client.include_unmanaged };
    var buffer: std.Io.Writer.Allocating = .init(util.gpa);
    defer buffer.deinit();
    try manager.writeBatch(&fresh, &buffer);
    try client.socket.?.snapshotResult(buffer.written());
}

fn sendBatch(manager: *ShellManager, client: *Client) !void {
    var buffer: std.Io.Writer.Allocating = .init(util.gpa);
    defer buffer.deinit();
    try manager.writeBatch(client, &buffer);
    const bytes = buffer.written();
    // Retain only one bounded baseline and one unacknowledged wire batch.
    clear(&client.previous);
    var it = manager.state.iterator();
    while (it.next()) |entry| {
        if (!client.include_unmanaged and std.mem.startsWith(u8, entry.key_ptr.*, "unmanaged_window:")) continue;
        const key = try util.gpa.dupe(u8, entry.key_ptr.*);
        errdefer util.gpa.free(key);
        const value = try util.gpa.dupe(u8, entry.value_ptr.*);
        errdefer util.gpa.free(value);
        try client.previous.put(util.gpa, key, value);
    }
    client.serial +%= 1;
    if (client.socket) |socket| {
        try socket.stateEvent(bytes);
    } else {
        client.resource.?.sendBegin(client.serial);
        var offset: usize = 0;
        while (offset < bytes.len) {
            const chunk = bytes[offset..@min(bytes.len, offset + 3000)];
            var array: wl.Array = .{ .size = chunk.len, .alloc = chunk.len, .data = @constCast(chunk.ptr) };
            client.resource.?.sendData(&array);
            offset += chunk.len;
        }
        client.resource.?.sendDone(client.serial);
    }
    client.sequence = manager.sequence;
    client.initial = false;
    client.inflight = true;
}

fn result(client: *Client, id: u32, status: Status) void {
    var buf: [32]u8 = undefined;
    const sequence = std.mem.printSentinel(&buf, "{d}", .{server.shell_manager.sequence}, 0) catch unreachable;
    if (client.socket) |socket| {
        socket.commandResult(status, sequence) catch socket.fail();
    } else client.resource.?.sendResult(id, @fromBackingInt(@intCast(@backingInt(status))), sequence);
}

fn request(resource: *protocol, req: protocol.Request, client: *Client) void {
    switch (req) {
        .destroy => resource.destroy(),
        .subscribe, .subscribe_unmanaged => {
            client.include_unmanaged = req == .subscribe_unmanaged;
            if (client.subscribed) {
                resource.getClient().postImplementationError("duplicate shell subscription");
                return;
            }
            client.subscribed = true;
            server.shell_manager.dirty();
        },
        .ack => |args| {
            if (!client.inflight or args.serial != client.serial) {
                resource.getClient().postImplementationError("invalid shell acknowledgement");
                return;
            }
            client.inflight = false;
            server.shell_manager.dirty();
        },
        .identify_workspace => |args| {
            var buf: [32]u8 = undefined;
            const ws = @import("WorkspaceManager.zig").workspaceForResource(args.workspace);
            const id = if (ws) |value| std.mem.printSentinel(&buf, "{d}", .{value.id}, 0) catch unreachable else "";
            resource.sendWorkspaceId(args.request_id, id);
        },
        .get_window_decoration => |args| {
            if (resource.getVersion() < 4) {
                resource.getClient().postImplementationError("unsupported shell decoration request");
                return;
            }
            getWindowDecoration(resource, client, args.request_id, std.mem.span(args.window_id), args.placement, args.surface, args.id);
        },
        .window_interactive_move => |args| {
            if (resource.getVersion() < 4) {
                resource.getClient().postImplementationError("unsupported shell decoration request");
                return;
            }
            const status = startInteractive(client, std.mem.span(args.window_id), std.mem.span(args.seat), args.serial, null);
            result(client, args.request_id, status);
        },
        .window_interactive_resize => |args| {
            if (resource.getVersion() < 4) {
                resource.getClient().postImplementationError("unsupported shell decoration request");
                return;
            }
            const status = startInteractive(client, std.mem.span(args.window_id), std.mem.span(args.seat), args.serial, args.edges);
            result(client, args.request_id, status);
        },
        .command => |args| {
            // These decisions do not require a settled policy transaction.
            // An absent external controller must not turn unsupported into a timeout.
            if (server.lock_manager.state != .unlocked) {
                result(client, args.request_id, .locked);
                return;
            }
            if (server.aqueous.mode != .internal) {
                result(client, args.request_id, .unsupported);
                return;
            }
            if (client.pending != null or client.queued != null) {
                result(client, args.request_id, .busy);
                return;
            }
            const target = std.mem.span(args.target);
            const seat = std.mem.span(args.seat);
            const value = std.mem.span(args.value);
            if (target.len > 1024 or seat.len > 1024 or value.len > 1024) {
                result(client, args.request_id, .invalid);
                return;
            }
            if (@backingInt(args.action) >= @typeInfo(Types.Action).@"enum".field_names.len) {
                result(client, args.request_id, .invalid);
                return;
            }
            const action: Types.Action = @fromBackingInt(@intCast(@backingInt(args.action)));
            const ipc_only = switch (action) {
                .overview_select, .overview_activate, .overview_cancel, .switcher_select => true,
                else => false,
            };
            if (client.socket == null and ipc_only) {
                result(client, args.request_id, .unsupported);
                return;
            }
            if (action == .session_reload and resource.getVersion() < 2) {
                result(client, args.request_id, .unsupported);
                return;
            }
            if (@backingInt(action) >= @backingInt(Types.Action.pinboard_show) and resource.getVersion() < 5) {
                result(client, args.request_id, .unsupported);
                return;
            }
            client.queued_id = args.request_id;
            client.queued = (Types.Command{ .action = action, .target = target, .seat = seat, .value = value }).clone(util.gpa) catch {
                result(client, args.request_id, .unavailable);
                return;
            };
            server.shell_manager.dirty();
        },
    }
}

fn windowForId(id: []const u8) ?*Window {
    if (id.len == 0) return null;
    var it = server.wm.windows.iterator();
    while (it.next()) |window| {
        if (window.state != .mapped) continue;
        const wid = windowId(window) orelse continue;
        if (std.mem.eql(u8, wid, id)) return window;
    }
    return null;
}

fn shellDecorationCount(owner: ?*wl.Client) u32 {
    var count: u32 = 0;
    var windows = server.wm.windows.iterator();
    while (windows.next()) |window| {
        inline for (.{ &window.decorations_above, &window.decorations_below }) |decorations| {
            var it = decorations.iterator(.forward);
            while (it.next()) |decoration| {
                if (decoration.shell and (owner == null or decoration.owner == owner)) count += 1;
            }
        }
    }
    return count;
}

fn inertDecorationRequest(object: *aqueous.ShellDecorationV1, req: aqueous.ShellDecorationV1.Request, _: ?*anyopaque) void {
    if (req == .destroy) object.destroy();
}

/// Create an inert decoration object for a rejected get_window_decoration and
/// report the recoverable status. The client must destroy the inert object.
fn rejectDecoration(resource: *protocol, client: *Client, request_id: u32, id: u32, status: Status) void {
    const object = aqueous.ShellDecorationV1.create(resource.getClient(), 1, id) catch {
        resource.getClient().postNoMemory();
        return;
    };
    object.setHandler(?*anyopaque, inertDecorationRequest, null, null);
    result(client, request_id, status);
}

fn getWindowDecoration(
    resource: *protocol,
    client: *Client,
    request_id: u32,
    window_id: []const u8,
    placement: protocol.DecorationPlacement,
    surface: *wl.Surface,
    id: u32,
) void {
    if (client.socket != null) return rejectDecoration(resource, client, request_id, id, .unsupported);
    if (@backingInt(placement) > 1 or window_id.len > 1024) return rejectDecoration(resource, client, request_id, id, .invalid);
    if (server.aqueous.mode != .internal) return rejectDecoration(resource, client, request_id, id, .unsupported);
    if (server.lock_manager.state != .unlocked) return rejectDecoration(resource, client, request_id, id, .locked);
    const window = windowForId(window_id) orelse return rejectDecoration(resource, client, request_id, id, .not_found);
    if (shellDecorationCount(resource.getClient()) >= 64 or shellDecorationCount(null) >= 512) {
        return rejectDecoration(resource, client, request_id, id, .busy);
    }
    const above = placement == .above;
    const decoration = Decoration.createShell(
        resource.getClient(),
        1,
        id,
        wlr.Surface.fromWlSurface(surface),
        if (above) window.decorations_above_tree else window.decorations_below_tree,
    ) catch |err| switch (err) {
        error.OutOfMemory, error.ResourceCreateFailed => {
            resource.getClient().postNoMemory();
            return;
        },
        // setRole already posted a protocol error for a surface with a role.
        error.AlreadyHasRole => return,
    };
    if (above) {
        window.decorations_above.append(decoration);
    } else {
        window.decorations_below.append(decoration);
    }
    result(client, request_id, .applied);
    server.wm.dirtyWindowing();
    server.shell_manager.dirty();
}

fn startInteractive(client: *Client, window_id: []const u8, seat_name: []const u8, serial: u32, edges: ?u32) Status {
    if (client.socket != null) return .unsupported;
    if (window_id.len > 1024 or seat_name.len > 1024) return .invalid;
    if (server.aqueous.mode != .internal) return .unsupported;
    if (server.lock_manager.state != .unlocked) return .locked;
    if (edges) |value| {
        if (value == 0 or value & ~@as(u32, 15) != 0) return .invalid;
    }
    const window = windowForId(window_id) orelse return .not_found;
    const seat = Commands.findSeat(seat_name) orelse return if (seat_name.len == 0) .ambiguous_seat else .not_found;
    // Same contract as xdg_toplevel.move/resize: the serial must belong to the
    // seat's current pointer grab, i.e. a real button press on the titlebar.
    if (!seat.wlr_seat.validatePointerGrabSerial(null, serial)) return .invalid;
    if (edges) |value| {
        window.wm_scheduled.pointer_resize_requested = .{
            .seat = seat,
            .edges = .{
                .top = value & 1 != 0,
                .bottom = value & 2 != 0,
                .left = value & 4 != 0,
                .right = value & 8 != 0,
            },
        };
    } else {
        window.wm_scheduled.pointer_move_requested = seat;
    }
    server.wm.dirtyWindowing();
    return .applied;
}

pub fn attachSocket(socket: *@import("IpcServer.zig").Client) !*Client {
    const manager = &server.shell_manager;
    if (manager.client_count >= 16) return error.ClientLimit;
    const client = try util.gpa.create(Client);
    client.* = .{ .socket = socket };
    manager.clients.append(client);
    manager.client_count += 1;
    return client;
}

fn fail(client: *Client, message: [:0]const u8) void {
    if (client.socket) |socket| socket.fail() else client.resource.?.getClient().postImplementationError(message);
}
