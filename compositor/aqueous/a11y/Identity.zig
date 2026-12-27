// SPDX-License-Identifier: GPL-3.0-only
//! Pure AT-SPI application and toplevel candidate matching.
//!
//! This module has no D-Bus or compositor dependencies. Callers provide a
//! bounded snapshot; a missing or ambiguous match never guesses an object path.

const std = @import("std");

pub const role_dialog: u32 = 16;
pub const role_filler: u32 = 20;
pub const role_frame: u32 = 23;
pub const role_internal_frame: u32 = 28;
pub const role_window: u32 = 69;

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const Candidate = struct {
    path: []const u8,
    name: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    role: u32,
    extents: ?Rect = null,
};

pub const Application = struct {
    bus_name: []const u8,
    pid: i32,
    app_id: ?[]const u8 = null,
    complete: bool = true,
    candidates: []const Candidate = &.{},
};

pub const WindowSnapshot = struct {
    pid: i32,
    title: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    box: ?Rect = null,
};

pub const Match = struct {
    app_dbus_name: ?[]const u8 = null,
    toplevel_object_path: ?[]const u8 = null,
    pid: i32,
};

pub fn isToplevelRole(role: u32) bool {
    // Qt exposes a top-level QWidget as a depth-one filler; the transport only
    // emits that role as a candidate for depth-one nodes.
    return role == role_frame or role == role_window or role == role_dialog or
        role == role_internal_frame or role == role_filler;
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn validPath(path: []const u8) bool {
    return path.len > 1 and path[0] == '/' and !std.mem.eql(u8, path, "/org/a11y/atspi/null");
}

fn rectsEqual(a: Rect, b: Rect) bool {
    return a.width > 0 and a.height > 0 and b.width > 0 and b.height > 0 and
        a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
}

/// Return evidence bits for a candidate, or null when a known metadata value
/// contradicts the window. App ID is stronger than title; exact extents are a
/// smaller tie-breaker because screen and Wayland coordinates can differ under
/// scaling and transforms.
fn duplicatePath(candidates: []const Candidate, index: usize) bool {
    for (candidates, 0..) |other, other_index| {
        if (other_index != index and std.mem.eql(u8, other.path, candidates[index].path)) return true;
    }
    return false;
}

fn evidence(app: Application, candidate: Candidate, window: WindowSnapshot) ?u8 {
    if (!isToplevelRole(candidate.role) or !validPath(candidate.path)) return null;

    var score: u8 = 0;
    if (nonempty(window.title)) |title| {
        if (candidate.name) |name| {
            if (name.len == 0 or !std.mem.eql(u8, name, title)) return null;
            score |= 2;
        }
    }

    if (nonempty(window.app_id)) |app_id| {
        // Application-level AccessibleId is authoritative. Toolkits such as Qt
        // also publish a widget/object AccessibleId (for example
        // "QApplication.QWidget") on the top-level child, which must not
        // contradict the application identity. Use that child ID only when the
        // application itself exposes no ID.
        const candidate_app_id = nonempty(app.app_id) orelse nonempty(candidate.app_id);
        if (candidate_app_id) |candidate_id| {
            if (!std.mem.eql(u8, candidate_id, app_id)) return null;
            score |= 4;
        }
    }

    if (candidate.extents) |extents| {
        if (window.box) |box| {
            if (rectsEqual(extents, box)) score |= 1;
        }
    }

    return if (score == 0) null else score;
}

/// Match a bounded AT-SPI snapshot against one compositor window.
///
/// Exactly one application record for the PID is required before returning an
/// application bus name. A path is returned only when one candidate has the
/// strongest unique evidence. Otherwise the result deliberately retains just
/// the application identity, or only the PID when application identity itself
/// is not unique.
pub fn match(apps: []const Application, window: WindowSnapshot) Match {
    var result = Match{ .pid = window.pid };
    // An unresolved PID may belong to another registry application. Without
    // that information, no other application can be proven unique.
    for (apps) |app| {
        if (app.pid <= 0) return result;
    }
    var application_index: ?usize = null;
    var application_matches: usize = 0;
    for (apps, 0..) |app, index| {
        if (app.pid != window.pid) continue;
        application_matches += 1;
        if (app.bus_name.len != 0) application_index = index;
    }
    if (application_matches != 1) return result;
    const app_index = application_index orelse return result;
    const app = apps[app_index];
    result.app_dbus_name = app.bus_name;
    if (!app.complete) return result;

    var best_score: u8 = 0;
    var best_path: ?[]const u8 = null;
    var best_count: usize = 0;
    for (app.candidates, 0..) |candidate, candidate_index| {
        if (duplicatePath(app.candidates, candidate_index)) continue;
        const score = evidence(app, candidate, window) orelse continue;
        if (score > best_score) {
            best_score = score;
            best_path = candidate.path;
            best_count = 1;
        } else if (score == best_score) {
            best_count += 1;
        }
    }
    if (best_count == 1) result.toplevel_object_path = best_path;
    return result;
}

test "unique title match returns application and toplevel identity" {
    const candidates = [_]Candidate{
        .{ .path = "/org/a11y/atspi/accessible/root/1", .name = "Editor", .role = role_frame },
        .{ .path = "/org/a11y/atspi/accessible/root/2", .name = "Terminal", .role = role_window },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .candidates = &candidates },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor" });
    try std.testing.expectEqualStrings(":1.42", result.app_dbus_name.?);
    try std.testing.expectEqualStrings("/org/a11y/atspi/accessible/root/1", result.toplevel_object_path.?);
    try std.testing.expectEqual(@as(i32, 100), result.pid);
}

test "ambiguous title and incomplete trees never guess a path" {
    const candidates = [_]Candidate{
        .{ .path = "/one", .name = "Same", .role = role_frame },
        .{ .path = "/two", .name = "Same", .role = role_dialog },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .candidates = &candidates },
    };
    const ambiguous = match(&apps, .{ .pid = 100, .title = "Same" });
    try std.testing.expectEqualStrings(":1.42", ambiguous.app_dbus_name.?);
    try std.testing.expect(ambiguous.toplevel_object_path == null);

    var incomplete = apps;
    incomplete[0].complete = false;
    const partial = match(&incomplete, .{ .pid = 100, .title = "Same" });
    try std.testing.expect(partial.toplevel_object_path == null);
}

