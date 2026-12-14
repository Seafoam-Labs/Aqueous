// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const wm = @import("wm.zig");
const Keysym = @import("xkbcommon").Keysym;
pub const WheelDirection = @import("../input/wheel.zig").Direction;

pub const max_bindings = 160;
pub const max_exec = 32;
pub const max_applications = 16;
pub const max_application_args = 16;
pub const max_application_env = 16;
pub const max_gestures = 16;
pub const default_screenshot_command = "aqueous-shell-action screenshot";

pub const GestureKind = enum { swipe, pinch };

pub const GestureDirection = enum { left, right, up, down, in, out };

pub const GestureBinding = struct {
    kind: GestureKind = undefined,
    direction: GestureDirection = undefined,
    fingers: u8 = undefined,
    verb: wm.Text = .{},
};

pub const Binding = struct {
    modifiers: u32 = 0,
    keysym: u32 = 0,
    wheel: ?WheelDirection = null,
    verb: wm.Text = .{},
};

pub const ExecWhen = enum { startup, reload, always };
pub const Exec = struct {
    name: wm.Text = .{},
    command: wm.Text = .{},
    when: ExecWhen = .startup,
    once: bool = true,
    restart: bool = false,
    log_path: wm.Text = .{},
    env: wm.Text = .{},
};

pub const EnvironmentVariable = struct {
    name: wm.Text = .{},
    value: wm.Text = .{},
};

/// A shell-free application launch profile. Commands are required to be
/// absolute paths so launch behavior is stable across session PATH changes.
pub const Application = struct {
    name: wm.Text = .{},
    desktop_id: wm.Text = .{},
    command: wm.Text = .{},
    args: [max_application_args]wm.Text = undefined,
    arg_count: u8 = 0,
    env: [max_application_env]EnvironmentVariable = undefined,
    env_count: u8 = 0,
};

pub const Snapshot = struct {
    bindings: [max_bindings]Binding = undefined,
    binding_count: u16 = 0,
    exec: [max_exec]Exec = undefined,
    exec_count: u8 = 0,
    applications: [max_applications]Application = undefined,
    application_count: u8 = 0,
    gestures: [max_gestures]GestureBinding = undefined,
    gestures_count: u8 = 0,
    toggle_start_menu: wm.Text = .{},
    spawn_terminal: wm.Text = .{},
    screenshot: wm.Text = .{},
    lock_screen: wm.Text = .{},
    primary_modifier: u32 = 64,

    pub fn find(snapshot: *const Snapshot, keysym: u32, modifiers: u32) ?[]const u8 {
        for (snapshot.bindings[0..snapshot.binding_count]) |*binding| {
            if (binding.wheel == null and binding.keysym == keysym and binding.modifiers == modifiers) return binding.verb.slice();
        }
        return null;
    }

    pub fn findWheel(snapshot: *const Snapshot, direction: WheelDirection, modifiers: u32) ?[]const u8 {
        for (snapshot.bindings[0..snapshot.binding_count]) |*binding| {
            if (binding.wheel == direction and binding.modifiers == modifiers) return binding.verb.slice();
        }
        return null;
    }

    pub fn hasGesture(snapshot: *const Snapshot, kind: GestureKind, fingers: u8) bool {
        for (snapshot.gestures[0..snapshot.gestures_count]) |gesture| {
            if (gesture.kind == kind and gesture.fingers == fingers) return true;
        }
        return false;
    }

    pub fn findGesture(snapshot: *const Snapshot, kind: GestureKind, direction: GestureDirection, fingers: u8) ?[]const u8 {
        for (snapshot.gestures[0..snapshot.gestures_count]) |*gesture| {
            if (gesture.kind == kind and gesture.direction == direction and gesture.fingers == fingers) return gesture.verb.slice();
        }
        return null;
    }

    pub fn findApplication(snapshot: *const Snapshot, name: []const u8) ?*const Application {
        for (snapshot.applications[0..snapshot.application_count]) |*application| {
            if (std.mem.eql(u8, application.name.slice(), name)) return application;
        }
        return null;
    }
};

