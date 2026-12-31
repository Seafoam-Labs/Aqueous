// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const InputManager = @This();

const build_options = @import("build_options");
const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const aqueous = @import("wayland").server.aqueous;

const server = &@import("main.zig").server;
const util = @import("util.zig");

const InputDevice = @import("InputDevice.zig");
const InputRelay = @import("InputRelay.zig");
const Keyboard = @import("Keyboard.zig");
const PointerConstraint = @import("PointerConstraint.zig");
const Seat = @import("Seat.zig");
const TextInput = @import("TextInput.zig");
const CursorConfig = @import("cursor_config.zig");
const XwaylandKeyboardGrab = @import("XwaylandKeyboardGrab.zig");

const default_seat_name = "default";

const log = std.log.scoped(.input);

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const CursorConfigStatus = enum {
    success,
    invalid_theme,
    invalid_size,
    load_failed,
    environment_failed,
};

global: *wl.Global,
objects: wl.list.Head(aqueous.InputManagerV1, null),

new_input: wl.Listener(*wlr.InputDevice) = .init(handleNewInput),

idle_notifier: *wlr.IdleNotifierV1,
relative_pointer_manager: *wlr.RelativePointerManagerV1,
pointer_gestures: *wlr.PointerGesturesV1,
virtual_pointer_manager: *wlr.VirtualPointerManagerV1,
virtual_keyboard_manager: *wlr.VirtualKeyboardManagerV1,
pointer_constraints: *wlr.PointerConstraintsV1,
pointer_warp: @import("PointerWarpManager.zig"),
input_method_manager: *wlr.InputMethodManagerV2,
text_input_manager: *wlr.TextInputManagerV3,
tablet_manager: *wlr.TabletManagerV2,
xwayland_keyboard_grabs: XwaylandKeyboardGrab.Manager,

devices: wl.list.Head(InputDevice, .link),
seats: wl.list.Head(Seat, .link),

cursor_config: CursorConfig.Config,
/// Invert cursor sprite RGB while preserving alpha (assistive setting).
cursor_invert: bool = false,
tablet_tools: wl.list.Head(@import("TabletTool.zig"), .link),

new_virtual_pointer: wl.Listener(*wlr.VirtualPointerManagerV1.event.NewPointer) = .init(handleNewVirtualPointer),
new_virtual_keyboard: wl.Listener(*wlr.VirtualKeyboardV1) = .init(handleNewVirtualKeyboard),
new_constraint: wl.Listener(*wlr.PointerConstraintV1) = .init(handleNewConstraint),
new_input_method: wl.Listener(*wlr.InputMethodV2) = .init(handleNewInputMethod),
new_text_input: wl.Listener(*wlr.TextInputV3) = .init(handleNewTextInput),

