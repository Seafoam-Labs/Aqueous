// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Types = @import("ShellCommand.zig");
pub const max_request = 65536;
pub const max_batch = 4194304;
pub const max_frame = max_batch + max_request;
pub const max_depth = 16;
pub const Op = enum { hello, snapshot, subscribe, ack, command, @"window.icon", @"display.snapshot", @"display.preview.features", @"display.preview.evidence", @"display.candidate", @"display.preview.begin", @"display.preview.status", @"display.preview.revert", @"display.preview.authorize", @"display.preview.finalize", @"display.virtual_output.create", @"display.virtual_output.remove" };
pub const Request = struct {
    id: []const u8,
    number: u128,
    version: i64,
    session: []const u8,
    op: []const u8,
    params: std.json.ObjectMap,
};

pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Request {
    if (bytes.len > max_request or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidFrame;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |ch| {
        if (quoted) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') quoted = false;
        } else switch (ch) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return error.InvalidFrame;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidFrame;
                depth -= 1;
            },
            else => {},
        }
    }
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    if (value != .object) return error.InvalidFrame;
    const obj = value.object;
    const id = try string(obj, "id");
    if (id.len == 0 or id.len > 20) return error.InvalidFrame;
    for (id) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidFrame;
    const version = obj.get("ipc") orelse return error.InvalidFrame;
    if (version != .integer) return error.InvalidFrame;
    const params = obj.get("params") orelse return error.InvalidFrame;
    if (params != .object) return error.InvalidFrame;
    return .{ .id = id, .number = try std.fmt.parseInt(u128, id, 10), .version = version.integer, .session = try optionalString(obj, "session"), .op = try string(obj, "op"), .params = params.object };
}

pub fn string(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = obj.get(key) orelse return error.Invalid;
    if (value != .string or value.string.len > 1024 or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.Invalid;
    return value.string;
}

fn optionalString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    return if (obj.contains(key)) try string(obj, key) else "";
}

pub fn only(obj: std.json.ObjectMap, keys: []const []const u8) !void {
    for (obj.keys()) |key| {
        for (keys) |allowed| {
            if (std.mem.eql(u8, key, allowed)) break;
        } else return error.Invalid;
    }
}