const defaults = [_]struct { []const u8, []const u8 }{
    .{ "toggle_start_menu", "Super+Space" },                   .{ "spawn_terminal", "Super+Return" },
    .{ "screenshot", "Print" },                                .{ "toggle_overview", "Super+W" },
    .{ "window_switcher_next", "" },                           .{ "window_switcher_previous", "" },
    .{ "window_switcher_dismiss", "" },                        .{ "close_focused", "Super+Q" },
    .{ "cycle_focus", "Super+Tab" },                           .{ "focus_left", "Super+H" },
    .{ "focus_right", "Super+L" },                             .{ "focus_up", "Super+K" },
    .{ "focus_down", "Super+J" },                              .{ "scroll_viewport_left", "Super+Comma" },
    .{ "scroll_viewport_right", "Super+Period" },              .{ "scroll_viewport_left_arrow", "Super+Left" },
    .{ "scroll_viewport_right_arrow", "Super+Right" },         .{ "scroll_viewport_up", "Super+Up" },
    .{ "scroll_viewport_down", "Super+Down" },                 .{ "consume_window_into_column", "Super+Ctrl+J" },
    .{ "expel_window_from_column", "Super+Ctrl+K" },           .{ "move_window_left", "Super+Shift+Left" },
    .{ "move_window_right", "Super+Shift+Right" },             .{ "move_window_up", "Super+Shift+Up" },
    .{ "move_window_down", "Super+Shift+Down" },               .{ "reload_config", "Super+R" },
    .{ "focus_workspace_1", "Super+1" },                       .{ "focus_workspace_2", "Super+2" },
    .{ "focus_workspace_3", "Super+3" },                       .{ "focus_workspace_4", "Super+4" },
    .{ "focus_workspace_5", "Super+5" },                       .{ "focus_workspace_6", "Super+6" },
    .{ "focus_workspace_7", "Super+7" },                       .{ "focus_workspace_8", "Super+8" },
    .{ "focus_workspace_9", "Super+9" },                       .{ "move_to_workspace_1", "Super+Shift+1" },
    .{ "move_to_workspace_2", "Super+Shift+2" },               .{ "move_to_workspace_3", "Super+Shift+3" },
    .{ "move_to_workspace_4", "Super+Shift+4" },               .{ "move_to_workspace_5", "Super+Shift+5" },
    .{ "move_to_workspace_6", "Super+Shift+6" },               .{ "move_to_workspace_7", "Super+Shift+7" },
    .{ "move_to_workspace_8", "Super+Shift+8" },               .{ "move_to_workspace_9", "Super+Shift+9" },
    .{ "focus_workspace_up", "Super+Bracketleft" },            .{ "focus_workspace_down", "Super+Bracketright" },
    .{ "focus_previous_workspace", "Super+BackSpace" },        .{ "move_to_workspace_up", "Super+Shift+Bracketleft" },
    .{ "move_to_workspace_down", "Super+Shift+Bracketright" }, .{ "focus_output_left", "Super+Ctrl+Comma" },
    .{ "focus_output_right", "Super+Ctrl+Period" },            .{ "move_to_output_left", "Super+Shift+Comma" },
    .{ "move_to_output_right", "Super+Shift+Period" },         .{ "rotate_output_clockwise", "Super+Ctrl+R" },
    .{ "toggle_fullscreen", "Super+Shift+F" },                 .{ "toggle_maximize", "Super+Shift+M" },
    .{ "toggle_scrolling_full_width", "Super+Shift+Z" },       .{ "toggle_floating", "Super+Shift+Space" },
    .{ "toggle_minimize", "Super+N" },                         .{ "unminimize_last", "Super+Shift+N" },
    .{ "lock_screen", "Super+Ctrl+L" },                        .{ "untrap_pointer", "Super+grave" },
    // The pinboard toggle stays reachable under keyboard seizure (escape verb).
    .{ "toggle_pinboard", "Super+F1" },                        .{ "pin_focused_window", "Super+Shift+F1" },
    .{ "toggle_debug_tint", "" },
};

pub fn initDefaults(snapshot: *Snapshot) void {
    snapshot.primary_modifier = primaryMask();
    _ = snapshot.screenshot.set(default_screenshot_command);
    for (defaults) |entry| addBuiltin(snapshot, entry[0], entry[1]);
    addBuiltin(snapshot, "cycle_focus_reverse", "Super+Shift+Tab");
    addBuiltinNoRemove(snapshot, "cycle_focus", "Alt+Tab");
    addBuiltinNoRemove(snapshot, "cycle_focus_reverse", "Alt+Shift+Tab");
    addBuiltin(snapshot, "wheel_scroll_left", "Super+WheelUp");
    addBuiltin(snapshot, "wheel_scroll_right", "Super+WheelDown");
    // Meta always names physical Super, including when Alt is primary.
    addBuiltin(snapshot, "wheel_scroll_up", "Alt+Meta+WheelUp");
    addBuiltin(snapshot, "wheel_scroll_down", "Alt+Meta+WheelDown");
    // Touchpad gestures work out of the box like the wheel chords above.
    // Users can rebind them in [gestures] or unbind with an empty string to
    // forward the gesture to clients again.
    addGesture(snapshot, .swipe, .left, 3, "builtin:focus_workspace_down");
    addGesture(snapshot, .swipe, .right, 3, "builtin:focus_workspace_up");
    addGesture(snapshot, .pinch, .in, 4, "builtin:toggle_start_menu");
}

