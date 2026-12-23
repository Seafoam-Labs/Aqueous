// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const KeyboardGroup = @This();

var next_shell_id: u64 = 1;

const std = @import("std");
const assert = std.debug.assert;
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const xkb = @import("xkbcommon");

const server = &@import("main.zig").server;
const util = @import("util.zig");

const Keyboard = @import("Keyboard.zig");
const Seat = @import("Seat.zig");
const XkbBinding = @import("XkbBinding.zig");
const InputDevice = @import("InputDevice.zig");

const log = std.log.scoped(.input);

const KeyConsumer = union(enum) {
    /// Builtin compositor binding, e.g. VT switching
    builtin,
    policy: xkb.Keysym,
    /// A null value indicates that the xkb_binding_v1 was destroyed or that
    /// a press event was already sent due to a press on a different keyboard.
    binding: ?*XkbBinding,
    /// The aqueous_xkb_bindings_seat_v1.ensure_next_key_eaten request caused
    /// the key to be eaten.
    ensure_eaten,
    im_grab,
    /// Accessibility monitor/grabber consumed both the press and release.
    a11y_grab,
    /// Seat's focused client
    focus,
};

const Press = struct {
    consumer: KeyConsumer,
    count: u32,
};

pub const pressed_count_max = 32;
comptime {
    // wlroots uses a buffer of length 32 to track pressed keys and does not track pressed
    // keys beyond that limit. It seems likely that this can cause some inconsistency within
    // wlroots in the case that someone has 32 fingers and the hardware supports N-key rollover.
    //
    // Furthermore, wlroots will continue to forward key press/release events to river if more
    // than 32 keys are pressed. Therefore river chooses to ignore keypresses that would take
    // the keyboard beyond 32 simultaneously pressed keys.
    assert(pressed_count_max == @typeInfo(std.meta.fieldInfo(wlr.Keyboard, .keycodes).type).array.len);
}

shell_id: u64 = 0,
ref_count: u32 = 1,

seat: *Seat,
/// Seat.keyboard_groups
link: wl.list.Link,

virtual: bool,

config: Keyboard.Config,

/// This is the keyboard that actually gets passed to wlr_seat functions for
/// setting keyboard focus.
state: wlr.Keyboard,
modifiers_old: wlr.Keyboard.ModifierMask = .{},

/// Maps from pressed libinput keycode (not xkb keycode) to information
/// about where the press event has been sent.
pressed: std.AutoArrayHashMapUnmanaged(u32, Press) = .empty,

key: wl.Listener(*wlr.Keyboard.event.Key) = .init(handleKey),
modifiers: wl.Listener(*wlr.Keyboard) = .init(handleModifiers),

pub fn create(seat: *Seat, config: Keyboard.Config, virtual: bool) !*KeyboardGroup {
    defer server.shell_manager.dirty();
    const group = try util.gpa.create(KeyboardGroup);
    errdefer util.gpa.destroy(group);
    group.* = .{
        .shell_id = next_shell_id,
        .seat = seat,
        .virtual = virtual,
        .config = config,
        .state = undefined,
        .link = undefined,
    };
    next_shell_id = std.math.add(u64, next_shell_id, 1) catch @panic("shell identity exhausted");

    try group.pressed.ensureTotalCapacity(util.gpa, pressed_count_max);
    errdefer comptime unreachable;

    seat.keyboard_groups.append(group);

    group.state.init(&.{
        .name = "aqueous.KeyboardGroup",
        .led_update = ledUpdate,
    }, "aqueous.KeyboardGroup");
    group.state.data = group;

    // wlroots will log an error on failure, there's not much we can do to recover unfortunately.
    _ = group.state.setKeymap(config.keymap);
    group.state.setRepeatInfo(config.repeat_rate, config.repeat_delay);

    group.state.events.key.add(&group.key);
    group.state.events.modifiers.add(&group.modifiers);

    const mask = config.keymap.?.modGetMask(xkb.names.vmod.num);
    if (config.num_lock_state) {
        group.state.modifiers.locked |= mask;
        group.state.notifyModifiers(group.state.modifiers);
    }

    return group;
}

pub fn ref(group: *KeyboardGroup) *KeyboardGroup {
    group.ref_count += 1;
    return group;
}

