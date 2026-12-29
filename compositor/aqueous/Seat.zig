// SPDX-FileCopyrightText: © 20206 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const Seat = @This();

const build_options = @import("build_options");
const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const wlr = @import("wlroots");
const wayland = @import("wayland");
const wl = wayland.server.wl;
const aqueous = wayland.server.aqueous;
const xkb = @import("xkbcommon");

const server = &@import("main.zig").server;
const util = @import("util.zig");

const Cursor = @import("Cursor.zig");
const DragIcon = @import("DragIcon.zig");
const InputDevice = @import("InputDevice.zig");
const InputManager = @import("InputManager.zig");
const InputRelay = @import("InputRelay.zig");
const Keyboard = @import("Keyboard.zig");
const KeyboardGroup = @import("KeyboardGroup.zig");
const Gesture = @import("wm/input/gestures.zig");
const Wheel = @import("wm/input/wheel.zig");
const LayerShellSeat = @import("LayerShellSeat.zig");
const LayerSurface = @import("LayerSurface.zig");
const LockSurface = @import("LockSurface.zig");
const Output = @import("Output.zig");
const PointerBinding = @import("PointerBinding.zig");
const PointerConstraint = @import("PointerConstraint.zig");
const ShellSurface = @import("ShellSurface.zig");
const Tablet = @import("Tablet.zig");
const Window = @import("Window.zig");
const XkbBinding = @import("XkbBinding.zig");
const XkbBindingsSeat = @import("XkbBindingsSeat.zig");
const XwaylandOverrideRedirect = @import("XwaylandOverrideRedirect.zig");

const log = std.log.scoped(.input);

pub const Event = union(enum) {
    keyboard_key: struct {
        keyboard: *Keyboard,
        key: wlr.Keyboard.event.Key,
    },
    keyboard_modifiers: struct {
        keyboard: *Keyboard,
        modifiers: wlr.Keyboard.Modifiers,
    },
    /// This event is really just for virtual keyboards, which set their own keymaps.
    keyboard_keymap: struct {
        keyboard: *Keyboard,
        keymap: *xkb.Keymap,
    },

    pointer_motion_relative: PointerMotionRelative,
    pointer_motion_absolute: PointerMotionAbsolute,
    pointer_button: PointerButton,
    pointer_axis: PointerAxis,
    pointer_frame: void,

    pointer_swipe_begin: PointerSwipeBegin,
    pointer_swipe_update: PointerSwipeUpdate,
    pointer_swipe_end: PointerSwipeEnd,

    pointer_pinch_begin: PointerPinchBegin,
    pointer_pinch_update: PointerPinchUpdate,
    pointer_pinch_end: PointerPinchEnd,

    pointer_hold_begin: PointerHoldBegin,
    pointer_hold_end: PointerHoldEnd,

    pub const PointerMotionRelative = struct {
        mapping: wlr.Box,
        generation: u64,
        time_msec: u32,
        delta_x: f64,
        delta_y: f64,
        unaccel_dx: f64,
        unaccel_dy: f64,
    };
    pub const PointerMotionAbsolute = struct {
        mapping: wlr.Box,
        generation: u64,
        time_msec: u32,
        x: f64,
        y: f64,
    };
    pub const PointerButton = struct {
        time_msec: u32,
        button: u32,
        state: wl.Pointer.ButtonState,
    };
    pub const PointerAxis = struct {
        time_msec: u32,
        source: wl.Pointer.AxisSource,
        orientation: wl.Pointer.Axis,
        relative_direction: wl.Pointer.AxisRelativeDirection,
        delta: f64,
        delta_discrete: i32,
        delta_discrete_raw: i32,
    };

    pub const PointerSwipeBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerSwipeUpdate = struct {
        time_msec: u32,
        fingers: u32,
        dx: f64,
        dy: f64,
    };
    pub const PointerSwipeEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };

    pub const PointerPinchBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerPinchUpdate = struct {
        time_msec: u32,
        fingers: u32,
        dx: f64,
        dy: f64,
        scale: f64,
        rotation: f64,
    };
    pub const PointerPinchEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };
    pub const PointerHoldBegin = struct {
        time_msec: u32,
        fingers: u32,
    };
    pub const PointerHoldEnd = struct {
        time_msec: u32,
        cancelled: bool,
    };
};

pub const Focus = union(enum) {
    none,
    window: *Window,
    shell_surface: *ShellSurface,
    override_redirect: if (build_options.xwayland) *XwaylandOverrideRedirect else noreturn,
    lock_surface: *LockSurface,
    layer_surface: *LayerSurface,

    pub fn surface(target: Focus) ?*wlr.Surface {
        return switch (target) {
            .window => |window| window.rootSurface(),
            .shell_surface => |shell_surface| shell_surface.surface,
            .override_redirect => |override_redirect| override_redirect.xsurface.surface,
            .lock_surface => |lock_surface| lock_surface.wlr_lock_surface.surface,
            .layer_surface => |layer_surface| layer_surface.wlr_layer_surface.surface,
            .none => null,
        };
    }
};

pub fn policyFocusedHandle(seat: *const Seat) ?u64 {
    return switch (seat.focused) {
        .window => |window| @bitCast(window.ref),
        else => null,
    };
}

pub fn xwaylandKeyboardGrabActive(seat: *const Seat) bool {
    const surface = seat.xwayland_keyboard_grab_surface orelse return false;
    return server.lock_manager.state == .unlocked and
        seat.xwayland_keyboard_grab != null and
        seat.wlr_seat.keyboard_state.grab == seat.xwayland_keyboard_grab.? and
        seat.wlr_seat.keyboard_state.focused_surface == surface;
}

const PointerWarp = struct { x: i32, y: i32 };

pub fn cancelFocusWarp(seat: *Seat) void {
    seat.wm_requested.follow_focus = false;
    seat.focus_warp = null;
    seat.output_warp = null;
}

pub fn policyRequestFocus(seat: *Seat, handle: u64) void {
    seat.cancelFocusWarp();
    seat.modal_focus_origin = null;
    const ref: Window.Ref = @bitCast(Window.resolveModalHandle(handle));
    if (ref.get()) |window| {
        seat.modal_focus_origin = .{ .requested = @bitCast(handle), .resolved = ref };
        // A pinned window renders on the showing seat's focused output, not
        // on its home workspace's output; the pinboard owns the selection.
        if (!window.pinboard.pinned) {
            if (window.workspace) |workspace| {
                seat.selected_output = workspace.output;
                seat.selected_output_from_pointer = false;
            }
        }
        seat.wm_requested.focus = .{ .window = ref };
    }
}

pub fn policyClearFocus(seat: *Seat) void {
    seat.cancelFocusWarp();
    seat.modal_focus_origin = null;
    seat.wm_requested.focus = .clear;
}