pub fn command(a: std.mem.Allocator, params: std.json.ObjectMap) !Types.Command {
    try only(params, &.{ "action", "fields" });
    const action = try string(params, "action");
    const f = params.get("fields") orelse return error.Invalid;
    if (f != .object) return error.Invalid;
    const fields = f.object;
    const mappings = .{
        .{ "window.activate", Types.Action.window_activate },       .{ "window.close", Types.Action.window_close },
        .{ "window.minimized", Types.Action.window_minimized },     .{ "window.maximized", Types.Action.window_maximized },
        .{ "window.fullscreen", Types.Action.window_fullscreen },   .{ "window.move", Types.Action.window_move_workspace },
        .{ "workspace.activate", Types.Action.workspace_activate }, .{ "workspace.rename", Types.Action.workspace_rename },
        .{ "keyboard.set", Types.Action.keyboard_set },             .{ "keyboard.next", Types.Action.keyboard_next },
        .{ "overview.show", Types.Action.overview_show },           .{ "overview.hide", Types.Action.overview_hide },
        .{ "overview.toggle", Types.Action.overview_toggle },       .{ "session.exit", Types.Action.session_exit },
        .{ "session.reload", Types.Action.session_reload },         .{ "switcher.next", Types.Action.switcher_next },
        .{ "switcher.previous", Types.Action.switcher_previous },   .{ "switcher.dismiss", Types.Action.switcher_dismiss },
        .{ "pinboard.show", Types.Action.pinboard_show },           .{ "pinboard.hide", Types.Action.pinboard_hide },
        .{ "pinboard.toggle", Types.Action.pinboard_toggle },       .{ "pinboard.pin", Types.Action.pinboard_pin },
        .{ "pinboard.unpin", Types.Action.pinboard_unpin },         .{ "overview.select", Types.Action.overview_select },
        .{ "overview.activate", Types.Action.overview_activate },   .{ "overview.cancel", Types.Action.overview_cancel },
        .{ "switcher.select", Types.Action.switcher_select },
    };
    const selected: Types.Action = blk: {
        inline for (mappings) |mapping| if (std.mem.eql(u8, action, mapping[0])) break :blk mapping[1];
        return error.Unsupported;
    };
    var cmd: Types.Command = .{ .action = selected, .output_by_id = true };
    switch (selected) {
        .window_activate, .workspace_activate => {
            try only(fields, &.{ "id", "seat" });
            cmd.target = try string(fields, "id");
            cmd.seat = try optionalString(fields, "seat");
        },
        .window_close => {
            try only(fields, &.{"id"});
            cmd.target = try string(fields, "id");
        },
        .window_minimized, .window_maximized, .window_fullscreen => {
            try only(fields, &.{ "id", "value" });
            cmd.target = try string(fields, "id");
            const value = fields.get("value") orelse return error.Invalid;
            if (value != .bool) return error.Invalid;
            cmd.value = if (value.bool) "true" else "false";
        },
        .window_move_workspace => {
            try only(fields, &.{ "id", "workspace", "output" });
            cmd.target = try string(fields, "id");
            if (fields.contains("workspace") == fields.contains("output")) return error.Invalid;
            if (fields.contains("output")) {
                cmd.action = .window_move_output;
                cmd.value = try string(fields, "output");
            } else cmd.value = try string(fields, "workspace");
        },
        .workspace_rename => {
            try only(fields, &.{ "id", "name" });
            cmd.target = try string(fields, "id");
            cmd.value = try string(fields, "name");
            if (std.mem.indexOfAny(u8, cmd.value, "\r\n") != null) return error.Invalid;
        },
        .keyboard_set, .keyboard_next => {
            try only(fields, if (selected == .keyboard_set) &.{ "seat", "group", "index" } else &.{ "seat", "group" });
            cmd.seat = try optionalString(fields, "seat");
            cmd.target = try optionalString(fields, "group");
            if (selected == .keyboard_set) {
                const index = fields.get("index") orelse return error.Invalid;
                if (index != .integer or index.integer < 0 or index.integer > std.math.maxInt(u32)) return error.Invalid;
                cmd.value = try std.fmt.allocPrint(a, "{d}", .{index.integer});
            }
        },
        .switcher_next, .switcher_previous, .switcher_dismiss => {
            try only(fields, &.{ "output", "workspace", "seat", "reduced_motion", "scope" });
            cmd.value = try string(fields, "output");
            if (fields.get("scope")) |scope| {
                if (scope != .string or !std.mem.eql(u8, scope.string, "all")) return error.Invalid;
                cmd.scope = .all;
                if (fields.contains("workspace")) return error.Invalid;
            } else cmd.target = try string(fields, "workspace");
            cmd.seat = try optionalString(fields, "seat");
            if (fields.get("reduced_motion")) |v| {
                if (v != .bool) return error.Invalid;
                cmd.reduced_motion = v.bool;
            }
        },
        .overview_show, .overview_toggle => {
            try only(fields, &.{"output"});
            cmd.value = try string(fields, "output");
        },
        .overview_select => {
            try only(fields, &.{"id"});
            cmd.target = try string(fields, "id");
        },
        .overview_activate, .switcher_select => {
            try only(fields, &.{ "id", "seat" });
            cmd.target = try string(fields, "id");
            cmd.seat = try optionalString(fields, "seat");
        },
        .overview_hide, .overview_cancel, .session_exit, .session_reload => try only(fields, &.{}),
        .pinboard_show, .pinboard_hide, .pinboard_toggle => {
            try only(fields, &.{"seat"});
            cmd.seat = try optionalString(fields, "seat");
        },
        .pinboard_pin => {
            try only(fields, &.{"id"});
            cmd.target = try string(fields, "id");
        },
        .pinboard_unpin => try only(fields, &.{}),
        .window_move_output => unreachable,
    }
    return cmd;
}

pub fn peerAllowed(query_succeeded: bool, peer_uid: u32, own_uid: u32) bool {
    return query_succeeded and peer_uid == own_uid;
}