/// Apply a changed policy without resetting other modifiers or rebuilding the
/// group. Compare policy values, not live state, so reloads preserve manual
/// Num Lock toggles and shared groups are updated only once.
pub fn setNumLockState(group: *KeyboardGroup, enabled: bool) void {
    assert(!group.virtual);
    if (group.config.num_lock_state == enabled) return;
    group.config.num_lock_state = enabled;
    const keymap = group.state.keymap orelse return;
    const mask = keymap.modGetMask(xkb.names.vmod.num);
    var modifiers = group.state.modifiers;
    if (enabled) {
        modifiers.locked |= mask;
    } else {
        modifiers.locked &= ~mask;
    }
    group.state.notifyModifiers(modifiers);
}

pub fn unref(group: *KeyboardGroup, to_release: []u32) void {
    defer server.shell_manager.dirty();
    for (to_release) |keycode| {
        group.processKey(&.{
            .time_msec = util.msecTimestamp(),
            .keycode = keycode,
            .update_state = true,
            .state = .released,
        });
    }

    group.ref_count -= 1;
    if (group.ref_count > 0) {
        return;
    }

    group.link.remove();

    group.key.link.remove();
    group.modifiers.link.remove();

    // If the currently active keyboard of a seat is destroyed we need to set
    // a new active keyboard. Otherwise wlroots may send an enter event without
    // first having sent a keymap event if Seat.keyboardNotifyEnter() is called
    // before a new active keyboard is set.
    if (group.seat.wlr_seat.getKeyboard() == &group.state) {
        if (group.seat.keyboard_groups.first()) |other| {
            group.seat.wlr_seat.setKeyboard(&other.state);
        }
    }

    group.state.finish();

    group.pressed.deinit(util.gpa);

    util.gpa.destroy(group);
}

pub fn match(group: *const KeyboardGroup, config: *Keyboard.Config) bool {
    const a = &group.config;
    const b = config;
    if (a.repeat_rate != b.repeat_rate) return false;
    if (a.repeat_delay != b.repeat_delay) return false;
    if (a.num_lock_state != b.num_lock_state) return false;

    if (a.keymap == b.keymap) return true;
    if (a.keymap == null or b.keymap == null) return false;

    // Can't get away with a cheap pointer comparison.
    // TODO implement a non-terrible way to do this upstream in xkbcommon
    const a_string = a.keymap.?.getAsString2(.use_original_format, .{});
    defer std.c.free(a_string);
    const b_string = b.keymap.?.getAsString2(.use_original_format, .{});
    defer std.c.free(b_string);
    if (a_string == null or b_string == null) {
        // Ugh, no good options here, we don't know why the function failed.
        // xkbcommon really needs a better API for this.
        log.err("xkb_keymap_get_as_string2() failed", .{});
        return false;
    }
    if (std.mem.orderZ(u8, a_string.?, b_string.?) == .eq) {
        // Consolidate so we don't have to do this expensive/silly comparison again
        config.keymap.?.unref();
        config.keymap = group.config.keymap.?.ref();
        return true;
    }
    return false;
}

pub fn processKey(group: *KeyboardGroup, event: *const wlr.Keyboard.event.Key) void {
    if (group.pressed.getPtr(event.keycode)) |key| {
        assert(key.count > 0);
        if (event.state == .pressed) {
            key.count += 1;
        } else {
            key.count -= 1;
            if (key.count == 0) {
                var key_event: wlr.Keyboard.event.Key = .{
                    .time_msec = event.time_msec,
                    .keycode = event.keycode,
                    .update_state = !(key.consumer == .policy and group.keycodeIsCapsLock(event.keycode)),
                    .state = .released,
                };
                // Calls handleKey(), which will remove from pressed
                group.state.notifyKey(&key_event);
            }
        }
    } else if (event.state == .pressed) {
        if (group.pressed.count() < pressed_count_max) {
            var key_event: wlr.Keyboard.event.Key = .{
                .time_msec = event.time_msec,
                .keycode = event.keycode,
                .update_state = !group.boundCapsLock(event.keycode),
                .state = .pressed,
            };
            // Calls handleKey(), which will add to pressed
            group.state.notifyKey(&key_event);
        }
    }
    // Release events without a prior press event are ignored.
}

fn keycodeIsCapsLock(group: *KeyboardGroup, keycode: u32) bool {
    const state = group.state.xkb_state orelse return false;
    const xkb_keycode = keycode + 8;
    const keymap = state.getKeymap();
    const layout = state.keyGetLayout(xkb_keycode);
    for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |sym| {
        if (sym == xkb.Keysym.Caps_Lock) return true;
    }
    for (state.keyGetSyms(xkb_keycode)) |sym| {
        if (sym == xkb.Keysym.Caps_Lock) return true;
    }
    return false;
}