pub fn policySelectOutput(seat: *Seat, output: *Output) void {
    defer server.shell_manager.dirty();
    seat.selected_output = output;
    seat.selected_output_from_pointer = false;
    server.pinboard.seatOutputChanged(seat);
}

/// Select an output from physical pointer motion. Unlike an explicit selection,
/// this is an action target only and must not drive manage-cycle focus
/// restoration to one of the output's windows.
pub fn policySelectOutputFromPointer(seat: *Seat, output: *Output) void {
    defer server.shell_manager.dirty();
    seat.selected_output = output;
    seat.selected_output_from_pointer = true;
    server.pinboard.seatOutputChanged(seat);
}

pub fn policyForgetOutput(seat: *Seat, output: *Output) void {
    defer server.shell_manager.dirty();
    if (seat.selected_output == output) {
        seat.selected_output = null;
        seat.selected_output_from_pointer = false;
        server.pinboard.outputLost(seat);
    }
}

wlr_seat: *wlr.Seat,

link: wl.list.Link,

destroying: bool = false,

/// Output targeted by keyboard-driven output/workspace actions. This remains
/// set when keyboard surface focus is cleared on an empty output.
selected_output: ?*Output = null,

/// True when `selected_output` was last set by physical pointer motion.
/// Pointer-derived selections are action targets only; they must not drive
/// focus restoration in the manage cycle.
selected_output_from_pointer: bool = false,

object: ?*aqueous.SeatV1 = null,
layer_shell: LayerShellSeat = .{},
xkb_bindings_seat: XkbBindingsSeat = .{},

event_queue: std.Deque(Event),
gesture: Gesture.State = .{},
wheel: Wheel.State = .{},

/// State to be sent to the wm in the next manage sequence.
wm_scheduled: struct {
    /// The window entered/hovered by the pointer, if any
    hovered: ?Window.Ref = null,
    /// The window clicked on, touched, etc.
    interaction: union(enum) {
        none,
        window: Window.Ref,
        shell_surface: *ShellSurface,
    } = .none,
    op_release: bool = false,
} = .{},

/// State sent to the wm in the latest manage sequence.
wm_sent: struct {
    /// The window entered/hovered by the pointer, if any
    hovered: ?Window.Ref = null,
    x: i32 = 0,
    y: i32 = 0,
} = .{},
link_sent: wl.list.Link,

/// Windowing state requested by the wm.
wm_requested: struct {
    focus: union(enum) {
        none,
        clear,
        window: Window.Ref,
        shell_surface: *ShellSurface,
    } = .none,
    op: union(enum) {
        none,
        start_pointer,
        end,
    } = .none,
    pointer_warp: ?PointerWarp = null,
    follow_focus: bool = false,
} = .{},

/// Resolved after scene geometry and stacking have committed.
focus_warp: ?Window.Ref = null,
/// Retain the authorized target while a modal redirect waits for a manage
/// transaction, so destruction/unset can fall back to the original parent.
modal_focus_origin: ?struct { requested: Window.Ref, resolved: Window.Ref } = null,
output_warp: ?PointerWarp = null,

xkb_bindings: wl.list.Head(XkbBinding, .link),
pointer_bindings: wl.list.Head(PointerBinding, .link),

/// Multiple physical mice are handled by the same Cursor
cursor: Cursor,

op: ?struct {
    sent_release: bool = false,
    input: enum {
        pointer,
    },
    /// Coordinates of the cursor/touch point/etc. at the start of the operation.
    start_x: i32,
    start_y: i32,
    x: i32,
    y: i32,
} = null,

relay: InputRelay,

keyboard_groups: wl.list.Head(KeyboardGroup, .link),

focused: Focus = .none,

/// Effective target and wlroots grab selected by
/// zwp_xwayland_keyboard_grab_v1. Logical WM focus remains independent.
xwayland_keyboard_grab_surface: ?*wlr.Surface = null,
xwayland_keyboard_grab: ?*wlr.Seat.KeyboardGrab = null,

/// The currently in progress drag operation type.
drag: enum {
    none,
    pointer,
    touch,
} = .none,

request_set_selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) = .init(handleRequestSetSelection),
toplevel_drag: @import("XdgToplevelDragManager.zig").Operation = .{},
request_start_drag: wl.Listener(*wlr.Seat.event.RequestStartDrag) = .init(handleRequestStartDrag),
start_drag: wl.Listener(*wlr.Drag) = .init(handleStartDrag),
drag_destroy: wl.Listener(*wlr.Drag) = .init(handleDragDestroy),
request_set_primary_selection: wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection) = .init(handleRequestSetPrimarySelection),

pub fn create(name: [*:0]const u8) !void {
    const seat = try util.gpa.create(Seat);
    errdefer util.gpa.destroy(seat);

    // Empirically, this limit is not hit in practice unless the window manager hangs.
    // TODO have better reasoning for choosing this capacity.
    var event_queue: std.Deque(Event) = try .initCapacity(util.gpa, 1024);
    errdefer event_queue.deinit(util.gpa);

    seat.* = .{
        .wlr_seat = try wlr.Seat.create(server.wl_server, name),
        .event_queue = event_queue,
        .link = undefined,
        .link_sent = undefined,
        .xkb_bindings = undefined,
        .pointer_bindings = undefined,
        .cursor = undefined,
        .relay = undefined,
        .keyboard_groups = undefined,
    };
    seat.wlr_seat.data = seat;

    server.input_manager.seats.append(seat);
    seat.link_sent.init();
    server.wm.dirtyWindowing();

    seat.xkb_bindings.init();
    seat.pointer_bindings.init();

    try seat.cursor.init(seat);
    seat.relay.init();

    seat.keyboard_groups.init();

    seat.wlr_seat.events.request_set_selection.add(&seat.request_set_selection);
    seat.wlr_seat.events.request_start_drag.add(&seat.request_start_drag);
    seat.wlr_seat.events.start_drag.add(&seat.start_drag);
    seat.wlr_seat.events.request_set_primary_selection.add(&seat.request_set_primary_selection);
}

