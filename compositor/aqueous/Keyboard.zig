// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const Keyboard = @This();

const std = @import("std");
const assert = std.debug.assert;
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const xkb = @import("xkbcommon");

const server = &@import("main.zig").server;
const util = @import("util.zig");

const InputDevice = @import("InputDevice.zig");
const KeyboardGroup = @import("KeyboardGroup.zig");
const Seat = @import("Seat.zig");

const log = std.log.scoped(.input);

pub const Config = struct {
    keymap: ?*xkb.Keymap,
    /// Repeat rate in characters per second
    repeat_rate: u31 = 40,
    /// Repeat delay in milliseconds
    repeat_delay: u31 = 400,

    num_lock_state: bool = true,
};

device: InputDevice,
device_destroyed: bool = false,
queued_events: u32 = 0,

config: Config,

/// Set of pressed keys that have been processed by processKey().
/// Not equivalent to wlr_keyboard.keycodes.
/// This state is necessary to handle removing keyboards from groups properly.
pressed: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
/// Only null during initialization or due to allocation failure.
group: ?*KeyboardGroup = null,

key: wl.Listener(*wlr.Keyboard.event.Key) = .init(queueKey),
modifiers: wl.Listener(*wlr.Keyboard) = .init(queueModifiers),
keymap: wl.Listener(*wlr.Keyboard) = .init(queueKeymap),

pub fn create(seat: *Seat, wlr_device: *wlr.InputDevice, virtual: bool) !*Keyboard {
    const wlr_keyboard = wlr_device.toKeyboard();

    const keyboard = try util.gpa.create(Keyboard);
    errdefer util.gpa.destroy(keyboard);

    keyboard.* = .{
        .config = .{
            .keymap = blk: {
                if (virtual) {
                    if (wlr_keyboard.keymap) |keymap| {
                        break :blk keymap.ref();
                    } else {
                        break :blk null;
                    }
                } else {
                    break :blk server.xkb_config.default_keymap.ref();
                }
            },
        },
        .device = undefined,
    };
    // Backend keyboards may arrive after policy startup (for example USB
    // hotplug), so seed their group configuration from the current snapshot.
    if (!virtual and server.aqueous.mode.runsInternal()) {
        keyboard.config.repeat_rate = server.aqueous.config.wm.input.repeat_rate;
        keyboard.config.repeat_delay = server.aqueous.config.wm.input.repeat_delay;
        keyboard.config.num_lock_state = server.aqueous.config.wm.input.num_lock_state;
    }
    errdefer if (keyboard.config.keymap) |keymap| keymap.unref();

    try keyboard.pressed.ensureTotalCapacity(util.gpa, KeyboardGroup.pressed_count_max);
    errdefer keyboard.pressed.deinit(util.gpa);

    try keyboard.device.init(seat, wlr_device, virtual);
    errdefer keyboard.device.deinit();

    for (wlr_keyboard.keycodes[0..wlr_keyboard.num_keycodes]) |code| _ = keyboard.device.activity_presses.update(code, true);
    wlr_keyboard.data = keyboard;

    wlr_keyboard.events.key.add(&keyboard.key);
    wlr_keyboard.events.modifiers.add(&keyboard.modifiers);

    if (virtual) {
        wlr_keyboard.events.keymap.add(&keyboard.keymap);
    } else {
        keyboard.keymap.link.init();
        if (shouldSetKeymap()) {
            _ = wlr_keyboard.setKeymap(keyboard.config.keymap);
        }
    }

    return keyboard;
}

// We don't want to ever set a keymap for backend-created wlr.Keyboards.
// Setting a keymap means that modifiers will be buggy and LEDs will be out of sync.
// However, if we don't set a keymap we don't get modifiers events from the backend
// at all currently due to a wlroots bug. This is even worse, so set a keymap
// despite the bugginess for backends that generate keyboard modifiers events.
// TODO(wlroots) https://gitlab.freedesktop.org/wlroots/wlroots/-/merge_requests/5324
fn shouldSetKeymap() bool {
    var wayland_or_x11: bool = false;
    server.backend.multiForEachBackend(*bool, shouldSetKeymapIter, &wayland_or_x11);
    return wayland_or_x11;
}