fn boundCapsLock(group: *KeyboardGroup, keycode: u32) bool {
    if (server.shortcuts.active(group.seat.wlr_seat)) return false;
    if (!group.keycodeIsCapsLock(keycode)) return false;
    const modifiers: u32 = @bitCast(group.state.getModifiers());
    return server.aqueous.hasKeyBinding(@backingInt(xkb.Keysym.Caps_Lock), modifiers);
}

fn handleKey(listener: *wl.Listener(*wlr.Keyboard.event.Key), event: *wlr.Keyboard.event.Key) void {
    const group: *KeyboardGroup = @fieldParentPtr("key", listener);
    server.window_switcher.input_seat = group.seat;
    defer server.window_switcher.input_seat = null;

    const xkb_state = group.state.xkb_state orelse {
        log.err("no xkb_state available", .{});
        return;
    };

    const prior_consumer: ?KeyConsumer = if (event.state == .released)
        if (group.pressed.get(event.keycode)) |press| press.consumer else null
    else
        null;
    const a11y_decision = server.a11y.processKey(group, event);
    // A release always follows the decision made for its press. In particular,
    // ungrab/disconnect must not turn a swallowed press into a bare release.
    const a11y_consumed = if (event.state == .released and prior_consumer != null)
        prior_consumer.? == .a11y_grab
    else
        a11y_decision.consumes();
    if (a11y_consumed) event.update_state = false;

    if (!a11y_consumed) {
        var it = group.seat.keyboard_groups.iterator(.forward);
        while (it.next()) |g| {
            for (g.pressed.values()) |press| {
                if (press.consumer != .binding) continue;
                const binding = press.consumer.binding orelse continue;
                binding.stopRepeat();
            }
        }
    }

    // Every sent press event, to a regular client or the input method, should have
    // the corresponding release event sent to the same client.
    // Similarly, no press event means no release event.
    const consumer: KeyConsumer = blk: {
        if (event.state == .released) {
            // Decision is made on press; release only follows it
            const kv = group.pressed.fetchSwapRemove(event.keycode) orelse break :blk .focus;
            assert(kv.value.count == 0);
            break :blk if (a11y_consumed) .a11y_grab else kv.value.consumer;
        }
        if (a11y_consumed) break :blk .a11y_grab;
        // Translate libinput keycode -> xkbcommon
        const xkb_keycode = event.keycode + 8;
        const modifiers = group.state.getModifiers();
        for (xkb_state.keyGetSyms(xkb_keycode)) |sym| {
            if (handleBuiltinBinding(sym)) {
                log.debug("matched builtin binding", .{});
                break :blk .builtin;
            }
        }
        // Policy chords are written in terms of the base key on the active
        // layout. For example, `Super+Shift+1` names the 1 key, not the `!`
        // keysym produced after applying Shift. Match level zero first, just
        // like aqueous_xkb_binding_v1's no-translate path, then retain the
        // translated lookup below for explicitly shifted/layout symbols.
        const keymap = xkb_state.getKeymap();
        const layout = xkb_state.keyGetLayout(xkb_keycode);
        for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |sym| {
            if (server.aqueous.handleKey(@backingInt(sym), @bitCast(modifiers), true)) break :blk .{ .policy = sym };
        }
        for (xkb_state.keyGetSyms(xkb_keycode)) |sym| {
            if (server.aqueous.handleKey(@backingInt(sym), @bitCast(modifiers), true)) break :blk .{ .policy = sym };
        }
        // A seized keyboard — an honored X11 active grab or shortcut inhibition —
        // receives every non-escape key as ordinary input. The escape verbs (the
        // workspace window cycle, the global switcher, and pointer-untrap) were
        // already consumed by the policy path above, which keeps them reachable
        // through keyBindingVerb's allowlist even while the client holds input.
        if (group.seat.xwaylandKeyboardGrabActive() or server.shortcuts.active(group.seat.wlr_seat)) break :blk .focus;
        if (group.seat.matchXkbBinding(xkb_keycode, modifiers, xkb_state)) |binding| {
            log.debug("matched xkb binding", .{});
            group.seat.xkb_bindings_seat.ensure_next_key_eaten = false;
            break :blk .{
                .binding = if (binding.sent_pressed) null else binding,
            };
        }
        if (group.seat.xkb_bindings_seat.ensure_next_key_eaten) {
            // This approach for filtering out modifiers feels like a hack.
            // Open questions:
            // - Are there keycodes that should be considered a modifier which
            //   are not yet checked by keysymIsModifier()?
            // - Is it possible to test whether keysymIsModifier() is complete?
            // - Is there a way to test the effect the keycode would have on
            //   the active modifiers of the xkb_state?
            // - Could we add a function to libxkbcommon to make that possible?
            for (xkb_state.keyGetSyms(xkb_keycode)) |sym| {
                if (!keysymIsModifier(sym)) {
                    group.seat.xkb_bindings_seat.ensure_next_key_eaten = false;
                    break :blk .ensure_eaten;
                }
            }
        }
        if (group.getInputMethodGrab() != null) {
            break :blk .im_grab;
        }
        break :blk .focus;
    };

    if (event.state == .pressed) {
        group.pressed.putAssumeCapacityNoClobber(event.keycode, .{
            .consumer = consumer,
            .count = 1,
        });
    }

    switch (consumer) {
        .builtin => {},
        .policy => |sym| if (event.state == .released) {
            _ = server.aqueous.handleKey(@backingInt(sym), @bitCast(group.state.getModifiers()), false);
        },
        .binding => |b| if (b) |binding| {
            if (event.state == .pressed) {
                binding.pressed();
            } else {
                binding.released();
            }
        },
        .ensure_eaten => {
            if (event.state == .pressed) {
                group.seat.xkb_bindings_seat.scheduled.ate_unbound_key = true;
                server.wm.dirtyWindowing();
            }
        },
        .a11y_grab => {},
        .im_grab => if (group.getInputMethodGrab()) |keyboard_grab| {
            keyboard_grab.setKeyboard(&group.state);
            keyboard_grab.sendKey(event.time_msec, event.keycode, event.state);
        } else if (event.state == .released) {
            // The input-method grab was decided at press time but has since torn
            // down (e.g. the launcher/IME client closed while the key was still
            // held). Dropping the release here leaves the key logically stuck in
            // the seat. Deliver the orphaned release to the focused client so the
            // key state is reconciled instead of silently discarded.
            group.seat.wlr_seat.setKeyboard(&group.state);
            group.seat.wlr_seat.keyboardNotifyKey(event.time_msec, event.keycode, event.state);
        },
        .focus => {
            group.seat.wlr_seat.setKeyboard(&group.state);
            group.seat.wlr_seat.keyboardNotifyKey(event.time_msec, event.keycode, event.state);
        },
    }

    group.sendState();
}