pub fn destroy(seat: *Seat) void {
    server.window_switcher.removeSeat(seat);
    server.pinboard.seatDestroyed(seat);
    server.pinboard_protocol.seatDestroyed(seat);
    seat.toplevel_drag.cancel();
    seat.makeInert();

    while (seat.event_queue.popFront()) |event| {
        switch (event) {
            .keyboard_key => |data| data.keyboard.dropEvent(),
            .keyboard_modifiers => |data| data.keyboard.dropEvent(),
            .keyboard_keymap => |data| {
                data.keyboard.dropEvent();
                data.keymap.unref();
            },
            .pointer_motion_relative,
            .pointer_motion_absolute,
            .pointer_button,
            .pointer_axis,
            .pointer_frame,
            .pointer_swipe_begin,
            .pointer_swipe_update,
            .pointer_swipe_end,
            .pointer_pinch_begin,
            .pointer_pinch_update,
            .pointer_pinch_end,
            .pointer_hold_begin,
            .pointer_hold_end,
            => {},
        }
    }

    {
        var it = server.input_manager.devices.iterator(.forward);
        while (it.next()) |device| {
            if (device.seat == seat) {
                device.assignToSeat(server.input_manager.defaultSeat());
            }
        }
    }
    {
        var it = server.input_manager.devices.iterator(.forward);
        while (it.next()) |device| assert(device.seat != seat);
    }
    assert(seat.keyboard_groups.empty());

    seat.link.remove();
    seat.link_sent.remove();

    seat.event_queue.deinit(util.gpa);
    seat.toplevel_drag.deinit();
    seat.cursor.deinit();

    seat.request_set_selection.link.remove();
    seat.request_start_drag.link.remove();
    seat.start_drag.link.remove();
    if (seat.drag != .none) seat.drag_destroy.link.remove();
    seat.request_set_primary_selection.link.remove();

    seat.wlr_seat.destroy();
    util.gpa.destroy(seat);
}

pub fn queueEvent(seat: *Seat, event: Event) !void {
    seat.handleActivity();

    seat.event_queue.pushBackBounded(event) catch {
        log.err("dropping {s} event, no space in event queue", .{@tagName(event)});
        return error.QueueFull;
    };

    if (server.wm.state == .idle) {
        seat.processEvents();
    }
}

/// Consume the currently queued burst of pointer motion as one interactive WM
/// update. Each event still reaches wl_pointer/relative-pointer in order, but
/// the integrated policy's floating geometry is left at the newest cursor
/// position before the pending manage transaction begins. Pointer buttons and
/// axes are never crossed, preserving press/release ordering.
fn processInteractiveMotionBatch(seat: *Seat, first: Event) void {
    var event = first;
    while (true) {
        switch (event) {
            .pointer_motion_relative => |ev| seat.cursor.processMotionRelative(&ev),
            .pointer_motion_absolute => |ev| seat.cursor.processMotionAbsolute(&ev),
            .pointer_frame => seat.cursor.notifyFrame(),
            else => unreachable,
        }

        const queued = seat.event_queue.front() orelse return;
        switch (queued) {
            .pointer_motion_relative, .pointer_motion_absolute, .pointer_frame => {
                event = seat.event_queue.popFront().?;
            },
            else => return,
        }
    }
}

fn processAxis(seat: *Seat, event: *const Event.PointerAxis) void {
    const axis: Wheel.NavigationAxis = switch (event.orientation) {
        .vertical_scroll => .vertical,
        .horizontal_scroll => .horizontal,
        else => {
            seat.wheel.reset();
            seat.cursor.processAxis(event);
            return;
        },
    };
    const source: ?Wheel.Source = switch (event.source) {
        .wheel => .wheel,
        .finger => .finger,
        else => null,
    };
    if (source) |wheel_source| {
        const modifiers: u32 = if (seat.wlr_seat.getKeyboard()) |keyboard|
            @bitCast(keyboard.getModifiers())
        else
            0;
        const value = if (wheel_source == .wheel) @as(f64, @floatFromInt(event.delta_discrete_raw)) else event.delta;
        const direction = Wheel.Direction.fromAxis(axis, value < 0);
        // A finger stop follows the consumer of the preceding sequence. An
        // unbound direction still needs its stop even if the opposite is bound.
        const bound = if (value == 0) seat.wheel.captured(axis) else server.aqueous.wheelBindingVerb(seat, direction, modifiers) != null;
        if (bound) {
            const steps = seat.wheel.update(axis, wheel_source, event.time_msec, event.delta, event.delta_discrete_raw);
            if (steps != 0) server.aqueous.handleWheel(seat, direction, modifiers, @abs(steps));
            return;
        }
    }

    seat.wheel.resetAxis(axis);
    seat.cursor.processAxis(event);
}

pub fn processEvents(seat: *Seat) void {
    assert(server.wm.state == .idle);

    // Only process events while there is no new state to be sent to the window manager.
    // The window manager might decide to change focus or redefine keyboard/pointer bindings
    // in response, which can affect further processing of events.
    while (!server.wm.scheduled.dirty) {
        assert(server.wm.state == .idle);

        const event = seat.event_queue.popFront() orelse break;

        if (server.aqueous.interactiveDragActive()) switch (event) {
            .pointer_motion_relative, .pointer_motion_absolute => {
                seat.processInteractiveMotionBatch(event);
                continue;
            },
            else => {},
        };

        const pg = server.input_manager.pointer_gestures;
        switch (event) {
            .keyboard_key => |ev| {
                seat.wheel.reset();
                ev.keyboard.processKey(&ev.key);
            },
            .keyboard_modifiers => |ev| {
                seat.wheel.reset();
                ev.keyboard.processModifiers(ev.modifiers);
            },
            .keyboard_keymap => |ev| ev.keyboard.processKeymap(ev.keymap),

            .pointer_motion_relative => |ev| seat.cursor.processMotionRelative(&ev),
            .pointer_motion_absolute => |ev| seat.cursor.processMotionAbsolute(&ev),
            .pointer_button => |ev| {
                seat.wheel.reset();
                seat.cursor.processButton(&ev);
            },
            .pointer_axis => |ev| seat.processAxis(&ev),
            .pointer_frame => seat.cursor.notifyFrame(),

            .pointer_swipe_begin => |ev| {
                seat.gesture.reset();
                const captured = server.aqueous.wantsGesture(.swipe, ev.fingers) and seat.gesture.beginSwipe(ev.fingers);
                if (!captured) {
                    seat.cursor.syncLegacyPosition(ev.time_msec);
                    pg.sendSwipeBegin(seat.wlr_seat, ev.time_msec, ev.fingers);
                }
            },
            .pointer_swipe_update => |ev| {
                if (!seat.gesture.updateSwipe(ev.dx, ev.dy)) pg.sendSwipeUpdate(seat.wlr_seat, ev.time_msec, ev.dx, ev.dy);
            },
            .pointer_swipe_end => |ev| {
                if (seat.gesture.swipeActive()) {
                    if (seat.gesture.endSwipe(ev.cancelled)) |gesture| server.aqueous.handleGesture(gesture);
                } else {
                    pg.sendSwipeEnd(seat.wlr_seat, ev.time_msec, ev.cancelled);
                }
            },

            .pointer_pinch_begin => |ev| {
                seat.gesture.reset();
                const captured = server.aqueous.wantsGesture(.pinch, ev.fingers) and seat.gesture.beginPinch(ev.fingers);
                if (!captured) {
                    seat.cursor.syncLegacyPosition(ev.time_msec);
                    pg.sendPinchBegin(seat.wlr_seat, ev.time_msec, ev.fingers);
                }
            },
            .pointer_pinch_update => |ev| {
                if (!seat.gesture.updatePinch(ev.scale)) pg.sendPinchUpdate(seat.wlr_seat, ev.time_msec, ev.dx, ev.dy, ev.scale, ev.rotation);
            },
            .pointer_pinch_end => |ev| {
                if (seat.gesture.pinchActive()) {
                    if (seat.gesture.endPinch(ev.cancelled)) |gesture| server.aqueous.handleGesture(gesture);
                } else {
                    pg.sendPinchEnd(seat.wlr_seat, ev.time_msec, ev.cancelled);
                }
            },

            .pointer_hold_begin => |ev| {
                seat.cursor.syncLegacyPosition(ev.time_msec);
                pg.sendHoldBegin(seat.wlr_seat, ev.time_msec, ev.fingers);
            },
            .pointer_hold_end => |ev| pg.sendHoldEnd(seat.wlr_seat, ev.time_msec, ev.cancelled),
        }
    }

    assert(server.wm.state == .idle);
}

