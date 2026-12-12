// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Pure pinboard state machine: the session pin slot and per-seat visibility.
//!
//! This module deliberately has no compositor dependencies so the transition
//! rules (single slot, replace-on-pin, hidden-on-pin, per-seat visibility,
//! lock hiding) are unit-testable. `Pinboard.zig` owns the live windows, seats
//! and focus effects and mirrors every transition through this machine.
//!
//! Windows and seats are identified by opaque u64 tokens (window handle bits
//! and seat pointer values in the live compositor).

const std = @import("std");

pub const max_seats = 8;

pub const UnpinReason = enum { requested, replaced, window_closed, policy };
pub const HideReason = enum { request, session_locked, seat_inactive };
pub const RejectReason = enum { no_window, unmanaged, locked };

pub const Seat = struct {
    id: u64 = 0,
    shown: bool = false,
    /// Window focused before the overlay was shown on this seat.
    restore: ?u64 = null,
};

pub const SetShownResult = enum {
    /// The seat state changed; the caller must apply render/focus effects.
    changed,
    /// The requested state already matched; no event, no effect.
    unchanged,
    /// Showing was requested while the pin slot is empty.
    no_window,
};

pub const PinResult = union(enum) {
    /// The window is now pinned; the previous occupant (if any) was unpinned
    /// with reason replaced and every seat was hidden.
    pinned: ?u64,
    /// The window already occupies the slot; nothing changed.
    already_pinned,
};

pub const Machine = struct {
    pinned: ?u64 = null,
    seats: [max_seats]Seat = @splat(.{}),

    pub fn seatIndex(machine: *const Machine, id: u64) ?usize {
        for (&machine.seats, 0..) |*seat, index| {
            if (seat.id == id and id != 0) return index;
        }
        return null;
    }

    /// Register a seat the first time it is observed. Returns null when the
    /// fixed seat table is exhausted; callers fall back to hidden state.
    pub fn ensureSeat(machine: *Machine, id: u64) ?*Seat {
        if (machine.seatIndex(id)) |index| return &machine.seats[index];
        for (&machine.seats) |*seat| {
            if (seat.id == 0) {
                seat.* = .{ .id = id };
                return seat;
            }
        }
        return null;
    }

    pub fn removeSeat(machine: *Machine, id: u64) void {
        if (machine.seatIndex(id)) |index| machine.seats[index] = .{};
    }

    pub fn isShown(machine: *const Machine, id: u64) bool {
        const index = machine.seatIndex(id) orelse return false;
        return machine.seats[index].shown;
    }

    pub fn anyShown(machine: *const Machine) bool {
        for (&machine.seats) |*seat| {
            if (seat.id != 0 and seat.shown) return true;
        }
        return false;
    }

    /// First seat (registration order) currently showing the overlay. The
    /// live compositor renders the pinned window on this seat's focused
    /// output; every showing seat still receives keyboard focus.
    pub fn firstShownSeat(machine: *const Machine) ?u64 {
        for (&machine.seats) |*seat| {
            if (seat.id != 0 and seat.shown) return seat.id;
        }
        return null;
    }

    /// Pin a window. Validation (mapped, managed, unlocked) happens before
    /// this call; the machine only owns slot and visibility transitions.
    /// A successful pin leaves every seat hidden.
    pub fn pin(machine: *Machine, window: u64) PinResult {
        if (machine.pinned == window) return .already_pinned;
        const replaced = machine.pinned;
        machine.pinned = window;
        for (&machine.seats) |*seat| {
            seat.shown = false;
            seat.restore = null;
        }
        return .{ .pinned = replaced };
    }

    /// Release the slot. Returns the window that was pinned, if any. Every
    /// seat is hidden; callers restore focus per seat before consulting the
    /// cleared restore hints via `takeRestore`.
    pub fn unpin(machine: *Machine) ?u64 {
        const window = machine.pinned orelse return null;
        machine.pinned = null;
        for (&machine.seats) |*seat| {
            seat.shown = false;
        }
        return window;
    }

    /// Consume the focus-restore hint for a seat (called while hiding).
    pub fn takeRestore(machine: *Machine, id: u64) ?u64 {
        const index = machine.seatIndex(id) orelse return null;
        const restore = machine.seats[index].restore;
        machine.seats[index].restore = null;
        return restore;
    }

    /// Set visibility for a seat. `focused` is the window currently focused
    /// for the seat, remembered for focus restore when showing.
    pub fn setShown(machine: *Machine, id: u64, shown: bool, focused: ?u64) SetShownResult {
        const seat = machine.ensureSeat(id) orelse return .unchanged;
        if (shown and machine.pinned == null) return .no_window;
        if (seat.shown == shown) return .unchanged;
        seat.shown = shown;
        if (shown) {
            seat.restore = if (focused) |handle|
                if (handle == machine.pinned.?) null else handle
            else
                null;
        } else {
            seat.restore = null;
        }
        return .changed;
    }

    pub fn toggle(machine: *Machine, id: u64, focused: ?u64) SetShownResult {
        return machine.setShown(id, !machine.isShown(id), focused);
    }

    /// Session lock hides the overlay on every seat. The pin slot survives;
    /// unlock never re-shows. Restore hints are dropped: focus belongs to the
    /// lock surface, not to the pre-lock window.
    pub fn lock(machine: *Machine) void {
        for (&machine.seats) |*seat| {
            seat.shown = false;
            seat.restore = null;
        }
    }
};