pub fn init(input_manager: *InputManager) !void {
    const cursor_resolution = CursorConfig.fromProcessEnvironment();
    if (cursor_resolution.invalid_theme) {
        log.warn("invalid XCURSOR_THEME; using '{s}'", .{CursorConfig.default_theme});
    }
    if (cursor_resolution.invalid_size) {
        log.warn("invalid XCURSOR_SIZE; using {d}", .{CursorConfig.default_size});
    }
    input_manager.* = .{
        .global = try wl.Global.create(server.wl_server, aqueous.InputManagerV1, 2, *InputManager, input_manager, bind),
        // These are automatically freed when the display is destroyed
        .idle_notifier = try wlr.IdleNotifierV1.create(server.wl_server),
        .relative_pointer_manager = try wlr.RelativePointerManagerV1.create(server.wl_server),
        .pointer_gestures = try wlr.PointerGesturesV1.create(server.wl_server),
        .virtual_pointer_manager = try wlr.VirtualPointerManagerV1.create(server.wl_server),
        .virtual_keyboard_manager = try wlr.VirtualKeyboardManagerV1.create(server.wl_server),
        .pointer_constraints = try wlr.PointerConstraintsV1.create(server.wl_server),
        .pointer_warp = undefined,
        .input_method_manager = try wlr.InputMethodManagerV2.create(server.wl_server),
        .text_input_manager = try wlr.TextInputManagerV3.create(server.wl_server),
        .tablet_manager = try wlr.TabletManagerV2.create(server.wl_server),
        .xwayland_keyboard_grabs = undefined,

        .objects = undefined,
        .devices = undefined,
        .seats = undefined,
        .cursor_config = cursor_resolution.config,
        .tablet_tools = undefined,
    };
    input_manager.objects.init();
    input_manager.devices.init();
    input_manager.tablet_tools.init();
    input_manager.seats.init();

    try input_manager.pointer_warp.init();
    try Seat.create(default_seat_name);

    log.info("cursor theme={s} size={d}", .{
        input_manager.cursor_config.theme(),
        input_manager.cursor_config.size,
    });

    if (build_options.xwayland) {
        try input_manager.xwayland_keyboard_grabs.init();
    }

    server.backend.events.new_input.add(&input_manager.new_input);
    input_manager.virtual_pointer_manager.events.new_virtual_pointer.add(&input_manager.new_virtual_pointer);
    input_manager.virtual_keyboard_manager.events.new_virtual_keyboard.add(&input_manager.new_virtual_keyboard);
    input_manager.pointer_constraints.events.new_constraint.add(&input_manager.new_constraint);
    input_manager.input_method_manager.events.new_input_method.add(&input_manager.new_input_method);
    input_manager.text_input_manager.events.new_text_input.add(&input_manager.new_text_input);
}

/// Apply cursor color inversion to all seats and tablet tools.
pub fn setCursorInvert(input_manager: *InputManager, invert: bool) void {
    input_manager.cursor_invert = invert;
    var seats = input_manager.seats.iterator(.forward);
    while (seats.next()) |seat| seat.cursor.setColorInverted(invert);
    var tools = input_manager.tablet_tools.iterator(.forward);
    while (tools.next()) |tool| tool.setColorInverted(invert);
}

/// Apply a validated cursor theme to all seats and publish the new values to
/// children launched by the compositor. Updating another process's environment
/// is impossible, so callers must use this explicit live-control path.
pub fn setCursorConfig(input_manager: *InputManager, theme: []const u8, size: u32) CursorConfigStatus {
    const replacement = CursorConfig.Config.init(theme, size) catch |err| return switch (err) {
        error.InvalidTheme => .invalid_theme,
        error.InvalidSize => .invalid_size,
    };

    var seats = input_manager.seats.iterator(.forward);
    while (seats.next()) |seat| {
        seat.cursor.setTheme(replacement.themeZ().ptr, replacement.size) catch |err| {
            log.warn("unable to load cursor theme '{s}' at size {d}: {s}", .{
                replacement.theme(),
                replacement.size,
                @errorName(err),
            });
            return .load_failed;
        };
    }

    input_manager.cursor_config = replacement;

    // Publish the new theme/size to X11 clients through the Xwayland settings
    // worker (Xcursor.* resources + Gtk/CursorTheme* XSettings). The worker's
    // timer resends promptly because the request changed.
    if (build_options.xwayland) server.xwayland_dpi.refresh();

    var size_buffer: [16]u8 = undefined;
    const size_z = std.mem.printSentinel(&size_buffer, "{d}", .{replacement.size}, 0) catch unreachable;
    if (setenv("XCURSOR_THEME", replacement.themeZ().ptr, 1) != 0 or
        setenv("XCURSOR_SIZE", size_z.ptr, 1) != 0)
    {
        log.err("cursor changed, but its environment could not be updated", .{});
        return .environment_failed;
    }

    log.info("cursor theme changed to {s} at size {d}", .{ replacement.theme(), replacement.size });
    return .success;
}