pub fn manageStart(seat: *Seat) void {
    if (seat.destroying) {
        seat.destroy();
        return;
    }

    seat.layer_shell.manageStart();
    seat.xkb_bindings_seat.manageStart();

    if (server.wm.object) |wm_v1| {
        const new = seat.object == null;
        const seat_v1 = seat.object orelse blk: {
            assert(seat.op == null);
            assert(seat.layer_shell.object == null);
            assert(seat.xkb_bindings_seat.object == null);
            assert(seat.xkb_bindings.empty());
            assert(seat.pointer_bindings.empty());

            const seat_v1 = aqueous.SeatV1.create(wm_v1.getClient(), wm_v1.getVersion(), 0) catch {
                log.err("out of memory", .{});
                return; // try again next update
            };
            seat.object = seat_v1;

            seat_v1.setHandler(*Seat, handleRequest, handleDestroy, seat);
            wm_v1.sendSeat(seat_v1);

            seat.link_sent.remove();
            server.wm.sent.seats.append(seat);

            break :blk seat_v1;
        };
        errdefer comptime unreachable;

        if (new) {
            seat_v1.sendWlSeat(seat.wlr_seat.global.getName(seat_v1.getClient()));
        }

        if (new) {
            if (seat.wm_scheduled.hovered) |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendPointerEnter(window_v1);
                        seat.wm_sent.hovered = seat.wm_scheduled.hovered;
                    }
                }
            }
        } else if (seat.wm_scheduled.hovered != seat.wm_sent.hovered) {
            if (seat.wm_sent.hovered != null) {
                seat_v1.sendPointerLeave();
                seat.wm_sent.hovered = null;
            }
            if (seat.wm_scheduled.hovered) |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendPointerEnter(window_v1);
                        seat.wm_sent.hovered = seat.wm_scheduled.hovered;
                    }
                }
            }
        }

        {
            const x = math.lossyCast(i32, seat.cursor.wlr_cursor.x);
            const y = math.lossyCast(i32, seat.cursor.wlr_cursor.y);
            if (new or x != seat.wm_sent.x or y != seat.wm_sent.y) {
                if (seat_v1.getVersion() >= 2) {
                    seat_v1.sendPointerPosition(x, y);
                }
                seat.wm_sent.x = x;
                seat.wm_sent.y = y;
            }
        }

        switch (seat.wm_scheduled.interaction) {
            .none => {},
            .window => |ref| {
                if (ref.get()) |window| {
                    if (window.object) |window_v1| {
                        seat_v1.sendWindowInteraction(window_v1);
                    }
                }
            },
            .shell_surface => |shell_surface| {
                seat_v1.sendShellSurfaceInteraction(shell_surface.object);
            },
        }

        if (seat.op) |*op| {
            seat_v1.sendOpDelta(op.x - op.start_x, op.y - op.start_y);

            if (seat.wm_scheduled.op_release and !op.sent_release) {
                seat_v1.sendOpRelease();
                seat.wm_scheduled.op_release = false;
                op.sent_release = true;
            }
        }

        {
            var it = seat.xkb_bindings.iterator(.forward);
            while (it.next()) |binding| {
                switch (binding.wm_scheduled.state_change) {
                    .none => {},
                    .pressed => {
                        assert(!binding.sent_pressed);
                        binding.sent_pressed = true;
                        binding.object.sendPressed();
                    },
                    .stop_repeat => {
                        assert(binding.sent_pressed);
                        if (binding.object.getVersion() >= 2) {
                            binding.object.sendStopRepeat();
                        }
                    },
                    .released => {
                        assert(binding.sent_pressed);
                        binding.sent_pressed = false;
                        binding.object.sendReleased();
                    },
                }
                binding.wm_scheduled.state_change = .none;
            }
        }
        {
            var it = seat.pointer_bindings.iterator(.forward);
            while (it.next()) |binding| {
                switch (binding.wm_scheduled.state_change) {
                    .none => {},
                    .pressed => {
                        assert(!binding.sent_pressed);
                        binding.sent_pressed = true;
                        binding.object.sendPressed();
                    },
                    .released => {
                        assert(binding.sent_pressed);
                        binding.sent_pressed = false;
                        binding.object.sendReleased();
                    },
                }
                binding.wm_scheduled.state_change = .none;
            }
        }
    }
    // Ensure we don't store an interaction that happens while no window manager
    // is connected until a new window manager connects.
    seat.wm_scheduled.interaction = .none;
}

pub fn makeInert(seat: *Seat) void {
    if (seat.object) |seat_v1| {
        seat_v1.sendRemoved();
        seat_v1.setHandler(?*anyopaque, handleRequestInert, null, null);
        handleDestroy(seat_v1, seat);
    } else {
        assert(seat.op == null);
        assert(seat.layer_shell.object == null);
        assert(seat.xkb_bindings_seat.object == null);
        assert(seat.xkb_bindings.empty());
        assert(seat.pointer_bindings.empty());
    }
}

fn handleRequestInert(
    seat_v1: *aqueous.SeatV1,
    request: aqueous.SeatV1.Request,
    _: ?*anyopaque,
) void {
    if (request == .destroy) seat_v1.destroy();
}

fn handleDestroy(_: *aqueous.SeatV1, seat: *Seat) void {
    seat.object = null;
    seat.opEnd();

    seat.layer_shell.makeInert();
    seat.xkb_bindings_seat.makeInert();

    while (seat.xkb_bindings.first()) |binding| binding.destroy();
    while (seat.pointer_bindings.first()) |binding| binding.destroy();

    seat.object = null;
}

