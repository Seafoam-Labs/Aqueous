// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! The pinboard: a session-global slot holding exactly one pinned window and
//! per-seat overlay visibility.
//!
//! While pinned, a window is detached from its home workspace's layout (the
//! integrated policy snapshot skips it) but keeps its workspace membership for
//! ext-workspace and foreign-toplevel reporting. While shown for a seat, the
//! window renders above the workspace content of the seat's focused output and
//! takes keyboard focus for that seat; while hidden it is not rendered
//! anywhere. Transition rules live in the pure `pinboard_model.zig` machine;
//! this file owns the live window/seat/focus effects and protocol notifications.

const Pinboard = @This();

const std = @import("std");
const server = &@import("main.zig").server;
const util = @import("util.zig");
const model = @import("pinboard_model.zig");
const Window = @import("Window.zig");
const Workspace = @import("Workspace.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");

pub const UnpinReason = model.UnpinReason;
pub const HideReason = model.HideReason;
pub const RejectReason = model.RejectReason;

pub const PinError = error{ NoWindow, Unmanaged, Locked };

machine: model.Machine = .{},
/// Workspace the pinned window belonged to when pinned. Tracked through
/// recovery moves (see Window.assignWorkspace/detachWorkspace) so it never
/// dangles; null when the window lost its workspace while pinned.
home_workspace: ?*Workspace = null,
/// Layout geometry captured at pin time, restored on unpin and used as the
/// overlay position (clamped into the showing output) while shown.
remembered: struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 } = .{},

pub fn pinnedWindow(pinboard: *const Pinboard) ?*Window {
    const handle = pinboard.machine.pinned orelse return null;
    const ref: Window.Ref = @bitCast(handle);
    return ref.get();
}

pub fn isPinnedHandle(pinboard: *const Pinboard, handle: u64) bool {
    return pinboard.machine.pinned == handle;
}

pub fn isShown(pinboard: *const Pinboard, seat: *const Seat) bool {
    return pinboard.machine.isShown(@intFromPtr(seat));
}

/// Whether the currently focused window is the pinned window with the overlay
/// shown on some seat. The integrated policy uses this to keep focus on the
/// detached window instead of running workspace focus replacement.
pub fn focusedIsShown(pinboard: *const Pinboard, focused: ?u64) bool {
    const handle = focused orelse return false;
    return pinboard.machine.pinned == handle and pinboard.machine.anyShown();
}

pub fn seatByName(name: ?[]const u8) ?*Seat {
    var it = server.input_manager.seats.iterator(.forward);
    if (name == null or name.?.len == 0) return it.next();
    while (it.next()) |seat| {
        if (std.mem.eql(u8, name.?, std.mem.span(seat.wlr_seat.name))) return seat;
    }
    return null;
}

/// Pin a mapped, managed window. Replaces any current occupant (reason
/// replaced) and leaves the overlay hidden on every seat.
pub fn pin(pinboard: *Pinboard, window: *Window) PinError!void {
    if (server.lock_manager.state != .unlocked) return error.Locked;
    if (window.state != .mapped) return error.NoWindow;
    switch (window.impl) {
        .toplevel => {},
        .xwayland => |xwindow| {
            if (xwindow.xsurface.override_redirect) return error.Unmanaged;
        },
        .destroying => return error.Unmanaged,
    }
    const handle: u64 = @bitCast(window.ref);
    if (pinboard.machine.pinned == handle) return;

    // Hide seats showing the previous occupant first so focus restore and
    // hidden events land before unpinned(replaced), matching the protocol's
    // ordering guarantee.
    pinboard.hideAllSeats(.request);
    const replaced = pinboard.machine.pin(handle);
    switch (replaced) {
        .pinned => |old_handle| {
            if (old_handle) |old| {
                const old_ref: Window.Ref = @bitCast(old);
                if (old_ref.get()) |old_window| pinboard.releaseWindow(old_window, .replaced);
            }
        },
        .already_pinned => unreachable,
    }

    pinboard.home_workspace = window.workspace;
    pinboard.remembered = .{
        .x = window.box.x,
        .y = window.box.y,
        .width = window.box.width,
        .height = window.box.height,
    };
    window.pinboard.pinned = true;
    // The overlay renders at the window's own geometry, never fullscreen.
    if (window.wm_requested.fullscreen != null) {
        server.aqueous.api.clearFullscreen(@bitCast(window.ref));
    }
    server.aqueous.cancelOverview();
    server.wm.dirtyWindowing();
    server.pinboard_protocol.notifyPinned(window);
}