/// Verbs that remain reachable even when a client has seized the keyboard
/// (an honored Xwayland grab) or inhibited compositor shortcuts. They are the
/// user's guaranteed escape from a fullscreen/grabbing window: the workspace
/// window cycle, the global window switcher, and the pointer-untrap hold.
/// Matched by verb so the guarantee follows user rebindings.
pub fn isEscapeVerb(verb: []const u8) bool {
    if (std.mem.eql(u8, verb, "builtin:cycle_focus") or
        std.mem.eql(u8, verb, "builtin:cycle_focus_reverse") or
        std.mem.eql(u8, verb, "builtin:untrap_pointer") or
        std.mem.eql(u8, verb, "builtin:toggle_pinboard")) return true;
    return std.mem.startsWith(u8, verb, "builtin:window_switcher_");
}

pub fn addBuiltin(snapshot: *Snapshot, action: []const u8, chord: []const u8) void {
    removeBuiltin(snapshot, action);
    var verb_buf: [280]u8 = undefined;
    const verb = std.fmt.bufPrint(&verb_buf, "builtin:{s}", .{action}) catch return;
    addBinding(snapshot, chord, verb);
}

pub fn addBuiltinList(snapshot: *Snapshot, action: []const u8, value: []const u8) void {
    removeBuiltin(snapshot, action);
    var rest = std.mem.trim(u8, value, " \t");
    if (rest.len == 0) return;
    if (rest[0] != '[') {
        addBuiltinNoRemove(snapshot, action, unquote(rest));
        return;
    }
    if (rest.len < 2 or rest[rest.len - 1] != ']') return;
    rest = rest[1 .. rest.len - 1];
    var parts = std.mem.splitScalar(u8, rest, ',');
    while (parts.next()) |part| addBuiltinNoRemove(snapshot, action, unquote(std.mem.trim(u8, part, " \t")));
}

fn addBuiltinNoRemove(snapshot: *Snapshot, action: []const u8, chord: []const u8) void {
    var verb_buf: [280]u8 = undefined;
    const verb = std.fmt.bufPrint(&verb_buf, "builtin:{s}", .{action}) catch return;
    addBinding(snapshot, chord, verb);
}

pub fn addBinding(snapshot: *Snapshot, chord: []const u8, verb: []const u8) void {
    if (snapshot.binding_count == max_bindings) return;
    const parsed = parseChord(chord) orelse {
        // Empty chords are the unbind/no-op sentinel (e.g. `action = []`),
        // not an unrecognized key name; only warn on a non-empty chord.
        if (chord.len != 0) std.log.scoped(.aqueous).warn("ignoring keybind \"{s}\": unrecognized key name", .{chord});
        return;
    };
    var binding: Binding = .{ .modifiers = parsed.modifiers, .keysym = parsed.keysym, .wheel = parsed.wheel };
    // Wheel events have no release with which to end this hold action.
    if (parsed.wheel != null and std.mem.eql(u8, verb, "builtin:untrap_pointer")) return;
    if (!binding.verb.set(verb)) return;
    // Last declaration wins, matching the C# registrar.
    var i: usize = 0;
    while (i < snapshot.binding_count) : (i += 1) {
        if (snapshot.bindings[i].modifiers == parsed.modifiers and snapshot.bindings[i].keysym == parsed.keysym and snapshot.bindings[i].wheel == parsed.wheel) {
            snapshot.bindings[i] = binding;
            return;
        }
    }
    snapshot.bindings[snapshot.binding_count] = binding;
    snapshot.binding_count += 1;
}

pub fn addGesture(snapshot: *Snapshot, kind: GestureKind, direction: GestureDirection, fingers: u8, verb: []const u8) void {
    var i: usize = 0;
    while (i < snapshot.gestures_count) : (i += 1) {
        if (snapshot.gestures[i].direction == direction and snapshot.gestures[i].fingers == fingers and snapshot.gestures[i].kind == kind) {
            if (verb.len == 0) {
                // Unbind: drop the gesture so it reaches clients again.
                snapshot.gestures_count -= 1;
                snapshot.gestures[i] = snapshot.gestures[snapshot.gestures_count];
            } else {
                var gesture: GestureBinding = .{ .direction = direction, .kind = kind, .fingers = fingers };
                if (!gesture.verb.set(verb)) return;
                snapshot.gestures[i] = gesture;
            }
            return;
        }
    }
    if (verb.len == 0) return;
    var gesture: GestureBinding = .{ .direction = direction, .kind = kind, .fingers = fingers };
    if (!gesture.verb.set(verb)) return;
    if (snapshot.gestures_count == max_gestures) return;
    snapshot.gestures[snapshot.gestures_count] = gesture;
    snapshot.gestures_count += 1;
}

fn removeBuiltin(snapshot: *Snapshot, action: []const u8) void {
    var buf: [280]u8 = undefined;
    const verb = std.fmt.bufPrint(&buf, "builtin:{s}", .{action}) catch return;
    var write: usize = 0;
    for (snapshot.bindings[0..snapshot.binding_count]) |binding| {
        if (std.mem.eql(u8, binding.verb.slice(), verb)) continue;
        snapshot.bindings[write] = binding;
        write += 1;
    }
    snapshot.binding_count = @intCast(write);
}