fn handleRequest(
    seat_v1: *aqueous.SeatV1,
    request: aqueous.SeatV1.Request,
    seat: *Seat,
) void {
    assert(seat.object == seat_v1);
    switch (request) {
        .destroy => {
            seat_v1.destroy();
        },
        .focus_window => |args| {
            if (!server.wm.ensureWindowing()) return;
            const data = args.window.getUserData() orelse return;
            const window: *Window = @ptrCast(@alignCast(data));
            seat.wm_requested.focus = .{ .window = window.ref };
        },
        .focus_shell_surface => |args| {
            if (!server.wm.ensureWindowing()) return;
            const data = args.shell_surface.getUserData() orelse return;
            const shell_surface: *ShellSurface = @ptrCast(@alignCast(data));
            seat.wm_requested.focus = .{ .shell_surface = shell_surface };
        },
        .clear_focus => seat.wm_requested.focus = .clear,

        .op_start_pointer => {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.op = .start_pointer;
        },
        .op_end => {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.op = .end;
        },
        .suppress_pointer_constraints => |args| {
            if (!server.wm.ensureWindowing()) return;
            seat.cursor.setConstraintsSuppressed(args.enable != 0);
        },
        .get_pointer_binding => |args| {
            PointerBinding.create(
                seat,
                seat_v1.getClient(),
                seat_v1.getVersion(),
                args.id,
                args.button,
                args.modifiers,
            ) catch {
                seat_v1.getClient().postNoMemory();
                log.err("out of memory", .{});
                return;
            };
        },
        .set_xcursor_theme => |args| {
            seat.cursor.setTheme(args.name, args.size) catch |err| switch (err) {
                error.OutOfMemory => {
                    seat_v1.getClient().postNoMemory();
                    log.err("out of memory", .{});
                    return;
                },
                error.InvalidTheme => {
                    log.warn("window manager requested an invalid xcursor theme", .{});
                    return;
                },
            };
        },
        .pointer_warp => |args| {
            if (!server.wm.ensureWindowing()) return;
            seat.wm_requested.pointer_warp = .{ .x = args.x, .y = args.y };
        },
    }
}

pub fn manageFinish(seat: *Seat) void {
    defer seat.cursor.finishPendingButton();
    defer seat.modal_focus_origin = null;
    seat.xkb_bindings_seat.manageFinish();

    if (server.lock_manager.state != .unlocked) {
        seat.cancelFocusWarp();
        seat.wm_requested.pointer_warp = null;
        return;
    }
    const previous_focus = seat.policyFocusedHandle();
    // Revalidate deferred requests, and react to immediate dialog hints only
    // within the currently focused group. Non-window focus/grabs retain control.
    if (server.aqueous.mode.runsInternal() and seat.layer_shell.sent.focus == .none and
        seat.wlr_seat.keyboard_state.grab == seat.wlr_seat.keyboard_state.default_grab)
    {
        const target: ?Window.Ref = switch (seat.wm_requested.focus) {
            .window => |ref| blk: {
                if (seat.modal_focus_origin) |origin| {
                    if (@as(u64, @bitCast(ref)) == @as(u64, @bitCast(origin.resolved))) {
                        if (origin.requested.get()) |window| {
                            if (window.state == .mapped) break :blk origin.requested;
                        }
                    }
                }
                break :blk ref;
            },
            .none => if (seat.focused == .window) seat.focused.window.ref else null,
            else => null,
        };
        if (target) |ref| {
            const resolved: Window.Ref = @bitCast(Window.resolveModalHandle(@bitCast(ref)));
            if (seat.wm_requested.focus == .window or
                @as(u64, @bitCast(resolved)) != @as(u64, @bitCast(ref)))
            {
                seat.wm_requested.focus = .{ .window = resolved };
            }
        }
    }
    const requested_focus = seat.wm_requested.focus;
    const follow_focus = seat.wm_requested.follow_focus;
    seat.wm_requested.follow_focus = false;

    switch (seat.layer_shell.sent.focus) {
        .exclusive => |ref| if (ref.get()) |layer_surface| {
            seat.focus(.{ .layer_surface = layer_surface });
        },
        .non_exclusive, .none => {
            if (seat.wm_requested.focus == .none) {
                switch (seat.layer_shell.sent.focus) {
                    .exclusive => unreachable,
                    .non_exclusive => |ref| if (ref.get()) |layer_surface| {
                        seat.focus(.{ .layer_surface = layer_surface });
                    },
                    .none => {},
                }
            } else {
                switch (seat.wm_requested.focus) {
                    .none => unreachable,
                    .clear => seat.focus(.none),
                    .window => |ref| if (ref.get()) |window| seat.focus(.{ .window = window }),
                    .shell_surface => |shell_surface| seat.focus(.{ .shell_surface = shell_surface }),
                }
                switch (seat.layer_shell.sent.focus) {
                    .exclusive => unreachable,
                    .non_exclusive => {
                        seat.layer_shell.scheduled.focus = .none;
                        server.wm.dirtyWindowing();
                    },
                    .none => {},
                }
            }
        },
    }
    seat.wm_requested.focus = .none;

    // Escape-and-return: a fullscreen owner suspended by an escape cycle is
    // restored when it regains focus, so cycling away-and-back returns to
    // fullscreen. Runs after focus commit; clearing the flag first prevents the
    // re-render scheduled below from restoring a second time.
    if (seat.focused == .window and seat.focused.window.policy_state.escape_fullscreen_restore) {
        const window = seat.focused.window;
        window.policy_state.escape_fullscreen_restore = false;
        if (window.workspace) |ws| {
            server.aqueous.api.clearOtherFullscreen(ws.output.policyId(), @bitCast(window.ref));
            _ = server.aqueous.api.setFullscreen(@bitCast(window.ref), ws.output.policyId());
            server.wm.dirtyWindowing();
        }
    }

    switch (seat.wm_requested.op) {
        .none => {},
        .start_pointer,
        => if (seat.op == null) {
            log.debug("start seat op pointer", .{});
            seat.op = .{
                .input = .pointer,
                .start_x = @intFromFloat(seat.cursor.wlr_cursor.x),
                .start_y = @intFromFloat(seat.cursor.wlr_cursor.y),
                .x = @intFromFloat(seat.cursor.wlr_cursor.x),
                .y = @intFromFloat(seat.cursor.wlr_cursor.y),
            };
            seat.cursor.opStartPointer();
        },
        .end => seat.opEnd(),
    }
    seat.wm_requested.op = .none;

    const output_warp = seat.wm_requested.pointer_warp;
    seat.wm_requested.pointer_warp = null;
    if (server.aqueous.config.wm.input.mouse_follows_focus and server.window_switcher.seat != seat) {
        if (requested_focus == .window and (follow_focus or output_warp != null)) {
            const ref = requested_focus.window;
            if (seat.policyFocusedHandle() == @as(u64, @bitCast(ref)) and
                (previous_focus != seat.policyFocusedHandle() or output_warp != null))
            {
                seat.focus_warp = ref;
            }
        }
        seat.output_warp = output_warp;
        // Do not replay an automatic warp after a grab ends before renderFinish.
        if (!seat.canFollowFocus()) seat.cancelFocusWarp();
    } else if (output_warp) |target| {
        seat.cursor.warpForPolicy(target.x, target.y);
    }
}