pub fn unpin(pinboard: *Pinboard, reason: UnpinReason) void {
    const window = pinboard.pinnedWindow() orelse return;
    pinboard.hideAllSeats(.request);
    _ = pinboard.machine.unpin();
    pinboard.releaseWindow(window, reason);
    pinboard.home_workspace = null;
    pinboard.remembered = .{};
    server.wm.dirtyWindowing();
}

/// Return a released window to its home workspace layout at its remembered
/// geometry and notify protocol clients. Skipped for window_closed: the
/// window is on its way out and must not be re-arranged.
fn releaseWindow(pinboard: *Pinboard, window: *Window, reason: UnpinReason) void {
    window.pinboard.pinned = false;
    if (reason != .window_closed) {
        if (pinboard.home_workspace) |home| {
            if (window.workspace != home) window.setWorkspace(home);
        }
        const handle: u64 = @bitCast(window.ref);
        if (server.aqueous.window_states.get(handle)) |state| {
            if (state.presentation == .floating and
                pinboard.remembered.width > 0 and pinboard.remembered.height > 0)
            {
                state.floating_geometry = .{
                    .x = pinboard.remembered.x,
                    .y = pinboard.remembered.y,
                    .width = pinboard.remembered.width,
                    .height = pinboard.remembered.height,
                };
            }
        }
    }
    server.pinboard_protocol.notifyUnpinned(window, reason);
}

pub fn setShown(pinboard: *Pinboard, seat: *Seat, shown: bool) void {
    // While locked the overlay is hidden on every seat and stays hidden;
    // visibility requests are ignored until unlock (which never re-shows).
    if (server.lock_manager.state != .unlocked) return;
    if (!shown) {
        pinboard.hideSeat(seat, .request);
        return;
    }
    const focused: ?u64 = switch (seat.focused) {
        .window => |window| @bitCast(window.ref),
        else => null,
    };
    const result = pinboard.machine.setShown(@intFromPtr(seat), true, focused);
    if (result != .changed) return;
    const window = pinboard.pinnedWindow() orelse unreachable;
    server.aqueous.cancelOverview();
    const prior_output = seat.selected_output;
    seat.policyRequestFocus(@bitCast(window.ref));
    seat.wm_requested.follow_focus = server.aqueous.config.wm.input.mouse_follows_focus;
    // The overlay renders on the seat's focused output, not on the pinned
    // window's home output. Seat.focus keeps this selection for pinned
    // windows; restore it here as well for the pre-commit transaction view.
    seat.selected_output = prior_output;
    server.pinboard_protocol.notifyShown(seat);
    server.wm.dirtyWindowing();
}

pub fn toggle(pinboard: *Pinboard, seat: *Seat) void {
    if (pinboard.isShown(seat)) {
        pinboard.hideSeat(seat, .request);
    } else {
        pinboard.setShown(seat, true);
    }
}

pub fn hideAllSeats(pinboard: *Pinboard, reason: HideReason) void {
    var it = server.input_manager.seats.iterator(.forward);
    while (it.next()) |seat| pinboard.hideSeat(seat, reason);
}

fn hideSeat(pinboard: *Pinboard, seat: *Seat, reason: HideReason) void {
    const id = @intFromPtr(seat);
    if (!pinboard.machine.isShown(id)) return;
    const restore = pinboard.machine.takeRestore(id);
    _ = pinboard.machine.setShown(id, false, null);
    if (reason == .request) pinboard.restoreFocus(seat, restore);
    server.pinboard_protocol.notifyHidden(seat, reason);
    server.wm.dirtyWindowing();
}

/// Restore the pre-show focus when it is still a live window on the seat's
/// active workspace; otherwise fall back to compositor focus policy (the
/// manage cycle's workspace focus replacement).
fn restoreFocus(pinboard: *Pinboard, seat: *Seat, restore: ?u64) void {
    _ = pinboard;
    if (restore) |handle| {
        const ref: Window.Ref = @bitCast(handle);
        if (ref.get()) |window| {
            if (window.state == .mapped and !window.pinboard.pinned) {
                if (window.workspace) |workspace| {
                    if (workspace.isActive() and
                        (seat.selected_output == null or seat.selected_output == workspace.output))
                    {
                        seat.policyRequestFocus(handle);
                        seat.wm_requested.follow_focus = false;
                        // Keep the manage cycle from replacing an explicit
                        // restore: the hidden pinned window is not a policy
                        // focus candidate, so replacement would otherwise
                        // overwrite this request.
                        if (seat == server.input_manager.defaultSeat()) {
                            server.aqueous.requested_stack_focus = handle;
                        }
                        return;
                    }
                }
            }
        }
    }
    seat.policyClearFocus();
}