pub const Chord = struct { modifiers: u32, keysym: u32 = 0, wheel: ?WheelDirection = null };
pub fn parseChord(text: []const u8) ?Chord {
    return parseChordWithPrimary(text, primaryMask());
}

fn parseChordWithPrimary(text: []const u8, primary_modifier: u32) ?Chord {
    var modifiers: u32 = 0;
    var keysym: ?u32 = null;
    var wheel: ?WheelDirection = null;
    var parts = std.mem.splitScalar(u8, text, '+');
    while (parts.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t");
        if (std.ascii.eqlIgnoreCase(token, "super") or std.ascii.eqlIgnoreCase(token, "mod4") or std.ascii.eqlIgnoreCase(token, "logo") or std.ascii.eqlIgnoreCase(token, "win")) modifiers |= primary_modifier else if (std.ascii.eqlIgnoreCase(token, "meta")) modifiers |= 64 else if (std.ascii.eqlIgnoreCase(token, "ctrl") or std.ascii.eqlIgnoreCase(token, "control")) modifiers |= 4 else if (std.ascii.eqlIgnoreCase(token, "alt") or std.ascii.eqlIgnoreCase(token, "mod1")) modifiers |= if (primary_modifier == 8) @as(u32, 8) else 8 else if (std.ascii.eqlIgnoreCase(token, "shift")) modifiers |= 1 else {
            if (keysym != null or wheel != null) return null;
            wheel = WheelDirection.parse(token);
            if (wheel == null) keysym = resolveKeysym(token) orelse return null;
        }
    }
    if (keysym == null and wheel == null) return null;
    return .{ .modifiers = modifiers, .keysym = keysym orelse 0, .wheel = wheel };
}

fn primaryMask() u32 {
    if (@import("builtin").is_test) return 64;
    const value = std.c.getenv("AQUEOUS_MOD") orelse return 64;
    return if (std.ascii.eqlIgnoreCase(std.mem.span(value), "alt")) 8 else 64;
}

/// Canonical XKB keysym names derived at comptime from zig-xkbcommon's
/// generated table, so every keysym (including all XF86 keys) is bindable
/// without a hand-maintained list. Pure data: no libxkbcommon calls, keeping
/// this parser shareable with the settings helper.
const canonical = struct {
    const Entry = struct { name: []const u8, lower: []const u8, value: u32 };

    // The keysym module also declares a small C-API helper surface. Touching
    // those decls at comptime emits debug-info references that would force
    // linking libxkbcommon, so skip them by name; every other decl is a keysym
    // constant. This is the stable xkbcommon keysym API, not keysym data.
    const api_helpers = .{ "Flags", "getName", "fromName", "toUTF8", "toUTF32", "fromUTF32", "toUpper", "toLower" };

    fn isKeysymDecl(comptime name: []const u8) bool {
        for (api_helpers) |helper| {
            if (std.mem.eql(u8, name, helper)) return false;
        }
        return @TypeOf(@field(Keysym, name)) == Keysym;
    }

    fn lowerName(comptime name: []const u8) [name.len]u8 {
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
        return buf;
    }

    const entries = blk: {
        @setEvalBranchQuota(1_000_000);
        const decls = std.meta.declarations(Keysym);
        var count: usize = 0;
        for (decls) |name| {
            if (isKeysymDecl(name)) count += 1;
        }
        var result: [count]Entry = undefined;
        var i: usize = 0;
        for (decls) |name| {
            if (!isKeysymDecl(name)) continue;
            const lower = lowerName(name);
            result[i] = .{ .name = name, .lower = &lower, .value = @backingInt(@field(Keysym, name)) };
            i += 1;
        }
        break :blk result;
    };

    const sorted = blk: {
        @setEvalBranchQuota(10_000_000);
        var arr = entries;
        std.mem.sort(Entry, &arr, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.order(u8, a.lower, b.lower) == .lt;
            }
        }.less);
        break :blk arr;
    };

    const exact = std.StaticStringMap(u32).initComptime(blk: {
        @setEvalBranchQuota(100_000);
        var kvs: [entries.len]struct { []const u8, u32 } = undefined;
        for (entries, 0..) |e, i| kvs[i] = .{ e.name, e.value };
        break :blk kvs;
    });

    // Case-insensitive lookup is only safe where the lowercased name is
    // unique; colliding pairs (a/A, Greek_alpha/Greek_ALPHA, ...) require
    // exact case instead of silently picking one.
    const fuzzy = std.StaticStringMap(u32).initComptime(blk: {
        @setEvalBranchQuota(100_000);
        var kvs: [entries.len]struct { []const u8, u32 } = undefined;
        var count: usize = 0;
        for (sorted, 0..) |e, i| {
            if (i > 0 and std.mem.eql(u8, sorted[i - 1].lower, e.lower)) continue;
            if (i + 1 < sorted.len and std.mem.eql(u8, sorted[i + 1].lower, e.lower)) continue;
            kvs[count] = .{ e.lower, e.value };
            count += 1;
        }
        break :blk kvs[0..count].*;
    });
};