test "pin slot is single occupancy and replaces atomically" {
    var machine: Machine = .{};
    try std.testing.expectEqual(@as(?u64, null), machine.pinned);
    try std.testing.expectEqual(PinResult{ .pinned = null }, machine.pin(10));
    try std.testing.expectEqual(@as(?u64, 10), machine.pinned);
    try std.testing.expectEqual(PinResult.already_pinned, machine.pin(10));
    try std.testing.expectEqual(PinResult{ .pinned = 10 }, machine.pin(20));
    try std.testing.expectEqual(@as(?u64, 20), machine.pinned);
}

test "successful pin hides every seat" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    _ = machine.ensureSeat(1);
    _ = machine.ensureSeat(2);
    try std.testing.expectEqual(SetShownResult.changed, machine.setShown(1, true, null));
    try std.testing.expectEqual(SetShownResult.changed, machine.setShown(2, true, null));
    try std.testing.expect(machine.anyShown());
    // Replacing the pinned window hides both seats again.
    _ = machine.pin(20);
    try std.testing.expect(!machine.anyShown());
    try std.testing.expect(!machine.isShown(1));
    try std.testing.expect(!machine.isShown(2));
}

test "show remembers prior focus and hide consumes it" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    try std.testing.expectEqual(SetShownResult.changed, machine.setShown(1, true, 42));
    try std.testing.expectEqual(@as(?u64, 42), machine.seats[machine.seatIndex(1).?].restore);
    // Showing again is a no-op and does not clobber the restore hint.
    try std.testing.expectEqual(SetShownResult.unchanged, machine.setShown(1, true, 99));
    try std.testing.expectEqual(@as(?u64, 42), machine.takeRestore(1));
    try std.testing.expectEqual(@as(?u64, null), machine.takeRestore(1));
    try std.testing.expectEqual(SetShownResult.changed, machine.setShown(1, false, null));
    try std.testing.expectEqual(SetShownResult.unchanged, machine.setShown(1, false, null));
}

test "showing the pinned window itself stores no restore hint" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    _ = machine.setShown(1, true, 10);
    try std.testing.expectEqual(@as(?u64, null), machine.takeRestore(1));
}

test "show and toggle without a pinned window have no effect" {
    var machine: Machine = .{};
    try std.testing.expectEqual(SetShownResult.no_window, machine.setShown(1, true, null));
    try std.testing.expectEqual(SetShownResult.no_window, machine.toggle(1, null));
    try std.testing.expect(!machine.isShown(1));
    _ = machine.pin(10);
    try std.testing.expectEqual(SetShownResult.changed, machine.toggle(1, null));
    try std.testing.expect(machine.isShown(1));
    try std.testing.expectEqual(SetShownResult.changed, machine.toggle(1, null));
    try std.testing.expect(!machine.isShown(1));
}

test "unpin clears the slot and hides every seat" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    _ = machine.setShown(1, true, 42);
    try std.testing.expectEqual(@as(?u64, 10), machine.unpin());
    try std.testing.expectEqual(@as(?u64, null), machine.pinned);
    try std.testing.expect(!machine.isShown(1));
    try std.testing.expectEqual(@as(?u64, null), machine.unpin());
}

test "lock hides every seat but preserves the slot" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    _ = machine.setShown(1, true, 42);
    _ = machine.setShown(2, true, 43);
    machine.lock();
    try std.testing.expect(!machine.anyShown());
    try std.testing.expectEqual(@as(?u64, 10), machine.pinned);
    try std.testing.expectEqual(@as(?u64, null), machine.takeRestore(1));
    // Unlock never re-shows; the next show captures a fresh restore hint.
    try std.testing.expectEqual(SetShownResult.changed, machine.setShown(1, true, 50));
    try std.testing.expectEqual(@as(?u64, 50), machine.takeRestore(1));
}

test "seats are independent and removable" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    _ = machine.setShown(1, true, null);
    try std.testing.expect(machine.isShown(1));
    try std.testing.expect(!machine.isShown(2));
    try std.testing.expectEqual(@as(?u64, 1), machine.firstShownSeat());
    machine.removeSeat(1);
    try std.testing.expect(!machine.isShown(1));
    try std.testing.expectEqual(@as(?u64, null), machine.firstShownSeat());
    _ = machine.setShown(2, true, null);
    try std.testing.expectEqual(@as(?u64, 2), machine.firstShownSeat());
}

test "seat table exhaustion degrades to hidden" {
    var machine: Machine = .{};
    _ = machine.pin(10);
    var id: u64 = 1;
    while (id <= max_seats) : (id += 1) {
        try std.testing.expect(machine.ensureSeat(id) != null);
    }
    try std.testing.expectEqual(@as(?*Seat, null), machine.ensureSeat(max_seats + 1));
    try std.testing.expectEqual(SetShownResult.unchanged, machine.setShown(max_seats + 1, true, null));
}