fn canFollowFocus(seat: *const Seat) bool {
    return server.aqueous.config.wm.input.mouse_follows_focus and seat.canWarpPointer();
}
pub fn canWarpPointer(seat: *const Seat) bool {
    return server.lock_manager.state == .unlocked and
        seat.drag == .none and seat.op == null and
        !server.aqueous.interactiveDragActive() and
        seat.cursor.mode == .passthrough and
        seat.wlr_seat.pointer_state.button_count == 0 and
        seat.wlr_seat.pointer_state.grab == seat.wlr_seat.pointer_state.default_grab;
}

/// Called once after all live window trees and output geometry are committed.
/// Animation clones do not own input; the live trees already use their targets.
pub fn finishFocusWarp(seat: *Seat) void {
    defer seat.cancelFocusWarp();
    if (!seat.canFollowFocus()) return;
    if (seat.focus_warp) |ref| {
        const window = ref.get() orelse return;
        if (seat.focused != .window or seat.focused.window != window or
            seat.wlr_seat.keyboard_state.focused_surface != window.rootSurface()) return;
        seat.cursor.warpToFocusedWindow(window);
    } else if (seat.output_warp) |target| {
        // Empty output navigation still needs a cursor destination.
        if (seat.focused == .none) seat.cursor.warpForPolicy(target.x, target.y);
    }
}

pub fn focus(seat: *Seat, new_focus: Focus) void {
    if (server.window_switcher.handoff) |pending| {
        if (pending.seat == seat and (new_focus != .window or
            @as(u64, @bitCast(new_focus.window.ref)) != @as(u64, @bitCast(pending.ref)))) server.window_switcher.pointerIntent(seat);
    }
    if (server.window_switcher.seat == seat) {
        const handle: ?u64 = if (new_focus == .window) @bitCast(new_focus.window.ref) else null;
        if (handle != server.window_switcher.selected) server.window_switcher.dismiss();
    }
    defer server.shell_manager.dirty();
    const target_surface = new_focus.surface();

    // A session lock always supersedes application-level keyboard grabs. End
    // the protocol grab before notifying the lock surface; the grab interface
    // intentionally ignores focus changes while active.
    if (build_options.xwayland and new_focus == .lock_surface and
        seat.xwayland_keyboard_grab != null)
    {
        server.input_manager.xwayland_keyboard_grabs.cancelForSeat(seat);
    }

    // The logical focus and wl_seat focus can diverge when Xwayland processes
    // an XSetInputFocus/active-grab transition. Re-send enter in that case;
    // returning solely because Focus is unchanged leaves both keyboard grabs
    // and pointer constraints attached to a stale surface.
    if (std.meta.eql(new_focus, seat.focused)) {
        if (seat.wlr_seat.keyboard_state.focused_surface == target_surface) return;
        seat.keyboardEnterOrLeave(target_surface);
        // Logical focus did not change, so the text input may still be focused
        // on the target surface. InputRelay.focus() requires a focus change.
        if (!seat.relay.isFocusedOn(target_surface)) seat.relay.focus(target_surface);
        return;
    }

    // First clear the current focus
    switch (seat.focused) {
        .window => |window| window.destroyPopups(),
        .layer_surface => |layer_surface| layer_surface.destroyPopups(),
        .shell_surface, .override_redirect, .lock_surface, .none => {},
    }

    // Set the new focus
    switch (new_focus) {
        .window, .shell_surface, .layer_surface => assert(server.lock_manager.state != .locked),
        .lock_surface => assert(server.lock_manager.state != .unlocked),
        .override_redirect, .none => {},
    }
    seat.focused = new_focus;
    if (new_focus == .window and !new_focus.window.pinboard.pinned) {
        if (new_focus.window.workspace) |workspace| {
            seat.selected_output = workspace.output;
            seat.selected_output_from_pointer = false;
        }
    }

    seat.keyboardEnterOrLeave(target_surface);
    seat.relay.focus(target_surface);
}

/// Synchronize the cursor's constraint with effective pointer focus. Pointer
/// constraints are independent of keyboard/WM focus; tying them together
/// breaks Xwayland clients which move X focus among game and overlay windows.
pub fn updatePointerConstraint(seat: *Seat, target_surface: ?*wlr.Surface) void {
    const wlr_constraint: ?*wlr.PointerConstraintV1 = if (target_surface) |surface| blk: {
        const pointer_constraints = server.input_manager.pointer_constraints;
        if (pointer_constraints.constraintForSurface(surface, seat.wlr_seat)) |constraint| {
            break :blk constraint;
        }
        const root = surface.getRootSurface();
        if (root != surface) {
            break :blk pointer_constraints.constraintForSurface(root, seat.wlr_seat);
        }
        break :blk null;
    } else null;

    if (seat.cursor.constraint) |constraint| {
        if (wlr_constraint == constraint.wlr_constraint) {
            constraint.maybeActivate();
            return;
        }
        if (constraint.state == .active) {
            log.info("deactivating pointer constraint, pointer focus lost", .{});
            constraint.deactivate();
        }
        seat.cursor.constraint = null;
    }

    if (wlr_constraint) |constraint| {
        seat.cursor.constraint = @ptrCast(@alignCast(constraint.data));
        assert(seat.cursor.constraint != null);
        seat.cursor.constraint.?.maybeActivate();
    }
}

/// Establish the effective Wayland keyboard target used by an X11 active grab
/// without changing the WM's selected window.
pub fn focusXwaylandGrabSurface(seat: *Seat, surface: *wlr.Surface) void {
    if (server.lock_manager.state != .unlocked or !surface.mapped) return;
    seat.keyboardEnterOrLeave(surface);
    if (!seat.relay.isFocusedOn(surface)) seat.relay.focus(surface);
}

/// Restore effective keyboard focus after the last Xwayland grab ends. Policy
/// focus may have changed while grabbed, so always resolve it at release time.
pub fn restoreKeyboardFocusAfterXwaylandGrab(seat: *Seat) void {
    const surface = seat.focused.surface();
    seat.keyboardEnterOrLeave(surface);
    if (!seat.relay.isFocusedOn(surface)) seat.relay.focus(surface);
}