fn resolveKeysym(token: []const u8) ?u32 {
    // Historical aliases and spellings kept for configuration compatibility.
    const aliases = .{
        .{ "return", 0xff0d },                  .{ "enter", 0xff0d },                     .{ "space", 0x20 },                      .{ "tab", 0xff09 },
        .{ "escape", 0xff1b },                  .{ "esc", 0xff1b },                       .{ "backspace", 0xff08 },                .{ "delete", 0xffff },
        .{ "capslock", 0xffe5 },                .{ "caps_lock", 0xffe5 },                 .{ "caps", 0xffe5 },                     .{ "print", 0xff61 },
        .{ "printscreen", 0xff61 },             .{ "left", 0xff51 },                      .{ "up", 0xff52 },                       .{ "right", 0xff53 },
        .{ "down", 0xff54 },                    .{ "home", 0xff50 },                      .{ "end", 0xff57 },                      .{ "pageup", 0xff55 },
        .{ "pagedown", 0xff56 },                .{ "comma", 0x2c },                       .{ "period", 0x2e },                     .{ "semicolon", 0x3b },
        .{ "slash", 0x2f },                     .{ "minus", 0x2d },                       .{ "equal", 0x3d },                      .{ "plus", 0x2b },
        .{ "bracketleft", 0x5b },               .{ "bracketright", 0x5d },                .{ "grave", 0x60 },                      .{ "apostrophe", 0x27 },
        .{ "backslash", 0x5c },                 .{ "xf86audioraisevolume", 0x1008ff13 },  .{ "xf86audiolowervolume", 0x1008ff11 }, .{ "xf86audiomute", 0x1008ff12 },
        .{ "xf86audiomicmute", 0x1008ffb2 },    .{ "xf86audioplay", 0x1008ff14 },         .{ "xf86audiopause", 0x1008ff31 },       .{ "xf86audiostop", 0x1008ff15 },
        .{ "xf86audionext", 0x1008ff17 },       .{ "xf86audioprev", 0x1008ff16 },         .{ "xf86monbrightnessup", 0x1008ff02 },  .{ "xf86monbrightnessdown", 0x1008ff03 },
        .{ "xf86kbdbrightnessup", 0x1008ff05 }, .{ "xf86kbdbrightnessdown", 0x1008ff06 }, .{ "xf86display", 0x1008ff59 },          .{ "xf86search", 0x1008ff1b },
        .{ "xf86launch1", 0x1008ff41 },
    };
    inline for (aliases) |entry| if (std.ascii.eqlIgnoreCase(token, entry[0])) return entry[1];
    if (token.len == 1 and token[0] >= 0x20 and token[0] <= 0x7e) return std.ascii.toLower(token[0]);
    if (canonical.exact.get(token)) |value| return value;
    var lower_buf: [64]u8 = undefined;
    if (token.len > lower_buf.len) return null;
    return canonical.fuzzy.get(std.ascii.lowerString(&lower_buf, token));
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) return value[1 .. value.len - 1];
    return value;
}

test "key chord parsing supports modifiers named and media keys" {
    try std.testing.expectEqual(Chord{ .modifiers = 65, .keysym = 'h' }, parseChord("Super+Shift+H").?);
    try std.testing.expectEqual(Chord{ .modifiers = 65, .keysym = '2' }, parseChord("Super+Shift+2").?);
    try std.testing.expectEqual(@as(u32, 0x1008ff13), parseChord("XF86AudioRaiseVolume").?.keysym);
    try std.testing.expectEqual(@as(u32, 0xff61), parseChord("Print").?.keysym);
    try std.testing.expectEqual(parseChord("Print").?, parseChord("PrintScreen").?);
    try std.testing.expectEqual(@as(u32, 0xffe5), parseChord("CapsLock").?.keysym);
    try std.testing.expectEqual(parseChord("CapsLock").?, parseChord("Caps_Lock").?);
    try std.testing.expectEqual(parseChord("CapsLock").?, parseChord("Caps").?);
    try std.testing.expectEqual(@as(u32, 0x1008127a), parseChord("XF86SelectiveScreenshot").?.keysym);
    try std.testing.expectEqual(parseChord("XF86SelectiveScreenshot").?, parseChord("xf86selectivescreenshot").?);
    try std.testing.expectEqual(Chord{ .modifiers = 64, .keysym = 0x1008127a }, parseChord("Super+XF86SelectiveScreenshot").?);
    try std.testing.expect(parseChord("Super+Shift") == null);
}

