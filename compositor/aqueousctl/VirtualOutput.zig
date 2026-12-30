// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
//! One-shot explicit virtual output control through the private outputd socket.
const std = @import("std");
const mem = std.mem;
const a = std.heap.c_allocator;

const Action = enum { create, remove };

const Options = struct {
    action: Action,
    name: ?[]const u8 = null,
    json: bool = false,
};

pub fn handles(args: []const [:0]const u8) bool {
    return args.len >= 2 and mem.eql(u8, args[1], "virtual-output");
}

fn parse(args: []const [:0]const u8) !Options {
    if (args.len < 3) return error.InvalidArguments;
    const action: Action = if (mem.eql(u8, args[2], "create"))
        .create
    else if (mem.eql(u8, args[2], "remove"))
        .remove
    else
        return error.InvalidArguments;

    var options: Options = .{ .action = action };
    var positional_name: ?[]const u8 = null;
    var i: usize = 3;
    while (i < args.len) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--json")) {
            if (options.json) return error.InvalidArguments;
            options.json = true;
            i += 1;
        } else if (action == .create and mem.eql(u8, arg, "--name")) {
            if (options.name != null or i + 1 >= args.len or args[i + 1].len == 0) return error.InvalidArguments;
            options.name = args[i + 1];
            i += 2;
        } else if (action == .remove and !mem.startsWith(u8, arg, "--") and positional_name == null and arg.len != 0) {
            positional_name = arg;
            i += 1;
        } else return error.InvalidArguments;
    }
    if (action == .remove) options.name = positional_name orelse return error.InvalidArguments;
    return options;
}

pub fn run(args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !void {
    const options = try parse(args);

    var request = std.Io.Writer.Allocating.init(a);
    defer request.deinit();
    var request_json: std.json.Stringify = .{ .writer = &request.writer };
    try request_json.beginObject();
    try request_json.objectField("op");
    try request_json.write(switch (options.action) {
        .create => "create_virtual",
        .remove => "remove_virtual",
    });
    if (options.name) |name| {
        try request_json.objectField("name");
        try request_json.write(name);
    }
    try request_json.endObject();
    try request.writer.writeByte('\n');

    var parsed = @import("OutputInfo.zig").readRequest(a, request.written()) orelse return error.OutputServiceUnavailable;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const ok_value = parsed.value.object.get("ok") orelse return error.InvalidResponse;
    if (ok_value != .bool) return error.InvalidResponse;
    if (!ok_value.bool) {
        const message = if (parsed.value.object.get("error")) |value|
            if (value == .string) value.string else "request failed"
        else
            "request failed";
        try err.print("aqueousctl: virtual-output: {s}\n", .{message});
        try err.flush();
        return error.Reported;
    }

    if (options.json) {
        try std.json.Stringify.value(parsed.value, .{}, out);
        try out.writeByte('\n');
    } else {
        const name_value = parsed.value.object.get("name") orelse return error.InvalidResponse;
        if (name_value != .string) return error.InvalidResponse;
        try out.print("{s}\n", .{name_value.string});
    }
    try out.flush();
}

test "virtual-output argument parsing" {
    const create = try parse(&.{ "aqueousctl", "virtual-output", "create" });
    try std.testing.expectEqual(Action.create, create.action);
    try std.testing.expect(create.name == null);
    try std.testing.expect(!create.json);

    const named = try parse(&.{ "aqueousctl", "virtual-output", "create", "--name", "VIRTUAL-1", "--json" });
    try std.testing.expectEqual(Action.create, named.action);
    try std.testing.expectEqualStrings("VIRTUAL-1", named.name.?);
    try std.testing.expect(named.json);

    const remove = try parse(&.{ "aqueousctl", "virtual-output", "remove", "VIRTUAL-1", "--json" });
    try std.testing.expectEqual(Action.remove, remove.action);
    try std.testing.expectEqualStrings("VIRTUAL-1", remove.name.?);
    try std.testing.expect(remove.json);

    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output", "create", "--name" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output", "create", "--name", "" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output", "remove" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output", "remove", "A", "B" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "aqueousctl", "virtual-output", "create", "--json", "--json" }));
}