pub fn deinit(input_manager: *InputManager) void {
    if (comptime build_options.toplevel_drag_testing) @import("ToplevelDragTest.zig").finish();
    if (comptime build_options.tablet_testing) @import("TabletTest.zig").finish();
    input_manager.pointer_warp.deinit();
    input_manager.global.destroy();

    if (build_options.xwayland) {
        input_manager.xwayland_keyboard_grabs.deinit();
    }

    // This function must be called after the backend has been destroyed
    assert(input_manager.objects.empty());
    assert(input_manager.devices.empty());

    input_manager.new_virtual_pointer.link.remove();
    input_manager.new_virtual_keyboard.link.remove();
    input_manager.new_constraint.link.remove();
    input_manager.new_input_method.link.remove();
    input_manager.new_text_input.link.remove();

    while (input_manager.seats.first()) |seat| {
        seat.destroy();
    }
}

fn bind(client: *wl.Client, im: *InputManager, version: u32, id: u32) void {
    const im_v1 = aqueous.InputManagerV1.create(client, version, id) catch {
        client.postNoMemory();
        log.err("out of memory", .{});
        return;
    };
    im_v1.setHandler(*InputManager, handleRequest, handleDestroy, im);
    im.objects.append(im_v1);
    {
        var it = im.devices.iterator(.forward);
        while (it.next()) |device| {
            if (!device.virtual) {
                device.createObject(im_v1);
            }
        }
    }
}

fn handleRequestInert(
    im_v1: *aqueous.InputManagerV1,
    request: aqueous.InputManagerV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) im_v1.destroy();
}

fn handleDestroy(im_v1: *aqueous.InputManagerV1, _: *InputManager) void {
    im_v1.getLink().remove();
}

fn handleRequest(
    im_v1: *aqueous.InputManagerV1,
    request: aqueous.InputManagerV1.Request,
    im: *InputManager,
) void {
    switch (request) {
        .stop => {
            im_v1.getLink().remove();
            im_v1.sendFinished();
            im_v1.setHandler(?*anyopaque, handleRequestInert, null, null);
        },
        .destroy => {
            im_v1.postError(.invalid_destroy, "destroy before finished event sent");
        },
        .create_seat => |args| {
            var it = im.seats.iterator(.forward);
            while (it.next()) |seat| {
                if (mem.orderZ(u8, args.name, seat.wlr_seat.name) == .eq) {
                    break;
                }
            } else {
                Seat.create(args.name) catch |err| switch (err) {
                    error.OutOfMemory => {
                        im_v1.getClient().postNoMemory();
                        log.err("out of memory", .{});
                        return;
                    },
                    error.InvalidTheme => {
                        log.err("unable to create seat because the fallback cursor theme is invalid", .{});
                        return;
                    },
                };
            }
        },
        .destroy_seat => |args| {
            var it = im.seats.iterator(.forward);
            _ = it.next(); // skip default seat
            while (it.next()) |seat| {
                if (mem.orderZ(u8, args.name, seat.wlr_seat.name) == .eq) {
                    seat.destroying = true;
                    server.wm.dirtyWindowing();
                    break;
                }
            }
        },
    }
}

pub fn defaultSeat(input_manager: *InputManager) *Seat {
    return input_manager.seats.first().?;
}

pub fn processEvents(input_manager: *InputManager) void {
    assert(server.wm.state == .idle);

    var it = input_manager.seats.iterator(.forward);
    while (it.next()) |seat| {
        seat.processEvents();
    }
}

fn handleNewInput(listener: *wl.Listener(*wlr.InputDevice), wlr_device: *wlr.InputDevice) void {
    const input_manager: *InputManager = @fieldParentPtr("new_input", listener);

    input_manager.defaultSeat().attachNewDevice(wlr_device, false, null);
}

/// Resolve a backend-provided output suggestion to a live, policy-exposed
/// Aqueous output. Destroyed, mirrored, and unmanaged outputs are ignored.
fn resolveSuggestedOutput(suggested: ?*wlr.Output) ?*wlr.Output {
    const target = suggested orelse return null;
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const live = output.wlr_output orelse continue;
        if (live != target) continue;
        if (!output.policyExposed()) return null;
        return live;
    }
    return null;
}