test "key chord parsing accepts canonical keysym names beyond the alias table" {
    try std.testing.expectEqual(@as(u32, 0x1008ffa9), parseChord("XF86TouchpadToggle").?.keysym);
    try std.testing.expectEqual(@as(u32, 0x1008ff2f), parseChord("XF86Sleep").?.keysym);
    try std.testing.expectEqual(@as(u32, 0xffdb), parseChord("F30").?.keysym);
    try std.testing.expectEqual(@as(u32, 0xff55), parseChord("PageUp").?.keysym);
    try std.testing.expectEqual(@as(u32, 0xff56), parseChord("pagedown").?.keysym);
    // Case-distinct canonical pairs need exact case; the lowercase form is
    // ambiguous and must not silently pick one of them.
    try std.testing.expectEqual(@as(u32, 0x07e1), parseChord("Greek_alpha").?.keysym);
    try std.testing.expectEqual(@as(u32, 0x07c1), parseChord("Greek_ALPHA").?.keysym);
    try std.testing.expect(parseChord("greek_alpha") == null);
    // Single characters keep their historical lowercase mapping.
    try std.testing.expectEqual(@as(u32, 'h'), parseChord("Super+Shift+H").?.keysym);
    try std.testing.expect(parseChord("XF86NotAKey") == null);
}

test "addBinding drops unrecognized chords without creating a binding" {
    var snapshot: Snapshot = .{};
    addBinding(&snapshot, "XF86NotAKey", "builtin:close_focused");
    try std.testing.expectEqual(@as(u16, 0), snapshot.binding_count);
    addBinding(&snapshot, "XF86SelectiveScreenshot", "builtin:screenshot");
    try std.testing.expectEqual(@as(u16, 1), snapshot.binding_count);
    try std.testing.expectEqualStrings("builtin:screenshot", snapshot.find(0x1008127a, 0).?);
}

test "workspace cycle defaults support both modifiers and explicit replacement or unbinding" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    for ([_][]const u8{ "Super+Tab", "Alt+Tab", "Super+Shift+Tab", "Alt+Shift+Tab" }, 0..) |text, index| {
        const chord = parseChord(text).?;
        try std.testing.expectEqualStrings(if (index < 2) "builtin:cycle_focus" else "builtin:cycle_focus_reverse", snapshot.find(chord.keysym, chord.modifiers).?);
    }
    addBuiltinList(&snapshot, "cycle_focus", "\"Super+Tab\"");
    const alt = parseChord("Alt+Tab").?;
    try std.testing.expect(snapshot.find(alt.keysym, alt.modifiers) == null);
    addBuiltinList(&snapshot, "cycle_focus", "[]");
    const super = parseChord("Super+Tab").?;
    try std.testing.expect(snapshot.find(super.keysym, super.modifiers) == null);
    const reverse = parseChord("Alt+Shift+Tab").?;
    try std.testing.expectEqualStrings("builtin:cycle_focus_reverse", snapshot.find(reverse.keysym, reverse.modifiers).?);
}

test "escape verbs stay reachable under keyboard seizure" {
    try std.testing.expect(isEscapeVerb("builtin:cycle_focus"));
    try std.testing.expect(isEscapeVerb("builtin:cycle_focus_reverse"));
    try std.testing.expect(isEscapeVerb("builtin:untrap_pointer"));
    try std.testing.expect(isEscapeVerb("builtin:window_switcher_next"));
    try std.testing.expect(isEscapeVerb("builtin:window_switcher_previous"));
    try std.testing.expect(isEscapeVerb("builtin:window_switcher_dismiss"));
    try std.testing.expect(isEscapeVerb("builtin:toggle_pinboard"));
    try std.testing.expect(!isEscapeVerb("builtin:pin_focused_window"));
    try std.testing.expect(!isEscapeVerb("builtin:focus_workspace_1"));
    try std.testing.expect(!isEscapeVerb("builtin:toggle_fullscreen"));
    try std.testing.expect(!isEscapeVerb("builtin:toggle_overview"));
    try std.testing.expect(!isEscapeVerb("builtin:close_focused"));
    try std.testing.expect(!isEscapeVerb("builtin:move_to_workspace_1"));
    try std.testing.expect(!isEscapeVerb("spawn:terminal"));
    try std.testing.expect(!isEscapeVerb(""));
}

test "default escape chords bind escape verbs" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    for ([_][]const u8{ "Alt+Tab", "Alt+Shift+Tab", "Super+Tab", "Super+Shift+Tab", "Super+grave", "Super+F1" }) |text| {
        const chord = parseChord(text).?;
        const verb = snapshot.find(chord.keysym, chord.modifiers).?;
        try std.testing.expect(isEscapeVerb(verb));
    }
}