fn shouldSetKeymapIter(backend: *wlr.Backend, wayland_or_x11: *bool) void {
    if (backend.isWl() or (wlr.config.has_x11_backend and backend.isX11())) {
        wayland_or_x11.* = true;
    }
}

pub fn setGroup(keyboard: *Keyboard) void {
    assert(keyboard.group == null);
    // Group creation sets modifiers before this keyboard joins it. Synchronize
    // LEDs after joining, including when a hotplugged keyboard reuses a group.
    defer if (keyboard.group) |group| keyboard.device.wlr_device.toKeyboard().ledUpdate(group.state.leds);
    const seat = keyboard.device.seat;
    // Virtual keyboards set their own keymap and require independent modifier state.
    // Therefore, they are always placed in their own group of one.
    if (!keyboard.device.virtual) {
        var it = seat.keyboard_groups.iterator(.forward);
        while (it.next()) |group| {
            if (group.match(&keyboard.config)) {
                keyboard.group = group.ref();
                return;
            }
        }
    }
    keyboard.group = KeyboardGroup.create(seat, keyboard.config, keyboard.device.virtual) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            return;
        },
    };
}

pub fn setRepeatInfo(keyboard: *Keyboard, rate: u31, delay: u31) void {
    assert(!keyboard.device.virtual);
    if (keyboard.config.repeat_rate == rate and keyboard.config.repeat_delay == delay and keyboard.group != null) return;
    keyboard.config.repeat_rate = rate;
    keyboard.config.repeat_delay = delay;
    keyboard.rebuildGroup();
}

pub fn setNumLockState(keyboard: *Keyboard, enabled: bool) void {
    assert(!keyboard.device.virtual);
    keyboard.config.num_lock_state = enabled;
    if (keyboard.group) |group| group.setNumLockState(enabled);
}

pub fn setKeymap(keyboard: *Keyboard, keymap: *xkb.Keymap) void {
    assert(!keyboard.device.virtual);
    if (shouldSetKeymap()) {
        _ = keyboard.device.wlr_device.toKeyboard().setKeymap(keymap);
    }
    if (keyboard.config.keymap) |old| old.unref();
    keyboard.config.keymap = keymap.ref();
    keyboard.rebuildGroup();
}

/// Recreate group state after a repeat-info or keymap change without leaving
/// wlr_seat pointing at the group that was just finished and freed. This is
/// especially important for the common single-keyboard case, where unref()
/// has no other group available to select before the replacement exists.
fn rebuildGroup(keyboard: *Keyboard) void {
    const seat = keyboard.device.seat;
    const old_group = keyboard.group;
    const was_active = if (old_group) |group| seat.wlr_seat.getKeyboard() == &group.state else false;

    // Keep the old reference alive until its replacement exists. If creating
    // the new group fails, restoring this pointer leaves the seat and keyboard
    // on the last usable state instead of retaining a freed active keyboard.
    keyboard.group = null;
    keyboard.setGroup();
    if (keyboard.group == null) {
        keyboard.group = old_group;
        return;
    }

    if (old_group) |group| group.unref(keyboard.pressed.keys());

    if (was_active) {
        if (keyboard.group) |group| seat.activateKeyboardGroup(group);
    }
}

pub fn deviceDestroy(keyboard: *Keyboard) void {
    assert(!keyboard.device_destroyed);
    keyboard.device_destroyed = true;

    keyboard.key.link.remove();
    keyboard.modifiers.link.remove();
    keyboard.keymap.link.remove();

    keyboard.device.deinit();

    keyboard.maybeDestroy();
}

fn maybeDestroy(keyboard: *Keyboard) void {
    if (!keyboard.device_destroyed or keyboard.queued_events > 0) {
        return;
    }

    if (keyboard.config.keymap) |keymap| keymap.unref();
    if (keyboard.group) |group| group.unref(keyboard.pressed.keys());

    keyboard.pressed.deinit(util.gpa);
    util.gpa.destroy(keyboard);
}