/// Apply a focus change initiated by a client-side protocol event. Such an
/// event is newer than any focus request already queued for the current WM
/// transaction, so prevent manageFinish() from immediately overwriting it.
pub fn focusFromClient(seat: *Seat, new_focus: Focus) void {
    seat.wm_requested.focus = .none;
    seat.focus(new_focus);
}

/// Send keyboard enter/leave events and handle pointer constraints
/// This should never normally be called from outside of focus(), but we make an exception for
/// XwaylandOverrideRedirect surfaces as they don't conform to the Wayland focus model.
pub fn keyboardEnterOrLeave(seat: *Seat, target_surface: ?*wlr.Surface) void {
    defer server.shortcuts.refresh();
    if (target_surface) |wlr_surface| {
        seat.keyboardNotifyEnter(wlr_surface);
    } else {
        seat.wlr_seat.keyboardNotifyClearFocus();
    }
}

fn keyboardNotifyEnter(seat: *Seat, wlr_surface: *wlr.Surface) void {
    if (seat.wlr_seat.getKeyboard()) |wlr_keyboard| {
        const group: *KeyboardGroup = @ptrCast(@alignCast(wlr_keyboard.data));

        var buffer: [KeyboardGroup.pressed_count_max]u32 = undefined;
        var keycodes: std.ArrayList(u32) = .initBuffer(&buffer);
        for (group.pressed.keys(), group.pressed.values()) |keycode, press| {
            if (press.consumer == .focus) keycodes.appendAssumeCapacity(keycode);
        }

        seat.wlr_seat.keyboardNotifyEnter(
            wlr_surface,
            keycodes.items,
            &group.state.modifiers,
        );
    } else {
        seat.wlr_seat.keyboardNotifyEnter(wlr_surface, &.{}, null);
    }
}

/// Reconcile wlroots keyboard delivery focus with the logical seat focus.
/// Keyboard/capability churn — notably a virtual keyboard that is the seat's
/// only keyboard being removed and re-added — can leave
/// `keyboard_state.focused_surface` cleared while `Seat.focused` still names a
/// live surface. Nothing else re-enters in that case (the policy only requests
/// focus on change), so keys are silently dropped until an explicit activate.
/// Repair only a *cleared* delivery focus: a different live surface (e.g. a
/// grabbed popup) is intentional and must not be overridden. Skip while a
/// keyboard grab is active, while locked, or when the seat has no keyboard.
pub fn resyncKeyboardFocus(seat: *Seat) void {
    if (server.lock_manager.state != .unlocked) return;
    if (seat.wlr_seat.getKeyboard() == null) return;
    if (seat.wlr_seat.keyboard_state.grab != seat.wlr_seat.keyboard_state.default_grab) return;
    if (seat.wlr_seat.keyboard_state.focused_surface != null) return;
    const target = seat.focused.surface() orelse return;
    seat.keyboardEnterOrLeave(target);
    // Logical focus did not change, so the text input may still be focused on
    // the target surface; InputRelay.focus() requires a focus change.
    if (!seat.relay.isFocusedOn(target)) seat.relay.focus(target);
}

pub fn handleActivity(seat: Seat) void {
    server.input_manager.idle_notifier.notifyActivity(seat.wlr_seat);
}

/// Handle any user-defined mapping for passed keycode, modifiers and keyboard state
/// Returns true if a mapping was run
pub fn matchXkbBinding(
    seat: *Seat,
    keycode: xkb.Keycode,
    modifiers: wlr.Keyboard.ModifierMask,
    xkb_state: *xkb.State,
) ?*XkbBinding {
    // It is possible for more than one binding to be matched due to the
    // existence of layout-independent bindings. It is also possible due to
    // translation by xkbcommon consuming modifiers. On the swedish layout
    // for example, translating Super+Shift+Space may consume the Shift
    // modifier and confict with a binding for Super+Space. For this reason,
    // matching wihout xkbcommon translation is done first and after a match
    // has been found all further matches are ignored.
    var found: ?*XkbBinding = null;

    // First check for matches without translating keysyms with xkbcommon.
    // That is, if the physical keys Mod+Shift+1 are pressed on a US layout don't
    // translate the keysym 1 to an exclamation mark. This behavior is generally
    // what is desired.
    {
        var it = seat.xkb_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(keycode, modifiers, xkb_state, .no_translate)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching xkb_binding, ignoring additional match", .{});
                }
            }
        }
    }

    // There are however some cases where it is necessary to translate keysyms
    // with xkbcommon for intuitive behavior. For example, layouts may require
    // translation with the numlock modifier to obtain keypad number keysyms
    // (e.g. KP_1).
    {
        var it = seat.xkb_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(keycode, modifiers, xkb_state, .translate)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching xkb_binding, ignoring additional match", .{});
                }
            }
        }
    }

    return found;
}

pub fn matchPointerBinding(
    seat: *Seat,
    button: u32,
) ?*PointerBinding {
    const wlr_keyboard = seat.wlr_seat.getKeyboard() orelse return null;
    const modifiers = wlr_keyboard.getModifiers();

    var found: ?*PointerBinding = null;
    {
        var it = seat.pointer_bindings.iterator(.forward);
        while (it.next()) |binding| {
            if (binding.match(button, modifiers)) {
                if (found == null) {
                    found = binding;
                } else {
                    log.debug("already found a matching pointer binding, ignoring additional match", .{});
                }
            }
        }
    }

    return found;
}

pub fn opUpdate(seat: *Seat, x: i32, y: i32) void {
    const op = &seat.op.?;
    op.x = x;
    op.y = y;
    server.wm.dirtyWindowingLazy();
}

pub fn opEnd(seat: *Seat) void {
    if (seat.op) |op| {
        log.debug("end seat op", .{});
        seat.op = null;
        switch (op.input) {
            .pointer => seat.cursor.opEndPointer(),
        }
    }
}

pub fn attachNewDevice(seat: *Seat, wlr_device: *wlr.InputDevice, virtual: bool) void {
    const device = seat.createDevice(wlr_device, virtual) catch |err| switch (err) {
        error.OutOfMemory => {
            log.err("out of memory", .{});
            return;
        },
    };
    if (device) |d| {
        seat.attachDevice(d);
        d.tablet_mapping = @import("TabletMapping.zig").resolve(d);
        seat.updateCapabilities();
    }
}