test "pinboard defaults use F1 chords and leave workspace brackets intact" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    const toggle = parseChord("Super+F1").?;
    const pin = parseChord("Super+Shift+F1").?;
    try std.testing.expectEqualStrings("builtin:toggle_pinboard", snapshot.find(toggle.keysym, toggle.modifiers).?);
    try std.testing.expectEqualStrings("builtin:pin_focused_window", snapshot.find(pin.keysym, pin.modifiers).?);
    const up = parseChord("Super+Bracketleft").?;
    const down = parseChord("Super+Bracketright").?;
    try std.testing.expectEqualStrings("builtin:focus_workspace_up", snapshot.find(up.keysym, up.modifiers).?);
    try std.testing.expectEqualStrings("builtin:focus_workspace_down", snapshot.find(down.keysym, down.modifiers).?);
}

test "shipped defaults bind touchpad workspace and menu gestures" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    try std.testing.expect(snapshot.hasGesture(.swipe, 3));
    try std.testing.expect(snapshot.hasGesture(.pinch, 4));
    try std.testing.expectEqualStrings("builtin:focus_workspace_down", snapshot.findGesture(.swipe, .left, 3).?);
    try std.testing.expectEqualStrings("builtin:focus_workspace_up", snapshot.findGesture(.swipe, .right, 3).?);
    try std.testing.expectEqualStrings("builtin:toggle_start_menu", snapshot.findGesture(.pinch, .in, 4).?);
}

test "empty gesture verb unbinds a default so clients receive it again" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    addGesture(&snapshot, .swipe, .left, 3, "");
    try std.testing.expect(snapshot.findGesture(.swipe, .left, 3) == null);
    try std.testing.expectEqualStrings("builtin:focus_workspace_up", snapshot.findGesture(.swipe, .right, 3).?);
    addGesture(&snapshot, .swipe, .right, 3, "");
    try std.testing.expect(!snapshot.hasGesture(.swipe, 3));
    addGesture(&snapshot, .pinch, .in, 4, "");
    try std.testing.expect(!snapshot.hasGesture(.pinch, 4));
    // Unbinding an absent gesture is a no-op.
    addGesture(&snapshot, .swipe, .up, 4, "");
    try std.testing.expectEqual(@as(u8, 0), snapshot.gestures_count);
}

test "gesture bindings can be captured, resolved, and replaced" {
    var snapshot: Snapshot = .{};
    addGesture(&snapshot, .swipe, .left, 3, "builtin:focus_workspace_down");

    try std.testing.expect(snapshot.hasGesture(.swipe, 3));
    try std.testing.expect(!snapshot.hasGesture(.pinch, 3));
    try std.testing.expectEqualStrings("builtin:focus_workspace_down", snapshot.findGesture(.swipe, .left, 3).?);
    try std.testing.expect(snapshot.findGesture(.swipe, .right, 3) == null);

    addGesture(&snapshot, .swipe, .left, 3, "builtin:focus_workspace_up");
    try std.testing.expectEqual(@as(u8, 1), snapshot.gestures_count);
    try std.testing.expectEqualStrings("builtin:focus_workspace_up", snapshot.findGesture(.swipe, .left, 3).?);
}

test "shipped defaults keep scrolling output navigation and pointer actions reachable" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);

    const scroll_left = parseChord("Super+Left").?;
    const scroll_right = parseChord("Super+Right").?;
    const scroll_left_legacy = parseChord("Super+Comma").?;
    const scroll_right_legacy = parseChord("Super+Period").?;
    const scroll_up = parseChord("Super+Up").?;
    const scroll_down = parseChord("Super+Down").?;
    const output_left = parseChord("Super+Ctrl+Comma").?;
    const output_right = parseChord("Super+Ctrl+Period").?;
    const previous_workspace = parseChord("Super+BackSpace").?;
    const untrap_pointer = parseChord("Super+grave").?;
    const scrolling_full_width = parseChord("Super+Shift+Z").?;
    const screenshot = parseChord("Print").?;
    const overview = parseChord("Super+W").?;
    const consume_window = parseChord("Super+Ctrl+J").?;
    const expel_window = parseChord("Super+Ctrl+K").?;
    const move_window_left = parseChord("Super+Shift+Left").?;
    const move_window_right = parseChord("Super+Shift+Right").?;
    const rotate_output = parseChord("Super+Ctrl+R").?;

    try std.testing.expectEqualStrings("builtin:scroll_viewport_left_arrow", snapshot.find(scroll_left.keysym, scroll_left.modifiers).?);
    try std.testing.expectEqualStrings("builtin:scroll_viewport_right_arrow", snapshot.find(scroll_right.keysym, scroll_right.modifiers).?);
    try std.testing.expectEqualStrings("builtin:scroll_viewport_left", snapshot.find(scroll_left_legacy.keysym, scroll_left_legacy.modifiers).?);
    try std.testing.expectEqualStrings("builtin:scroll_viewport_right", snapshot.find(scroll_right_legacy.keysym, scroll_right_legacy.modifiers).?);
    try std.testing.expectEqualStrings("builtin:scroll_viewport_up", snapshot.find(scroll_up.keysym, scroll_up.modifiers).?);
    try std.testing.expectEqualStrings("builtin:scroll_viewport_down", snapshot.find(scroll_down.keysym, scroll_down.modifiers).?);
    try std.testing.expectEqualStrings("builtin:focus_output_left", snapshot.find(output_left.keysym, output_left.modifiers).?);
    try std.testing.expectEqualStrings("builtin:focus_output_right", snapshot.find(output_right.keysym, output_right.modifiers).?);
    try std.testing.expectEqualStrings("builtin:focus_previous_workspace", snapshot.find(previous_workspace.keysym, previous_workspace.modifiers).?);
    try std.testing.expectEqualStrings("builtin:untrap_pointer", snapshot.find(untrap_pointer.keysym, untrap_pointer.modifiers).?);
    try std.testing.expectEqualStrings("builtin:toggle_scrolling_full_width", snapshot.find(scrolling_full_width.keysym, scrolling_full_width.modifiers).?);
    try std.testing.expectEqualStrings("builtin:consume_window_into_column", snapshot.find(consume_window.keysym, consume_window.modifiers).?);
    try std.testing.expectEqualStrings("builtin:expel_window_from_column", snapshot.find(expel_window.keysym, expel_window.modifiers).?);
    try std.testing.expectEqualStrings("builtin:move_window_left", snapshot.find(move_window_left.keysym, move_window_left.modifiers).?);
    try std.testing.expectEqualStrings("builtin:move_window_right", snapshot.find(move_window_right.keysym, move_window_right.modifiers).?);
    try std.testing.expectEqualStrings("builtin:rotate_output_clockwise", snapshot.find(rotate_output.keysym, rotate_output.modifiers).?);
    try std.testing.expectEqualStrings("builtin:screenshot", snapshot.find(screenshot.keysym, screenshot.modifiers).?);
    try std.testing.expectEqualStrings("builtin:toggle_overview", snapshot.find(overview.keysym, overview.modifiers).?);
    try std.testing.expectEqualStrings(default_screenshot_command, snapshot.screenshot.slice());
}