test "bounded parsing and credential failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try parse(a, "{\"ipc\":1,\"id\":\"18446744073709551616\",\"op\":\"hello\",\"params\":{}}");
    try std.testing.expectEqual(@as(u128, 18446744073709551616), request.number);
    try std.testing.expectError(error.InvalidFrame, parse(a, "{\"ipc\":1,\"id\":\"-1\",\"op\":\"hello\",\"params\":{}}"));
    try std.testing.expectError(error.InvalidFrame, parse(a, "[[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]]"));
    try std.testing.expectError(error.InvalidFrame, parse(a, "\xff"));
    try std.testing.expect(!peerAllowed(false, 1000, 1000));
    try std.testing.expect(!peerAllowed(true, 1001, 1000));
    try std.testing.expect(peerAllowed(true, 1000, 1000));
}

test "typed command conversion rejects ambiguous moves and nonboolean state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"window.move\",\"fields\":{\"id\":\"w\",\"output\":\"2\"}}", .{});
    const cmd = try command(a, good.object);
    try std.testing.expectEqual(Types.Action.window_move_output, cmd.action);
    try std.testing.expect(cmd.output_by_id);
    const reload = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"session.reload\",\"fields\":{}}", .{});
    try std.testing.expectEqual(Types.Action.session_reload, (try command(a, reload.object)).action);
    for ([_][]const u8{
        "{\"action\":\"window.move\",\"fields\":{\"id\":\"w\",\"output\":\"2\",\"workspace\":\"3\"}}",
        "{\"action\":\"window.fullscreen\",\"fields\":{\"id\":\"w\",\"value\":\"true\"}}",
        "{\"action\":\"session.exit\",\"fields\":{\"extra\":true}}",
        "{\"action\":\"session.reload\",\"fields\":{\"extra\":true}}",
    }) |bytes| {
        const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        try std.testing.expectError(error.Invalid, command(a, bad.object));
    }
}

test "pinboard commands map visibility, pin and unpin with bounded fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toggle = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"pinboard.toggle\",\"fields\":{\"seat\":\"default\"}}", .{});
    const cmd = try command(a, toggle.object);
    try std.testing.expectEqual(Types.Action.pinboard_toggle, cmd.action);
    try std.testing.expectEqualStrings("default", cmd.seat);
    const pin = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"pinboard.pin\",\"fields\":{\"id\":\"w\"}}", .{});
    const pin_cmd = try command(a, pin.object);
    try std.testing.expectEqual(Types.Action.pinboard_pin, pin_cmd.action);
    try std.testing.expectEqualStrings("w", pin_cmd.target);
    const unpin = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"pinboard.unpin\",\"fields\":{}}", .{});
    try std.testing.expectEqual(Types.Action.pinboard_unpin, (try command(a, unpin.object)).action);
    for ([_][]const u8{
        "{\"action\":\"pinboard.show\",\"fields\":{\"output\":\"2\"}}",
        "{\"action\":\"pinboard.pin\",\"fields\":{}}",
        "{\"action\":\"pinboard.unpin\",\"fields\":{\"id\":\"w\"}}",
        "{\"action\":\"pinboard.toggle\",\"fields\":{\"seat\":\"default\",\"extra\":true}}",
    }) |bytes| {
        const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        try std.testing.expectError(error.Invalid, command(a, bad.object));
    }
}

test "semantic overview and switcher commands use bounded window targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const select = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"overview.select\",\"fields\":{\"id\":\"card\"}}", .{});
    const select_cmd = try command(a, select.object);
    try std.testing.expectEqual(Types.Action.overview_select, select_cmd.action);
    try std.testing.expectEqualStrings("card", select_cmd.target);
    const activate = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"overview.activate\",\"fields\":{\"id\":\"card\",\"seat\":\"default\"}}", .{});
    const activate_cmd = try command(a, activate.object);
    try std.testing.expectEqual(Types.Action.overview_activate, activate_cmd.action);
    try std.testing.expectEqualStrings("default", activate_cmd.seat);
    const cancel = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"overview.cancel\",\"fields\":{}}", .{});
    try std.testing.expectEqual(Types.Action.overview_cancel, (try command(a, cancel.object)).action);
    const switcher = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"switcher.select\",\"fields\":{\"id\":\"ring-window\"}}", .{});
    const switcher_cmd = try command(a, switcher.object);
    try std.testing.expectEqual(Types.Action.switcher_select, switcher_cmd.action);
    try std.testing.expectEqualStrings("ring-window", switcher_cmd.target);
    for ([_][]const u8{
        "{\"action\":\"overview.select\",\"fields\":{}}",
        "{\"action\":\"overview.select\",\"fields\":{\"id\":\"card\",\"seat\":\"default\"}}",
        "{\"action\":\"overview.activate\",\"fields\":{\"id\":\"card\",\"output\":\"2\"}}",
        "{\"action\":\"overview.cancel\",\"fields\":{\"id\":\"card\"}}",
        "{\"action\":\"switcher.select\",\"fields\":{\"id\":\"ring-window\",\"workspace\":\"3\"}}",
    }) |bytes| {
        const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        try std.testing.expectError(error.Invalid, command(a, bad.object));
    }
}