fn createDevice(seat: *Seat, wlr_device: *wlr.InputDevice, virtual: bool) !?*InputDevice {
    switch (wlr_device.type) {
        .keyboard => {
            const keyboard = try Keyboard.create(seat, wlr_device, virtual);
            return &keyboard.device;
        },
        .pointer, .touch => {
            const device = try util.gpa.create(InputDevice);
            errdefer util.gpa.destroy(device);
            try device.init(seat, wlr_device, virtual);
            return device;
        },
        .tablet => {
            const tablet = try Tablet.create(seat, wlr_device, virtual);
            return &tablet.device;
        },
        .@"switch", .tablet_pad => return null, // unsupported
    }
}

pub fn attachDevice(seat: *Seat, device: *InputDevice) void {
    device.seat = seat;
    switch (device.wlr_device.type) {
        .keyboard => {
            const keyboard: *Keyboard = @fieldParentPtr("device", device);
            keyboard.setGroup();
            if (keyboard.group) |group| {
                seat.activateKeyboardGroup(group);
            }
        },
        // River implements pointer mappings without help from wlroots
        .pointer => seat.cursor.wlr_cursor.attachInputDevice(device.wlr_device),
        .touch, .tablet => {
            seat.cursor.wlr_cursor.attachInputDevice(device.wlr_device);
            seat.cursor.wlr_cursor.mapInputToOutput(device.wlr_device, device.config.map_to_output);
            seat.cursor.wlr_cursor.mapInputToRegion(device.wlr_device, &device.config.map_to_rectangle);
        },
        .@"switch", .tablet_pad => unreachable, // unsupported
    }
}

/// Select a keyboard group and refresh the current surface's enter state. The
/// latter is required when a configuration reload replaces the active group's
/// keymap/repeat state while keyboard focus itself remains unchanged.
pub fn activateKeyboardGroup(seat: *Seat, group: *KeyboardGroup) void {
    defer server.shell_manager.dirty();
    seat.wlr_seat.setKeyboard(&group.state);
    if (seat.wlr_seat.keyboard_state.focused_surface) |wlr_surface| {
        seat.keyboardNotifyEnter(wlr_surface);
    }
    // A newly attached keyboard (e.g. a fresh virtual keyboard) must re-enter
    // the logical focus even if delivery focus was cleared during the gap.
    seat.resyncKeyboardFocus();
}

pub fn detachDevice(seat: *Seat, device: *InputDevice) void {
    seat.cursor.wlr_cursor.detachInputDevice(device.wlr_device);

    if (device.wlr_device.type == .keyboard) {
        const keyboard: *Keyboard = @fieldParentPtr("device", device);
        if (keyboard.group) |group| {
            group.unref(keyboard.pressed.keys());
            keyboard.group = null;
        }
    }
}

pub fn updateCapabilities(seat: *Seat) void {
    // Currently a cursor is always drawn even if there are no pointer input devices.
    // TODO Don't draw a cursor if there are no input devices.
    var capabilities: wl.Seat.Capability = .{ .pointer = true };

    var it = server.input_manager.devices.iterator(.forward);
    while (it.next()) |device| {
        if (device.seat == seat) {
            switch (device.wlr_device.type) {
                .keyboard => capabilities.keyboard = true,
                .touch => capabilities.touch = true,
                .pointer, .@"switch", .tablet => {},
                .tablet_pad => unreachable,
            }
        }
    }

    seat.wlr_seat.setCapabilities(capabilities);
    // Capability churn (keyboard removed/re-added) can clear delivery focus;
    // repair it against the logical focus once a keyboard is present again.
    seat.resyncKeyboardFocus();
}

fn handleRequestSetSelection(
    listener: *wl.Listener(*wlr.Seat.event.RequestSetSelection),
    event: *wlr.Seat.event.RequestSetSelection,
) void {
    const seat: *Seat = @fieldParentPtr("request_set_selection", listener);
    seat.wlr_seat.setSelection(event.source, event.serial);
}

fn handleRequestStartDrag(
    listener: *wl.Listener(*wlr.Seat.event.RequestStartDrag),
    event: *wlr.Seat.event.RequestStartDrag,
) void {
    const seat: *Seat = @fieldParentPtr("request_start_drag", listener);

    // The start_drag request is ignored by wlroots if a drag is currently in progress.
    assert(seat.drag == .none);

    if (seat.wlr_seat.validatePointerGrabSerial(event.origin, event.serial)) {
        log.debug("starting pointer drag", .{});
        seat.wlr_seat.startPointerDrag(event.drag, event.serial);
        return;
    }

    var point: *wlr.TouchPoint = undefined;
    if (seat.wlr_seat.validateTouchGrabSerial(event.origin, event.serial, &point)) {
        log.debug("starting touch drag", .{});
        seat.wlr_seat.startTouchDrag(event.drag, event.serial, point);
        return;
    }

    log.debug("ignoring request to start drag, " ++
        "failed to validate pointer or touch serial {}", .{event.serial});
    if (event.drag.source) |source| source.destroy();
}

fn handleStartDrag(listener: *wl.Listener(*wlr.Drag), wlr_drag: *wlr.Drag) void {
    const seat: *Seat = @fieldParentPtr("start_drag", listener);

    assert(seat.drag == .none);
    switch (wlr_drag.grab_type) {
        .keyboard_pointer => {
            seat.drag = .pointer;
            seat.cursor.mode = .drag;
        },
        .keyboard_touch => seat.drag = .touch,
        .keyboard => unreachable,
    }
    server.aqueous.handleClientDragStarted();
    seat.toplevel_drag.start(seat, wlr_drag);
    wlr_drag.events.destroy.add(&seat.drag_destroy);

    if (wlr_drag.icon) |wlr_drag_icon| {
        DragIcon.create(wlr_drag_icon, &seat.cursor) catch {
            log.err("out of memory", .{});
            wlr_drag.seat_client.client.postNoMemory();
            return;
        };
    }
}

fn handleDragDestroy(listener: *wl.Listener(*wlr.Drag), _: *wlr.Drag) void {
    const seat: *Seat = @fieldParentPtr("drag_destroy", listener);
    seat.drag_destroy.link.remove();

    seat.toplevel_drag.deinit();
    const drag = seat.drag;
    seat.drag = .none;
    switch (drag) {
        .none => unreachable,
        .pointer => {
            // The wlroots drag keyboard grab is gone now, so refresh the
            // pointer target and let normal hover policy establish the focus
            // which was intentionally deferred while dragging.
            seat.cursor.updateState();
            server.aqueous.handleHover(if (seat.wm_scheduled.hovered) |ref| @bitCast(ref) else null);
        },
        .touch => {},
    }
}

fn handleRequestSetPrimarySelection(
    listener: *wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection),
    event: *wlr.Seat.event.RequestSetPrimarySelection,
) void {
    const seat: *Seat = @fieldParentPtr("request_set_primary_selection", listener);
    seat.wlr_seat.setPrimarySelection(event.source, event.serial);
}