pub fn dropEvent(keyboard: *Keyboard) void {
    keyboard.queued_events -= 1;
    keyboard.maybeDestroy();
}

pub fn processKey(keyboard: *Keyboard, key: *const wlr.Keyboard.event.Key) void {
    if (key.state == .released) {
        _ = keyboard.pressed.swapRemove(key.keycode);
    } else {
        assert(key.state == .pressed);
        // A press for a keycode this device already reports as held means the
        // previous release never arrived (dropped from the seat queue, lost over
        // a wireless link, or swallowed across an Xwayland grab transition).
        // Without reconciliation the group's press count never returns to zero
        // and every later press of this key is silently swallowed. Release the
        // stale group press first; the group recomputes update_state from the
        // stored consumer exactly as for a real release, and the fresh press
        // below is then dispatched normally. A different keyboard pressing the
        // same keycode is unaffected: its own pressed set does not contain the
        // key, so no synthetic release is generated for it.
        if (keyboard.pressed.contains(key.keycode)) {
            if (keyboard.group) |group| {
                group.processKey(&.{
                    .time_msec = key.time_msec,
                    .keycode = key.keycode,
                    .update_state = true,
                    .state = .released,
                });
            }
        }
        if (keyboard.pressed.count() < KeyboardGroup.pressed_count_max) {
            keyboard.pressed.putAssumeCapacity(key.keycode, {});
        }
    }
    if (keyboard.group) |group| group.processKey(key);
    keyboard.dropEvent();
}

pub fn processModifiers(keyboard: *Keyboard, modifiers: wlr.Keyboard.Modifiers) void {
    if (keyboard.group) |group| group.processModifiers(modifiers);
    keyboard.dropEvent();
}

pub fn processKeymap(keyboard: *Keyboard, keymap: *xkb.Keymap) void {
    defer keymap.unref();
    if (keyboard.group) |group| group.processKeymap(keymap);
    keyboard.dropEvent();
}

fn queueKey(listener: *wl.Listener(*wlr.Keyboard.event.Key), event: *wlr.Keyboard.event.Key) void {
    const keyboard: *Keyboard = @fieldParentPtr("key", listener);
    assert(!keyboard.device_destroyed);
    if (@import("InputActivityManager.zig").observeInput()) {
        const fresh = keyboard.device.activity_presses.update(event.keycode, event.state == .pressed);
        if (fresh and !keyboard.device.virtual and keyboard.device.seat == server.input_manager.defaultSeat()) server.input_activity.noteActivity(.keyboard);
    }
    keyboard.queued_events += 1;
    keyboard.device.seat.queueEvent(.{ .keyboard_key = .{
        .keyboard = keyboard,
        .key = event.*,
    } }) catch {
        keyboard.queued_events -= 1;
    };
}

fn queueModifiers(listener: *wl.Listener(*wlr.Keyboard), _: *wlr.Keyboard) void {
    const keyboard: *Keyboard = @fieldParentPtr("modifiers", listener);
    assert(!keyboard.device_destroyed);
    const wlr_keyboard = keyboard.device.wlr_device.toKeyboard();
    keyboard.queued_events += 1;
    keyboard.device.seat.queueEvent(.{ .keyboard_modifiers = .{
        .keyboard = keyboard,
        .modifiers = wlr_keyboard.modifiers,
    } }) catch {
        keyboard.queued_events -= 1;
    };
}

fn queueKeymap(listener: *wl.Listener(*wlr.Keyboard), _: *wlr.Keyboard) void {
    const keyboard: *Keyboard = @fieldParentPtr("keymap", listener);
    assert(!keyboard.device_destroyed);
    const wlr_keyboard = keyboard.device.wlr_device.toKeyboard();
    const keymap = wlr_keyboard.keymap orelse return;
    keyboard.queued_events += 1;
    keyboard.device.seat.queueEvent(.{ .keyboard_keymap = .{
        .keyboard = keyboard,
        .keymap = keymap.ref(),
    } }) catch {
        keyboard.queued_events -= 1;
        keymap.unref();
    };
}
