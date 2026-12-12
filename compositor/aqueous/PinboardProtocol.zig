// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Wayland bindings for aqueous-pinboard-v1: the privileged manager global
//! and per-seat visibility objects. State transitions live in Pinboard.zig;
//! this file only marshals requests/events and enforces protocol-level
//! invariants (single seat object per client/seat, shown value range, handle
//! ownership).

const PinboardProtocol = @This();

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const aq = @import("wayland").server.aqueous;
const ext = @import("wayland").server.ext;
const server = &@import("main.zig").server;
const util = @import("util.zig");
const Window = @import("Window.zig");
const Seat = @import("Seat.zig");
const Pinboard = @import("Pinboard.zig");

const Protocol = aq.PinboardManagerV1;
const SeatProtocol = aq.PinboardSeatV1;

global: *wl.Global = undefined,
initialized: bool = false,
bindings: wl.list.Head(Binding, .link) = undefined,
seat_objects: wl.list.Head(SeatObject, .link) = undefined,
server_destroy: wl.Listener(*wl.Server) = .init(handleServerDestroy),

const Binding = struct {
    link: wl.list.Link = undefined,
    resource: *Protocol,
};

const SeatObject = struct {
    link: wl.list.Link = undefined,
    /// Null once the seat is destroyed; the object stays inert until the
    /// client destroys it.
    seat: ?*Seat,
    resource: *SeatProtocol,
};

pub fn init(protocol: *PinboardProtocol) !void {
    protocol.* = .{};
    protocol.bindings.init();
    protocol.seat_objects.init();
    protocol.global = try wl.Global.create(server.wl_server, Protocol, 1, *PinboardProtocol, protocol, bind);
    protocol.initialized = true;
    server.wl_server.addDestroyListener(&protocol.server_destroy);
}

fn handleServerDestroy(listener: *wl.Listener(*wl.Server), _: *wl.Server) void {
    const protocol: *PinboardProtocol = @fieldParentPtr("server_destroy", listener);
    protocol.initialized = false;
    // Clients were destroyed first, so these lists are normally empty.
    while (protocol.seat_objects.first()) |object| object.resource.destroy();
    while (protocol.bindings.first()) |binding| binding.resource.destroy();
    protocol.global.destroy();
}

fn bind(client: *wl.Client, protocol: *PinboardProtocol, version: u32, id: u32) void {
    const resource = Protocol.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    const binding = util.gpa.create(Binding) catch {
        resource.destroy();
        client.postNoMemory();
        return;
    };
    binding.* = .{ .resource = resource };
    protocol.bindings.append(binding);
    resource.setHandler(*Binding, managerRequest, bindingDestroyed, binding);

    // Initial state: a window pinned before this bind is announced once, if
    // this client can reference it through its own foreign-toplevel list.
    if (server.pinboard.pinnedWindow()) |window| {
        if (handleResourceForClient(window, client)) |handle_resource| {
            resource.sendPinned(@ptrCast(handle_resource));
        }
    }
}

fn bindingDestroyed(_: *Protocol, binding: *Binding) void {
    binding.link.remove();
    util.gpa.destroy(binding);
}

fn managerRequest(resource: *Protocol, request: Protocol.Request, binding: *Binding) void {
    _ = binding;
    switch (request) {
        .destroy => resource.destroy(),
        .pin => |args| {
            const window = windowFromHandle(args.window) orelse {
                sendRejected(resource.getClient(), args.window, .no_window);
                return;
            };
            server.pinboard.pin(window) catch |err| {
                const reason: Pinboard.RejectReason = switch (err) {
                    error.NoWindow => .no_window,
                    error.Unmanaged => .unmanaged,
                    error.Locked => .locked,
                };
                sendRejected(resource.getClient(), args.window, reason);
            };
        },
        .unpin => server.pinboard.unpin(.requested),
        .get_pinboard_seat => |args| {
            const seat_client = wlr.Seat.Client.fromWlSeat(args.seat) orelse {
                resource.postError(.invalid_seat, "seat is not a bound wl_seat");
                return;
            };
            const seat: *Seat = @ptrCast(@alignCast(seat_client.seat.data orelse {
                resource.postError(.invalid_seat, "seat is not a bound wl_seat");
                return;
            }));
            const client = resource.getClient();
            var it = server.pinboard_protocol.seat_objects.iterator(.forward);
            while (it.next()) |object| {
                if (object.seat == seat and object.resource.getClient() == client) {
                    resource.postError(.object_already_created, "pinboard seat object already created for this seat");
                    return;
                }
            }
            const seat_resource = SeatProtocol.create(client, resource.getVersion(), args.id) catch {
                client.postNoMemory();
                return;
            };
            const object = util.gpa.create(SeatObject) catch {
                seat_resource.destroy();
                client.postNoMemory();
                return;
            };
            object.* = .{ .seat = seat, .resource = seat_resource };
            server.pinboard_protocol.seat_objects.append(object);
            seat_resource.setHandler(*SeatObject, seatRequest, seatObjectDestroyed, object);
            // Exactly one initial visibility event.
            if (server.pinboard.isShown(seat)) {
                seat_resource.sendShown();
            } else {
                seat_resource.sendHidden(.request);
            }
        },
    }
}

