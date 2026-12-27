// SPDX-License-Identifier: GPL-3.0-only
//! Allocation-free types and pure matching helpers for keyboard monitoring.
//!
//! The compositor supplies snapshots from its group-coalesced keyboard stream.
//! This module deliberately has no wlroots, XKB, or D-Bus dependencies.

const std = @import("std");

/// A generation-checked handle for a registered D-Bus sender.
///
/// The transport owns the mapping from a sender name to this handle. A new
/// registration of the same slot has a different generation, so stale sender
/// cleanup cannot remove a newer client.
pub const ScreenReaderPolicy = enum(u2) {
    auto,
    enabled,
    disabled,
};

/// Bounded process state published by the session Orca owner. A missing,
/// unreadable, or unknown value is reported as `unavailable`.
pub const ScreenReaderOwnerState = enum {
    disabled,
    starting,
    running,
    backoff,
    gave_up,
    unavailable,
    stopped,

    pub fn parse(data: []const u8) ScreenReaderOwnerState {
        const token = std.mem.trim(u8, data, " \t\r\n");
        return std.meta.stringToEnum(ScreenReaderOwnerState, token) orelse .unavailable;
    }
};

/// Select only an explicitly approved D-Bus address. In particular, a nested
/// session can never implicitly select DBUS_SESSION_BUS_ADDRESS, and a
/// non-nested session needs the production marker before doing so.
pub const SessionBusRequest = struct {
    nested: bool,
    nested_opt_in: bool = false,
    production: bool = false,
    explicit_bus: bool = false,
    session_bus: bool = false,
};

pub const SessionBusSelection = enum {
    explicit,
    session,
    none,
};

pub fn selectSessionBus(request: SessionBusRequest) SessionBusSelection {
    if (request.nested) {
        if (!request.nested_opt_in or !request.explicit_bus) return .none;
        return .explicit;
    }
    if (request.explicit_bus) return .explicit;
    if (!request.production or !request.session_bus) return .none;
    return .session;
}

pub const ClientId = struct {
    slot: u8,
    generation: u32,
};

/// The result of the pre-dispatch accessibility gate.
pub const Decision = enum(u2) {
    /// Continue normal compositor dispatch and XKB state updates.
    pass,
    /// Consume the event and suppress normal dispatch/state updates.
    grab,
    /// The first press/release of a grabbed modifier; consume it. A later
    /// double press can instead produce `.pass`.
    modifier_first,

    pub fn consumes(self: Decision) bool {
        return self != .pass;
    }
};

/// A `(keysym, modifier-mask)` key grab. The mask comparison is exact.
pub const Keystroke = struct {
    keysym: u32,
    modifier_mask: u32,
};

/// One key event from the default seat's shared logical keyboard stream,
/// captured before XKB state mutation.
///
/// `timestamp_ms` and `repeat_delay_ms` use the compositor's wrapping u32
/// millisecond clock. `keycode` remains the hardware keycode, not an XKB
/// keycode; pressed decisions are keyed by it so layout changes cannot mix up
/// press and release bookkeeping.
pub const KeySnapshot = struct {
    keycode: u32,
    keysym: u32,
    timestamp_ms: u32,
    repeat_delay_ms: u32,
    unichar: u32 = 0,
    modifier_mask: u32 = 0,
    released: bool = false,
};

/// Payload for a targeted `KeyEvent` callback.
///
/// The D-Bus contract uses `q` for keycode. Snapshots retain u32 hardware
/// keycodes internally; emission uses the contract's low 16 bits, as the
/// reference implementations do for Linux keycodes.
pub const KeyEvent = struct {
    released: bool,
    state: u32,
    keysym: u32,
    unichar: u32,
    keycode: u16,

    pub fn fromSnapshot(snapshot: KeySnapshot) KeyEvent {
        return .{
            .released = snapshot.released,
            .state = snapshot.modifier_mask,
            .keysym = snapshot.keysym,
            .unichar = snapshot.unichar,
            .keycode = @as(u16, @truncate(snapshot.keycode)),
        };
    }
};

pub fn keystrokeMatches(grab: Keystroke, snapshot: KeySnapshot) bool {
    return grab.keysym == snapshot.keysym and
        grab.modifier_mask == snapshot.modifier_mask;
}

/// Compare two wrapping millisecond timestamps. The window is inclusive, as
/// in the reference keyboard-monitor implementations.
pub fn withinRepeatDelay(timestamp_ms: u32, previous_ms: u32, repeat_delay_ms: u32) bool {
    return timestamp_ms -% previous_ms <= repeat_delay_ms;
}

test "keystroke matching requires the keysym and exact modifier mask" {
    const snapshot = KeySnapshot{
        .keycode = 30,
        .keysym = 'a',
        .timestamp_ms = 100,
        .repeat_delay_ms = 400,
        .modifier_mask = 1,
    };
    const grab = Keystroke{ .keysym = 'a', .modifier_mask = 1 };
    try std.testing.expect(keystrokeMatches(grab, snapshot));

    var different = snapshot;
    different.modifier_mask = 0;
    try std.testing.expect(!keystrokeMatches(grab, different));
    different = snapshot;
    different.keysym = 'b';
    try std.testing.expect(!keystrokeMatches(grab, different));
}

test "repeat-delay comparison handles the u32 clock wrap" {
    try std.testing.expect(withinRepeatDelay(50, 0, 50));
    try std.testing.expect(!withinRepeatDelay(51, 0, 50));
    try std.testing.expect(withinRepeatDelay(3, std.math.maxInt(u32) - 4, 10));
    try std.testing.expect(!withinRepeatDelay(100, 0, 50));
}

test "session bus selection requires explicit private-bus opt-in when nested" {
    try std.testing.expectEqual(SessionBusSelection.none, selectSessionBus(.{ .nested = true, .session_bus = true, .production = true }));
    try std.testing.expectEqual(SessionBusSelection.none, selectSessionBus(.{ .nested = true, .nested_opt_in = true, .session_bus = true }));
    try std.testing.expectEqual(SessionBusSelection.explicit, selectSessionBus(.{ .nested = true, .nested_opt_in = true, .explicit_bus = true, .session_bus = true }));
}

test "session bus selection requires production marker for the user bus" {
    try std.testing.expectEqual(SessionBusSelection.none, selectSessionBus(.{ .nested = false, .session_bus = true }));
    try std.testing.expectEqual(SessionBusSelection.none, selectSessionBus(.{ .nested = false, .production = false, .session_bus = true }));
    try std.testing.expectEqual(SessionBusSelection.session, selectSessionBus(.{ .nested = false, .production = true, .session_bus = true }));
    try std.testing.expectEqual(SessionBusSelection.explicit, selectSessionBus(.{ .nested = false, .explicit_bus = true, .session_bus = true }));
}