/// Session lock hides the overlay on every seat without touching the pin slot
/// and without focus restore (the lock surface owns focus). Unlock never
/// re-shows.
pub fn onLock(pinboard: *Pinboard) void {
    var it = server.input_manager.seats.iterator(.forward);
    while (it.next()) |seat| {
        const id = @intFromPtr(seat);
        if (!pinboard.machine.isShown(id)) continue;
        _ = pinboard.machine.setShown(id, false, null);
        server.pinboard_protocol.notifyHidden(seat, .session_locked);
    }
    server.wm.dirtyWindowing();
}

/// Called from Window.unmap before the foreign-toplevel handle is destroyed so
/// unpinned(window_closed) reaches clients first.
pub fn windowClosed(pinboard: *Pinboard, window: *Window) void {
    if (pinboard.machine.pinned != @as(u64, @bitCast(window.ref))) return;
    pinboard.unpin(.window_closed);
}

/// Final ownership boundary: a Window allocation is about to disappear. The
/// unmap hook normally unpinned already; clear any residual slot state without
/// protocol events (the handle is gone).
pub fn forgetDestroyed(pinboard: *Pinboard, window: *Window) void {
    if (pinboard.machine.pinned != @as(u64, @bitCast(window.ref))) return;
    _ = pinboard.machine.unpin();
    pinboard.home_workspace = null;
    pinboard.remembered = .{};
    server.wm.dirtyWindowing();
}

pub fn seatDestroyed(pinboard: *Pinboard, seat: *Seat) void {
    pinboard.machine.removeSeat(@intFromPtr(seat));
}

/// A seat which lost its last output cannot show the overlay.
pub fn outputLost(pinboard: *Pinboard, seat: *Seat) void {
    if (seat.selected_output != null) return;
    pinboard.hideSeat(seat, .seat_inactive);
}

/// The seat's focused output changed while shown; re-render on the new output.
pub fn seatOutputChanged(pinboard: *Pinboard, seat: *Seat) void {
    if (pinboard.isShown(seat)) server.wm.dirtyRendering();
}

/// Keep the remembered home workspace following recovery moves so it never
/// dangles. Called from Window.assignWorkspace/detachWorkspace.
pub fn followWorkspace(pinboard: *Pinboard, window: *Window, old: ?*Workspace, new: ?*Workspace) void {
    if (!window.pinboard.pinned) return;
    if (pinboard.home_workspace != old) return;
    pinboard.home_workspace = new;
}

fn renderTarget(pinboard: *const Pinboard) ?*Output {
    var it = server.input_manager.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (!pinboard.machine.isShown(@intFromPtr(seat))) continue;
        const output = seat.selected_output orelse continue;
        if (!output.policyExposed()) continue;
        const box = output.policyFullBox();
        if (box.width <= 0 or box.height <= 0) continue;
        return output;
    }
    return null;
}

/// Apply the pinned window's rendering contract for this transaction. Called
/// from WindowManager.renderStart under every policy: the integrated layout
/// skips pinned windows, and an external WM's placement is overridden here so
/// pin/hide/show stay compositor-owned.
pub fn applyToRender(pinboard: *Pinboard) void {
    const window = pinboard.pinnedWindow() orelse return;
    if (window.state != .mapped) return;
    const border = server.aqueous.config.layout.layoutOptions(.floating).border;
    const corner_radius = server.aqueous.config.wm.corner_radius;
    if (pinboard.renderTarget()) |output| {
        const box = output.policyFullBox();
        var width = window.box.width;
        var height = window.box.height;
        if (width <= 0 or height <= 0) {
            width = @intCast(window.rendering_scheduled.width);
            height = @intCast(window.rendering_scheduled.height);
        }
        var x = pinboard.remembered.x;
        var y = pinboard.remembered.y;
        if (width > 0 and height > 0) {
            // Clamp into the output without forcing a resize; a window larger
            // than the output is centered on the overflow axis.
            x = if (width >= box.width)
                box.x + @divTrunc(box.width - width, 2)
            else
                std.math.clamp(x, box.x, box.x + box.width - width);
            y = if (height >= box.height)
                box.y + @divTrunc(box.height - height, 2)
            else
                std.math.clamp(y, box.y, box.y + box.height - height);
        } else {
            x = box.x;
            y = box.y;
        }
        window.policyApplyPlacement(
            x,
            y,
            width,
            height,
            output.scheduled.scale,
            box.x,
            box.y,
            null,
            true,
            @intCast(@max(0, border.width)),
            border.focused,
            corner_radius,
            false,
            false,
        );
    } else {
        // Hidden everywhere: keep the remembered geometry so focus/suspension
        // bookkeeping stays stable, but render nothing.
        window.policyApplyPlacement(
            pinboard.remembered.x,
            pinboard.remembered.y,
            window.box.width,
            window.box.height,
            1,
            0,
            0,
            null,
            false,
            0,
            0,
            0,
            false,
            false,
        );
    }
}