test "output rotation binding remains overridable" {
    var snapshot: Snapshot = .{};
    initDefaults(&snapshot);
    addBuiltin(&snapshot, "rotate_output_clockwise", "Super+Alt+R");

    const original = parseChord("Super+Ctrl+R").?;
    const replacement = parseChord("Super+Alt+R").?;
    try std.testing.expect(snapshot.find(original.keysym, original.modifiers) == null);
    try std.testing.expectEqualStrings(
        "builtin:rotate_output_clockwise",
        snapshot.find(replacement.keysym, replacement.modifiers).?,
    );
}

test "wheel chords are distinct from keyboard keys and accept all four directions" {
    inline for (.{ .{ "WheelUp", WheelDirection.up }, .{ "WheelDown", WheelDirection.down }, .{ "WheelLeft", WheelDirection.left }, .{ "WheelRight", WheelDirection.right } }) |entry| {
        const chord = parseChord("Ctrl+Shift+" ++ entry[0]).?;
        try std.testing.expectEqual(Chord{ .modifiers = 5, .wheel = entry[1] }, chord);
    }
    try std.testing.expectEqual(parseChord("Super+WheelUp").?, parseChord("super+wheelup").?);
    try std.testing.expect(parseChord("Super+WheelUp+A") == null);
    try std.testing.expect(parseChord("Super+A+WheelUp") == null);
    try std.testing.expect(parseChord("WheelUp+WheelDown") == null);
    try std.testing.expect(parseChord("Wheel") == null);
    try std.testing.expectEqual(@as(u32, 8), parseChordWithPrimary("Super+WheelUp", 8).?.modifiers);
    try std.testing.expectEqual(@as(u32, 72), parseChordWithPrimary("Alt+Meta+WheelUp", 8).?.modifiers);
    try std.testing.expectEqual(@as(u32, 72), parseChordWithPrimary("Alt+Meta+WheelUp", 64).?.modifiers);

    var snapshot: Snapshot = .{};
    addBinding(&snapshot, "Ctrl+WheelUp", "spawn:example");
    try std.testing.expect(snapshot.find(0, 4) == null);
    try std.testing.expect(snapshot.find(0xff52, 4) == null);
    try std.testing.expectEqualStrings("spawn:example", snapshot.findWheel(.up, 4).?);
    try std.testing.expect(snapshot.findWheel(.up, 5) == null);
    try std.testing.expect(snapshot.findWheel(.down, 4) == null);
    addBinding(&snapshot, "Ctrl+WheelUp", "builtin:focus_workspace_up");
    try std.testing.expectEqual(@as(u16, 1), snapshot.binding_count);
    try std.testing.expectEqualStrings("builtin:focus_workspace_up", snapshot.findWheel(.up, 4).?);
    addBinding(&snapshot, "Ctrl+WheelDown", "builtin:untrap_pointer");
    try std.testing.expect(snapshot.findWheel(.down, 4) == null);
}