pub const IconRequest = struct { id: []const u8, revision: u64, size: u32, scale: u32 };
pub fn iconRequest(params: std.json.ObjectMap) !IconRequest {
    if (params.count() != 4) return error.Invalid;
    const id = try string(params, "id");
    const rev = try string(params, "revision");
    if (id.len == 0 or rev.len == 0 or rev.len > 20) return error.Invalid;
    for (rev) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    const size = params.get("size") orelse return error.Invalid;
    const scale = params.get("scale") orelse return error.Invalid;
    if (size != .integer or scale != .integer or size.integer < 1 or size.integer > 256 or
        scale.integer < 1 or scale.integer > 8 or size.integer * scale.integer > 256) return error.Invalid;
    return .{ .id = id, .revision = try std.fmt.parseInt(u64, rev, 10), .size = @intCast(size.integer), .scale = @intCast(scale.integer) };
}

test "icon query rejects invalid revisions, oversized requests and ambiguous fields" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "{\"id\":\"w\",\"revision\":\"1\",\"size\":257,\"scale\":1}",
        "{\"id\":\"w\",\"revision\":\"-1\",\"size\":32,\"scale\":1}",
        "{\"id\":\"w\",\"revision\":\"1\",\"size\":64,\"scale\":0}",
        "{\"id\":\"w\",\"revision\":\"1\",\"size\":64,\"scale\":8}",
        "{\"id\":\"w\",\"revision\":\"1\",\"size\":64,\"scale\":1,\"extra\":true}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.Invalid, iconRequest(parsed.value.object));
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"id\":\"w\",\"revision\":\"123\",\"size\":32,\"scale\":2}", .{});
    defer parsed.deinit();
    const request = try iconRequest(parsed.value.object);
    try std.testing.expectEqual(@as(u32, 2), request.scale);
    try std.testing.expectEqual(@as(u64, 123), request.revision);
}

test "switcher commands retain scope seat and motion across queue cloning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"action":"switcher.previous","fields":{"output":"2","workspace":"3","seat":"default","reduced_motion":true}}
    , .{});
    const cmd = try command(a, good.object);
    const owned = try cmd.clone(std.testing.allocator);
    defer owned.deinit(std.testing.allocator);
    try std.testing.expectEqual(Types.Action.switcher_previous, owned.action);
    try std.testing.expectEqualStrings("3", owned.target);
    try std.testing.expectEqualStrings("2", owned.value);
    try std.testing.expectEqualStrings("default", owned.seat);
    try std.testing.expect(owned.reduced_motion and owned.output_by_id);
    _ = good.object.getPtr("fields").?.object.swapRemove("workspace");
    try std.testing.expectError(error.Invalid, command(a, good.object));
}

test "global switcher omits workspace and preserves scope through cloning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"action":"switcher.next","fields":{"output":"2","scope":"all","seat":"default","reduced_motion":true}}
    , .{});
    const cmd = try command(a, good.object);
    const owned = try cmd.clone(std.testing.allocator);
    defer owned.deinit(std.testing.allocator);
    try std.testing.expect(owned.scope == .all);
    try std.testing.expectEqualStrings("", owned.target);
    try std.testing.expectEqualStrings("default", owned.seat);
    try std.testing.expect(owned.reduced_motion);
    for ([_][]const u8{
        \\{"action":"switcher.next","fields":{"output":"2","scope":"all","workspace":"3"}}
        ,
        \\{"action":"switcher.next","fields":{"output":"2","scope":"unknown"}}
        ,
        \\{"action":"switcher.next","fields":{"output":"2","scope":null}}
        ,
        \\{"action":"switcher.next","fields":{"output":"2"}}
    }) |bad| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bad, .{});
        try std.testing.expectError(error.Invalid, command(a, parsed.object));
    }
}