fn keysymIsModifier(keysym: xkb.Keysym) bool {
    switch (keysym) {
        xkb.Keysym.Shift_L,
        xkb.Keysym.Shift_R,
        xkb.Keysym.Control_L,
        xkb.Keysym.Control_R,
        xkb.Keysym.Caps_Lock,
        xkb.Keysym.Shift_Lock,

        xkb.Keysym.Meta_L,
        xkb.Keysym.Meta_R,
        xkb.Keysym.Alt_L,
        xkb.Keysym.Alt_R,
        xkb.Keysym.Super_L,
        xkb.Keysym.Super_R,
        xkb.Keysym.Hyper_L,
        xkb.Keysym.Hyper_R,

        xkb.Keysym.Num_Lock,

        xkb.Keysym.ISO_Lock,
        xkb.Keysym.ISO_Level2_Latch,
        xkb.Keysym.ISO_Level3_Shift,
        xkb.Keysym.ISO_Level3_Latch,
        xkb.Keysym.ISO_Level3_Lock,
        xkb.Keysym.ISO_Level5_Shift,
        xkb.Keysym.ISO_Level5_Latch,
        xkb.Keysym.ISO_Level5_Lock,
        xkb.Keysym.ISO_Group_Shift,
        xkb.Keysym.ISO_Group_Latch,
        xkb.Keysym.ISO_Group_Lock,
        xkb.Keysym.ISO_Next_Group,
        xkb.Keysym.ISO_Next_Group_Lock,
        xkb.Keysym.ISO_Prev_Group,
        xkb.Keysym.ISO_Prev_Group_Lock,
        xkb.Keysym.ISO_First_Group,
        xkb.Keysym.ISO_First_Group_Lock,
        xkb.Keysym.ISO_Last_Group,
        xkb.Keysym.ISO_Last_Group_Lock,
        => return true,
        else => return false,
    }
}

pub fn processModifiers(group: *KeyboardGroup, modifiers: wlr.Keyboard.Modifiers) void {
    group.state.notifyModifiers(modifiers);
}