fn seatRequest(resource: *SeatProtocol, request: SeatProtocol.Request, object: *SeatObject) void {
    switch (request) {
        .destroy => resource.destroy(),
        .set_shown => |args| {
            if (args.shown > 1) {
                resource.postError(.invalid_shown, "shown must be 0 or 1");
                return;
            }
            const seat = object.seat orelse return;
            server.pinboard.setShown(seat, args.shown == 1);
        },
        .toggle => {
            const seat = object.seat orelse return;
            server.pinboard.toggle(seat);
        },
    }
}

fn seatObjectDestroyed(_: *SeatProtocol, object: *SeatObject) void {
    object.link.remove();
    util.gpa.destroy(object);
}

pub fn seatDestroyed(protocol: *PinboardProtocol, seat: *Seat) void {
    var it = protocol.seat_objects.iterator(.forward);
    while (it.next()) |object| {
        if (object.seat == seat) object.seat = null;
    }
}

fn windowFromHandle(handle: *ext.ForeignToplevelHandleV1) ?*Window {
    const foreign = wlr.ExtForeignToplevelHandleV1.fromResource(@ptrCast(handle)) orelse return null;
    const data = foreign.data orelse return null;
    return @ptrCast(@alignCast(data));
}

/// The handle object argument must be one the receiving client owns; clients
/// without a foreign-toplevel list binding cannot reference the window and
/// are skipped for handle-carrying events.
fn handleResourceForClient(window: *Window, client: *wl.Client) ?*wl.Resource {
    const handle = window.foreign_toplevel_handle orelse return null;
    var it = handle.resources.iterator(.forward);
    while (it.next()) |resource| {
        if (resource.getClient() == client) return resource;
    }
    return null;
}

fn sendRejected(client: *wl.Client, handle: *ext.ForeignToplevelHandleV1, reason: Pinboard.RejectReason) void {
    var it = server.pinboard_protocol.bindings.iterator(.forward);
    while (it.next()) |binding| {
        if (binding.resource.getClient() != client) continue;
        binding.resource.sendPinRejected(handle, @fromBackingInt(@intCast(@backingInt(reason))));
        return;
    }
}

pub fn notifyPinned(protocol: *PinboardProtocol, window: *Window) void {
    var it = protocol.bindings.iterator(.forward);
    while (it.next()) |binding| {
        if (handleResourceForClient(window, binding.resource.getClient())) |handle_resource| {
            binding.resource.sendPinned(@ptrCast(handle_resource));
        }
    }
}

pub fn notifyUnpinned(protocol: *PinboardProtocol, window: *Window, reason: Pinboard.UnpinReason) void {
    var it = protocol.bindings.iterator(.forward);
    while (it.next()) |binding| {
        if (handleResourceForClient(window, binding.resource.getClient())) |handle_resource| {
            binding.resource.sendUnpinned(@ptrCast(handle_resource), @fromBackingInt(@intCast(@backingInt(reason))));
        }
    }
}

pub fn notifyShown(protocol: *PinboardProtocol, seat: *Seat) void {
    var it = protocol.seat_objects.iterator(.forward);
    while (it.next()) |object| {
        if (object.seat == seat) object.resource.sendShown();
    }
}

pub fn notifyHidden(protocol: *PinboardProtocol, seat: *Seat, reason: Pinboard.HideReason) void {
    var it = protocol.seat_objects.iterator(.forward);
    while (it.next()) |object| {
        if (object.seat == seat) object.resource.sendHidden(@fromBackingInt(@intCast(@backingInt(reason))));
    }
}