test "app id and exact extents disambiguate without accepting conflicts" {
    const candidates = [_]Candidate{
        .{ .path = "/one", .name = "Same", .app_id = "org.example.one", .role = role_frame, .extents = .{ .x = 0, .y = 0, .width = 100, .height = 100 } },
        .{ .path = "/two", .name = "Same", .app_id = "org.example.two", .role = role_frame, .extents = .{ .x = 100, .y = 0, .width = 100, .height = 100 } },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .candidates = &candidates },
    };
    const by_app_id = match(&apps, .{ .pid = 100, .title = "Same", .app_id = "org.example.two" });
    try std.testing.expectEqualStrings("/two", by_app_id.toplevel_object_path.?);

    const by_extents = match(&apps, .{ .pid = 100, .title = "Same", .box = .{ .x = 100, .y = 0, .width = 100, .height = 100 } });
    try std.testing.expectEqualStrings("/two", by_extents.toplevel_object_path.?);

    const conflict = match(&apps, .{ .pid = 100, .title = "Same", .app_id = "org.example.missing" });
    try std.testing.expect(conflict.toplevel_object_path == null);
}

test "multiple applications for one pid reduce to pid only" {
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100 },
        .{ .bus_name = ":1.43", .pid = 100 },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor" });
    try std.testing.expect(result.app_dbus_name == null);
    try std.testing.expect(result.toplevel_object_path == null);
    try std.testing.expectEqual(@as(i32, 100), result.pid);
}

test "duplicate accessible paths are not treated as unique evidence" {
    const candidates = [_]Candidate{
        .{ .path = "/same", .name = "Editor", .role = role_frame },
        .{ .path = "/same", .name = "Editor", .role = role_frame },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .candidates = &candidates },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor" });
    try std.testing.expect(result.toplevel_object_path == null);
}

test "unknown application pid prevents claiming a unique identity" {
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100 },
        .{ .bus_name = ":1.43", .pid = 0, .complete = false },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor" });
    try std.testing.expect(result.app_dbus_name == null);
    try std.testing.expect(result.toplevel_object_path == null);
}

test "non-toplevel roles and unknown metadata are not path evidence" {
    const candidates = [_]Candidate{
        .{ .path = "/panel", .name = "Editor", .role = 39 },
        .{ .path = "/unknown", .role = role_frame },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .candidates = &candidates },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor" });
    try std.testing.expectEqualStrings(":1.42", result.app_dbus_name.?);
    try std.testing.expect(result.toplevel_object_path == null);
}

test "Qt-style depth-one filler candidate matches its window title" {
    const candidates = [_]Candidate{
        .{ .path = "/qt/window", .name = "Editor", .role = role_filler },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .app_id = "org.example.qt", .candidates = &candidates },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor", .app_id = "org.example.qt" });
    try std.testing.expectEqualStrings(":1.42", result.app_dbus_name.?);
    try std.testing.expectEqualStrings("/qt/window", result.toplevel_object_path.?);
}

test "Qt-style widget AccessibleId does not override a matching application ID" {
    const candidates = [_]Candidate{
        .{
            .path = "/qt/window",
            .name = "Editor",
            .app_id = "QApplication.QWidget",
            .role = role_filler,
        },
    };
    const apps = [_]Application{
        .{ .bus_name = ":1.42", .pid = 100, .app_id = "org.example.qt", .candidates = &candidates },
    };
    const result = match(&apps, .{ .pid = 100, .title = "Editor", .app_id = "org.example.qt" });
    try std.testing.expectEqualStrings("/qt/window", result.toplevel_object_path.?);
}