fn handleNewVirtualPointer(
    listener: *wl.Listener(*wlr.VirtualPointerManagerV1.event.NewPointer),
    event: *wlr.VirtualPointerManagerV1.event.NewPointer,
) void {
    const input_manager: *InputManager = @fieldParentPtr("new_virtual_pointer", listener);

    // TODO Support multiple seats and don't ignore
    if (event.suggested_seat != null) {
        log.debug("Ignoring seat suggestion from virtual pointer", .{});
    }
    const suggested_output = resolveSuggestedOutput(event.suggested_output);
    if (event.suggested_output != null and suggested_output == null) {
        log.debug("Ignoring unavailable output suggestion from virtual pointer", .{});
    }

    input_manager.defaultSeat().attachNewDevice(&event.new_pointer.pointer.base, true, suggested_output);
}

fn handleNewVirtualKeyboard(
    _: *wl.Listener(*wlr.VirtualKeyboardV1),
    virtual_keyboard: *wlr.VirtualKeyboardV1,
) void {
    const no_keymap = util.gpa.create(NoKeymapVirtKeyboard) catch {
        log.err("out of memory", .{});
        return;
    };
    errdefer util.gpa.destroy(no_keymap);

    no_keymap.* = .{
        .virtual_keyboard = virtual_keyboard,
    };
    virtual_keyboard.keyboard.base.events.destroy.add(&no_keymap.destroy);
    virtual_keyboard.keyboard.events.keymap.add(&no_keymap.keymap);
}

/// Ignore virtual keyboards completely until the client sets a keymap
/// Yes, wlroots should probably do this for us.
const NoKeymapVirtKeyboard = struct {
    virtual_keyboard: *wlr.VirtualKeyboardV1,
    destroy: wl.Listener(*wlr.InputDevice) = .init(handleVirtKeyboardDestroy),
    keymap: wl.Listener(*wlr.Keyboard) = .init(handleKeymap),

    fn handleVirtKeyboardDestroy(listener: *wl.Listener(*wlr.InputDevice), _: *wlr.InputDevice) void {
        const no_keymap: *NoKeymapVirtKeyboard = @fieldParentPtr("destroy", listener);

        no_keymap.destroy.link.remove();
        no_keymap.keymap.link.remove();

        util.gpa.destroy(no_keymap);
    }

    fn handleKeymap(listener: *wl.Listener(*wlr.Keyboard), _: *wlr.Keyboard) void {
        const no_keymap: *NoKeymapVirtKeyboard = @fieldParentPtr("keymap", listener);
        const virtual_keyboard = no_keymap.virtual_keyboard;

        handleVirtKeyboardDestroy(&no_keymap.destroy, &virtual_keyboard.keyboard.base);

        const seat: *Seat = @ptrCast(@alignCast(virtual_keyboard.seat.data));
        seat.attachNewDevice(&virtual_keyboard.keyboard.base, true, null);
    }
};

fn handleNewConstraint(
    _: *wl.Listener(*wlr.PointerConstraintV1),
    wlr_constraint: *wlr.PointerConstraintV1,
) void {
    PointerConstraint.create(wlr_constraint) catch {
        log.err("out of memory", .{});
        wlr_constraint.resource.postNoMemory();
    };
}

fn handleNewInputMethod(_: *wl.Listener(*wlr.InputMethodV2), input_method: *wlr.InputMethodV2) void {
    const seat: *Seat = @ptrCast(@alignCast(input_method.seat.data));

    log.debug("new input method on seat {s}", .{seat.wlr_seat.name});

    seat.relay.newInputMethod(input_method);
}

fn handleNewTextInput(_: *wl.Listener(*wlr.TextInputV3), wlr_text_input: *wlr.TextInputV3) void {
    TextInput.create(wlr_text_input) catch {
        log.err("out of memory", .{});
        wlr_text_input.resource.postNoMemory();
        return;
    };
}