fn handleModifiers(listener: *wl.Listener(*wlr.Keyboard), _: *wlr.Keyboard) void {
    defer server.shell_manager.dirty();
    const group: *KeyboardGroup = @fieldParentPtr("modifiers", listener);

    {
        const old: u32 = @bitCast(group.modifiers_old);
        const new: u32 = @bitCast(group.state.getModifiers());
        const watched: u32 = @bitCast(group.seat.xkb_bindings_seat.requested.mods_watched);
        if (old & watched != new & watched) {
            group.seat.xkb_bindings_seat.scheduled.mods_update = .{
                .old = @bitCast(old),
                .new = @bitCast(new),
            };
            server.wm.dirtyWindowing();
        }
        group.modifiers_old = @bitCast(new);
    }

    if (group.getInputMethodGrab()) |keyboard_grab| {
        keyboard_grab.setKeyboard(&group.state);
        keyboard_grab.sendModifiers(&group.state.modifiers);
    } else {
        group.seat.wlr_seat.setKeyboard(&group.state);
        group.seat.wlr_seat.keyboardNotifyModifiers(&group.state.modifiers);
    }
    group.sendState();
    // Releasing the modifier that opened the switcher commits its selection.
    server.window_switcher.modifiersChanged(group.seat, @bitCast(group.state.getModifiers()));
}

/// Handle any builtin, hardcoded compositor keybindings such as VT switching.
/// Returns true if the keysym was handled.
fn handleBuiltinBinding(keysym: xkb.Keysym) bool {
    switch (@backingInt(keysym)) {
        @backingInt(xkb.Keysym.XF86Switch_VT_1)...@backingInt(xkb.Keysym.XF86Switch_VT_12) => {
            log.debug("switch VT keysym received", .{});
            if (server.session) |session| {
                const vt = @backingInt(keysym) - @backingInt(xkb.Keysym.XF86Switch_VT_1) + 1;
                std.log.info("switching to VT {}", .{vt});
                session.changeVt(vt) catch std.log.err("changing VT failed", .{});
            }
            return true;
        },
        else => return false,
    }
}

/// Returns null if the keyboard is not grabbed by an input method,
/// or if the group is for a virtual keyboard.
/// TODO: it would be good if virtual keyboards that are not associated with the
/// input method client would pass through the input method grab.
/// See https://gitlab.freedesktop.org/wlroots/wlroots/-/issues/2322
fn getInputMethodGrab(group: *KeyboardGroup) ?*wlr.InputMethodV2.KeyboardGrab {
    if (group.virtual) {
        return null;
    }
    if (group.seat.relay.input_method) |input_method| {
        if (input_method.keyboard_grab) |keyboard_grab| {
            return keyboard_grab;
        }
    }
    return null;
}

pub fn processKeymap(group: *KeyboardGroup, keymap: *xkb.Keymap) void {
    defer server.shell_manager.dirty();
    // wlroots will log an error on failure, there's not much we can do to recover unfortunately.
    _ = group.state.setKeymap(keymap);
}

pub fn sendState(group: *KeyboardGroup) void {
    const keymap = group.config.keymap.?;
    const layout_index = group.state.modifiers.group;
    const layout_name = keymap.layoutGetName(layout_index);
    const caps_mask = keymap.modGetMask(xkb.names.mod.caps);
    const capslock = group.state.modifiers.locked & caps_mask != 0;
    const num_mask = keymap.modGetMask(xkb.names.vmod.num);
    const numlock = group.state.modifiers.locked & num_mask != 0;

    var it = server.xkb_config.keyboards.iterator(.forward);
    while (it.next()) |xkb_keyboard| {
        const device: *InputDevice = @fieldParentPtr("xkb_keyboard", xkb_keyboard);
        const keyboard: *Keyboard = @fieldParentPtr("device", device);
        if (keyboard.group != group) continue;

        xkb_keyboard.sendState(layout_index, layout_name, capslock, numlock);
    }
}

fn ledUpdate(state: *wlr.Keyboard, leds: u32) callconv(.c) void {
    const group: *KeyboardGroup = @fieldParentPtr("state", state);
    var it = server.input_manager.devices.iterator(.forward);
    while (it.next()) |device| {
        if (device.wlr_device.type != .keyboard) continue;
        const keyboard: *Keyboard = @fieldParentPtr("device", device);
        if (keyboard.group != group) continue;
        const wlr_keyboard = device.wlr_device.toKeyboard();
        wlr_keyboard.ledUpdate(leds);
    }
}
