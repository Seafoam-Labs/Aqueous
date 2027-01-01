// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const XdgToplevel = @This();

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;

const server = &@import("main.zig").server;
const util = @import("util.zig");

const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const XdgPopup = @import("XdgPopup.zig");
const Window = @import("Window.zig");
const XdgDecoration = @import("XdgDecoration.zig");

const log = std.log.scoped(.xdg);

/// TODO(zig): get rid of this and use @fieldParentPtr(), https://github.com/ziglang/zig/issues/6611
window: *Window,

wlr_toplevel: *wlr.XdgToplevel,

decoration: ?XdgDecoration = null,
dialog: @import("XdgDialogManager.zig").Dialog = .{},
icon: @import("ToplevelIcon.zig") = .{},
tag_metadata: @import("ToplevelTag.zig") = .{},

/// A zxdg_toplevel_decoration_v1 request must receive a configure even when
/// policy keeps the same effective mode. This is also set for a newly-created
/// decoration object so object recreation cannot inherit the configure state
/// of its predecessor.
decoration_configure_pending: bool = false,
/// Version-2 decoration destruction takes effect with the next surface commit.
decoration_removed_seq: ?u32 = null,

geometry: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

configure_state: union(enum) {
    /// No configure has been sent since the last configure was acked.
    idle,
    /// A configure was sent with the given serial but has not yet been acked.
    inflight: u32,
    /// A configure was acked but the surface has not yet been committed.
    acked,
    /// A configure was acked and the surface was committed.
    committed,
    /// A configure was sent but not acked before the transaction timed out.
    timed_out: u32,
    /// A configure was sent and acked but not committed before the transaction timed out.
    timed_out_acked,
} = .idle,

// Listeners that are always active over the window's lifetime
destroy: wl.Listener(void) = .init(handleDestroy),
ack_configure: wl.Listener(*wlr.XdgSurface.Configure) = .init(handleAckConfigure),
map: wl.Listener(void) = .init(handleMap),
unmap: wl.Listener(void) = .init(handleUnmap),
commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
new_popup: wl.Listener(*wlr.XdgPopup) = .init(handleNewPopup),
request_show_window_menu: wl.Listener(*wlr.XdgToplevel.event.ShowWindowMenu) = .init(handleRequestShowWindowMenu),
request_fullscreen: wl.Listener(void) = .init(handleRequestFullscreen),
request_maximize: wl.Listener(void) = .init(handleRequestMaximize),
request_minimize: wl.Listener(void) = .init(handleRequestMinimize),
request_move: wl.Listener(*wlr.XdgToplevel.event.Move) = .init(handleRequestMove),
request_resize: wl.Listener(*wlr.XdgToplevel.event.Resize) = .init(handleRequestResize),
set_parent: wl.Listener(void) = .init(handleSetParent),
set_title: wl.Listener(void) = .init(handleSetTitle),
set_app_id: wl.Listener(void) = .init(handleSetAppId),

pub fn create(wlr_toplevel: *wlr.XdgToplevel) error{OutOfMemory}!void {
    log.debug("new xdg_toplevel", .{});

    const window = try Window.create(.{ .toplevel = .{
        .window = undefined,
        .wlr_toplevel = wlr_toplevel,
    } });
    errdefer window.destroy();

    const toplevel = &window.impl.toplevel;
    try toplevel.icon.init(wlr_toplevel.base.surface);
    errdefer toplevel.icon.deinit();

    // This listener must be added before the scene xdg surface is created.
    // Otherwise, the scene surface nodes will already be disabled by the unmap
    // listeners in the scene xdg surface and scene subsurface tree helpers
    // before our unmap listener is called.
    // However, we need the surface tree to be unchanged in our unmap listener
    // so that we can save the buffers for frame perfection.
    // TODO(wlroots) This is fragile, it would be good if wlroots gave us a
    // better alternative here.
    wlr_toplevel.base.surface.events.unmap.add(&toplevel.unmap);
    errdefer toplevel.unmap.link.remove();

    _ = try window.surfaces.tree.createSceneXdgSurface(wlr_toplevel.base);
    _ = try window.capture_scene.tree.createSceneXdgSurface(wlr_toplevel.base);

    toplevel.window = window;

    wlr_toplevel.base.data = toplevel;
    toplevel.dialog.discover(wlr_toplevel);
    wlr_toplevel.base.surface.data = &window.tree.node;

    wlr_toplevel.events.destroy.add(&toplevel.destroy);
    wlr_toplevel.base.events.ack_configure.add(&toplevel.ack_configure);
    wlr_toplevel.base.surface.events.map.add(&toplevel.map);
    wlr_toplevel.base.surface.events.commit.add(&toplevel.commit);
    wlr_toplevel.base.events.new_popup.add(&toplevel.new_popup);
    wlr_toplevel.events.request_show_window_menu.add(&toplevel.request_show_window_menu);
    wlr_toplevel.events.request_fullscreen.add(&toplevel.request_fullscreen);
    wlr_toplevel.events.request_maximize.add(&toplevel.request_maximize);
    wlr_toplevel.events.request_minimize.add(&toplevel.request_minimize);
    wlr_toplevel.events.request_move.add(&toplevel.request_move);
    wlr_toplevel.events.request_resize.add(&toplevel.request_resize);
    wlr_toplevel.events.set_parent.add(&toplevel.set_parent);
    wlr_toplevel.events.set_title.add(&toplevel.set_title);
    wlr_toplevel.events.set_app_id.add(&toplevel.set_app_id);
}

/// Send a configure event, return true if the configure should be tracked
/// and current surfaces saved for frame perfection.
pub fn configure(toplevel: *XdgToplevel) bool {
    switch (toplevel.configure_state) {
        .idle, .timed_out, .timed_out_acked => {},
        .inflight, .acked, .committed => unreachable,
    }

    defer switch (toplevel.configure_state) {
        .idle, .inflight, .acked => {},
        .timed_out, .timed_out_acked, .committed => unreachable,
    };

    const scheduled = &toplevel.window.configure_scheduled;
    const sent = &toplevel.window.configure_sent;

    if (!toplevel.needsConfigure()) {
        // If no new configure is required, continue to track a timed out configure
        // from the previous transaction if any.
        switch (toplevel.configure_state) {
            .idle => return false,
            .timed_out => |serial| {
                toplevel.configure_state = .{ .inflight = serial };
                return true;
            },
            .timed_out_acked => {
                toplevel.configure_state = .acked;
                return true;
            },
            .inflight, .acked, .committed => unreachable,
        }
    }

    const wlr_toplevel = toplevel.wlr_toplevel;

    _ = wlr_toplevel.setActivated(scheduled.activated);
    _ = wlr_toplevel.setSuspended(scheduled.suspended);
    _ = wlr_toplevel.setConstrained(scheduled.constrained);
    _ = wlr_toplevel.setTiled(.{
        .top = scheduled.tiled.top,
        .bottom = scheduled.tiled.bottom,
        .left = scheduled.tiled.left,
        .right = scheduled.tiled.right,
    });
    _ = wlr_toplevel.setWmCapabilities(.{
        .window_menu = scheduled.capabilities.window_menu,
        .maximize = scheduled.capabilities.maximize,
        .fullscreen = scheduled.capabilities.fullscreen,
        .minimize = scheduled.capabilities.minimize,
    });
    _ = wlr_toplevel.setMaximized(scheduled.maximized);
    _ = wlr_toplevel.setFullscreen(scheduled.inform_fullscreen);
    _ = wlr_toplevel.setResizing(scheduled.resizing);
    if (toplevel.decoration) |decoration| {
        _ = decoration.wlr_decoration.setMode(if (scheduled.ssd) .server_side else .client_side);
        toplevel.decoration_configure_pending = false;
    }
    if (scheduled.bounds.width != sent.bounds.width or
        scheduled.bounds.height != sent.bounds.height)
    {
        _ = wlr_toplevel.setBounds(scheduled.bounds.width, scheduled.bounds.height);
    }

    const width: u31 = scheduled.width orelse switch (toplevel.configure_state) {
        .idle => @intCast(toplevel.geometry.width),
        .timed_out, .timed_out_acked => toplevel.window.configure_sent.width.?,
        .inflight, .acked, .committed => unreachable,
    };
    const height: u31 = scheduled.height orelse switch (toplevel.configure_state) {
        .idle => @intCast(toplevel.geometry.height),
        .timed_out, .timed_out_acked => toplevel.window.configure_sent.height.?,
        .inflight, .acked, .committed => unreachable,
    };
    const configure_serial = wlr_toplevel.setSize(width, height);

    // The configure requested by a client state transition has now been sent.
    // Clear this before any early return below; size-identical configures do not
    // need transaction tracking, but they still satisfy the xdg-shell response
    // requirement.
    toplevel.window.force_configure = false;

    toplevel.window.configure_sent = toplevel.window.configure_scheduled;
    toplevel.window.configure_sent.width = width;
    toplevel.window.configure_sent.height = height;
    toplevel.window.configure_scheduled.width = null;
    toplevel.window.configure_scheduled.height = null;

    // Generally, only track configures (and save surfaces) if there is a
    // change in size involved. If the configure state is not idle, we are
    // currently tracking a timed out configure and should instead track the
    // new one even if there is no change in size involved.
    if (width != 0 and height != 0 and
        width == toplevel.geometry.width and height == toplevel.geometry.height and
        toplevel.configure_state == .idle)
    {
        return false;
    }

    toplevel.configure_state = .{
        .inflight = configure_serial,
    };

    return true;
}

fn needsConfigure(toplevel: *XdgToplevel) bool {
    if (toplevel.window.force_configure) return true;

    const scheduled = &toplevel.window.configure_scheduled;
    const sent = &toplevel.window.configure_sent;

    if (decorationNeedsConfigure(
        toplevel.decoration_configure_pending,
        scheduled.ssd,
        sent.ssd,
    )) return true;

    if (scheduled.width != null and scheduled.width != sent.width) return true;
    if (scheduled.height != null and scheduled.height != sent.height) return true;
    if (scheduled.bounds.width != sent.bounds.width or
        scheduled.bounds.height != sent.bounds.height) return true;
    if (scheduled.activated != sent.activated) return true;
    if (scheduled.suspended != sent.suspended) return true;
    if (!std.meta.eql(scheduled.constrained, sent.constrained)) return true;
    if (!std.meta.eql(scheduled.tiled, sent.tiled)) return true;
    if (!std.meta.eql(scheduled.capabilities, sent.capabilities)) return true;
    if (scheduled.maximized != sent.maximized) return true;
    if (scheduled.inform_fullscreen != sent.inform_fullscreen) return true;
    if ((scheduled.resizing) != (sent.resizing)) return true;

    return false;
}

fn decorationNeedsConfigure(pending_response: bool, scheduled_ssd: bool, sent_ssd: bool) bool {
    return pending_response or scheduled_ssd != sent_ssd;
}

test "xdg-decoration request is configured even when effective mode is unchanged" {
    try std.testing.expect(decorationNeedsConfigure(true, true, true));
    try std.testing.expect(decorationNeedsConfigure(true, false, false));
    try std.testing.expect(decorationNeedsConfigure(false, true, false));
    try std.testing.expect(!decorationNeedsConfigure(false, true, true));
}

pub fn destroyPopups(toplevel: XdgToplevel) void {
    var it = toplevel.wlr_toplevel.base.popups.safeIterator(.forward);
    while (it.next()) |wlr_xdg_popup| wlr_xdg_popup.destroy();
}

fn handleDestroy(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("destroy", listener);

    // This can be be non-null here if the client commits a protocol error or
    // if it exits without destroying its wayland objects.
    if (toplevel.decoration) |*decoration| {
        decoration.deinit();
    }
    assert(toplevel.decoration == null);
    toplevel.dialog.deinit();
    toplevel.icon.deinit();
    toplevel.tag_metadata.reset(util.gpa);
    server.ipc_server.invalidateIcons(toplevel.window.ref);

    toplevel.destroy.link.remove();
    toplevel.ack_configure.link.remove();
    toplevel.map.link.remove();
    toplevel.unmap.link.remove();
    toplevel.commit.link.remove();
    toplevel.new_popup.link.remove();
    toplevel.request_show_window_menu.link.remove();
    toplevel.request_fullscreen.link.remove();
    toplevel.request_maximize.link.remove();
    toplevel.request_minimize.link.remove();
    toplevel.request_move.link.remove();
    toplevel.request_resize.link.remove();
    toplevel.set_parent.link.remove();
    toplevel.set_title.link.remove();
    toplevel.set_app_id.link.remove();

    // The wlr_surface may outlive the wlr_xdg_toplevel so we must clean up the user data.
    toplevel.wlr_toplevel.base.surface.data = null;
    toplevel.wlr_toplevel.base.data = null;

    const window = toplevel.window;
    switch (window.state) {
        .init, .closing => {},
        // This can happen if the xdg toplevel is destroyed after the initial
        // commit but before the window is mapped. Policy may already have
        // assigned a workspace, but no unmap event will arrive to detach it.
        .ready, .initialized => {
            window.clearWorkspace();
            window.state = .closing;
            server.wm.dirtyWindowing();
        },
        // State must have been set to closing in Window.unmap()
        .mapped => unreachable,
    }

    // Destruction is the terminal response to any configure still tracked by
    // the current transaction. Without this cancellation the window manager
    // waits for its timeout even though the client can no longer ack/commit.
    switch (toplevel.configure_state) {
        .inflight, .acked => {
            toplevel.configure_state = .committed;
            server.wm.notifyConfigured();
        },
        .idle, .committed, .timed_out, .timed_out_acked => {},
    }
    window.impl = .destroying;
}

fn handleMap(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("map", listener);

    toplevel.window.map() catch {
        log.err("out of memory", .{});
        toplevel.wlr_toplevel.resource.getClient().postNoMemory();
    };
}

/// Called when the surface is unmapped and will no longer be displayed.
fn handleUnmap(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("unmap", listener);

    toplevel.window.unmap();
    // xdg-shell discards toplevel attributes on unmap. Requests after this
    // callback belong to the next mapping and must survive its initial commit.
    toplevel.tag_metadata.reset(util.gpa);
}

fn handleNewPopup(listener: *wl.Listener(*wlr.XdgPopup), wlr_xdg_popup: *wlr.XdgPopup) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("new_popup", listener);

    XdgPopup.create(
        wlr_xdg_popup,
        toplevel.window.popup_tree,
        &toplevel.window.capture_scene.tree,
        toplevel.window.ref,
        null,
        false,
    ) catch {
        wlr_xdg_popup.resource.postNoMemory();
        return;
    };
}

fn handleAckConfigure(
    listener: *wl.Listener(*wlr.XdgSurface.Configure),
    acked_configure: *wlr.XdgSurface.Configure,
) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("ack_configure", listener);
    switch (toplevel.configure_state) {
        .inflight => |serial| if (acked_configure.serial == serial) {
            toplevel.configure_state = .acked;
        },
        .timed_out => |serial| if (acked_configure.serial == serial) {
            toplevel.configure_state = .timed_out_acked;
        },
        .acked, .idle, .committed, .timed_out_acked => {},
    }
}

fn handleCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("commit", listener);
    const window = toplevel.window;
    defer server.overview.refreshDeck(window);

    if (toplevel.decoration_removed_seq) |seq| {
        const current = toplevel.wlr_toplevel.base.surface.current.seq;
        if (@as(i32, @bitCast(current -% seq)) >= 0) {
            toplevel.decoration_removed_seq = null;
            if (toplevel.decoration == null) window.setDecorationHint(.only_supports_csd);
        }
    }

    if (toplevel.icon.commit()) {
        server.ipc_server.invalidateIcons(window.ref);
        server.overview.iconChanged(window);
        server.shell_manager.dirty();
    }

    // NB: the subsurface tree is never empty here
    window.capture_scene.tree.node.subsurfaceTreeSetClip(&toplevel.wlr_toplevel.base.geometry);

    const new_content_type = server.content_type_manager.get(toplevel.wlr_toplevel.base.surface);
    if (new_content_type != window.content_type) window.notifyContentType(new_content_type);

    window.setDimensionsHint(.{
        .min_width = @intCast(toplevel.wlr_toplevel.current.min_width),
        .min_height = @intCast(toplevel.wlr_toplevel.current.min_height),
        .max_width = @intCast(toplevel.wlr_toplevel.current.max_width),
        .max_height = @intCast(toplevel.wlr_toplevel.current.max_height),
    });

    if (toplevel.wlr_toplevel.base.initial_commit) {
        // The unmap and the next bufferless initial commit can arrive in the
        // same Wayland event-loop dispatch, before the scheduled manage cycle
        // has reset the old policy object and requested state. Finish that
        // teardown synchronously so the remap is admitted as a fresh window
        // and receives its required initial configure.
        if (window.state == .closing) window.finishUnmap();
        assert(window.state == .init);
        window.policy_state.needs_normal_size = server.aqueous.mode.runsInternal();
        window.state = .ready;
        server.aqueous.noteWindowAdmission(@bitCast(window.ref));
        server.wm.dirtyWindowing();
        return;
    }

    // wlroots emits map from the same surface commit, but the relative order
    // of map and commit listeners is not an xdg-shell guarantee applications
    // should have to depend on. In particular, Qt transient dialogs can expose
    // the commit while our Window is still initialized. Record that commit and
    // finish any acked configure transaction before the map listener runs.
    const mapped = switch (window.state) {
        .initialized => false,
        .mapped => true,
        .init, .ready, .closing => return,
    };

    switch (toplevel.configure_state) {
        .idle, .committed, .timed_out => {
            const old_geometry = toplevel.geometry;
            toplevel.geometry = toplevel.wlr_toplevel.base.geometry;

            const size_changed = toplevel.geometry.width != old_geometry.width or
                toplevel.geometry.height != old_geometry.height;

            if (size_changed) {
                log.debug(
                    "client initiated size change: {}x{} -> {}x{}",
                    .{ old_geometry.width, old_geometry.height, toplevel.geometry.width, toplevel.geometry.height },
                );

                window.setDimensions(@intCast(toplevel.geometry.width), @intCast(toplevel.geometry.height));
            } else if (mapped and (old_geometry.x != toplevel.geometry.x or
                old_geometry.y != toplevel.geometry.y))
            {
                // We need to update the surface clip box to reflect the geometry change.
                window.renderFinish();
            }
        },
        // If the client has not yet acked our configure, we need to send a
        // frame done event so that it commits another buffer. These
        // buffers won't be rendered since we are still rendering our
        // stashed buffer from when the transaction started.
        .inflight => if (mapped) window.sendFrameDone(),
        .acked, .timed_out_acked => {
            toplevel.geometry = toplevel.wlr_toplevel.base.geometry;

            // Besides updating render state, setDimensions schedules a policy
            // cycle when this is the natural-size response for a transient.
            // A repaint alone cannot complete its deferred placement.
            window.setDimensions(
                @intCast(toplevel.geometry.width),
                @intCast(toplevel.geometry.height),
            );

            switch (toplevel.configure_state) {
                .acked => {
                    toplevel.configure_state = .committed;
                    server.wm.notifyConfigured();
                },
                .timed_out_acked => {
                    toplevel.configure_state = .idle;
                    server.wm.dirtyRendering();
                },
                else => unreachable,
            }
        },
    }

    // The client may answer a 0x0 configure after the transaction timed out.
    // Use the configure applied to this buffer. A newer request may already
    // have been sent, and the previous buffer may still be maximized.
    const current = &toplevel.wlr_toplevel.current;
    if (window.policy_state.needs_normal_size and toplevel.configure_state != .inflight and
        current.width == 0 and current.height == 0 and
        toplevel.wlr_toplevel.base.surface.current.committed.buffer and !toplevel.geometry.empty())
    {
        window.policy_state.needs_normal_size = false;
        server.wm.dirtyWindowing();
    }

    // A surface commit may create or replace scene buffers. Restore the
    // compositor-owned opacity and corner metadata after wlroots updates them.
    if (mapped) window.applySurfaceVisualState();
}

fn handleRequestShowWindowMenu(
    listener: *wl.Listener(*wlr.XdgToplevel.event.ShowWindowMenu),
    event: *wlr.XdgToplevel.event.ShowWindowMenu,
) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_show_window_menu", listener);
    toplevel.window.wm_scheduled.show_window_menu_requested = .{
        .x = event.x - toplevel.geometry.x,
        .y = event.y - toplevel.geometry.y,
    };
    server.wm.dirtyWindowing();
}

fn handleRequestFullscreen(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_fullscreen", listener);
    toplevel.window.force_configure = true;
    if (toplevel.wlr_toplevel.requested.fullscreen) {
        if (toplevel.wlr_toplevel.requested.fullscreen_output) |wlr_output| {
            const output: *Output = @ptrCast(@alignCast(wlr_output.data));
            toplevel.window.wm_scheduled.fullscreen_requested = .{ .fullscreen = output };
        } else {
            toplevel.window.wm_scheduled.fullscreen_requested = .{ .fullscreen = null };
        }
    } else {
        toplevel.window.wm_scheduled.fullscreen_requested = .exit;
    }
    server.wm.dirtyWindowing();
}

fn handleRequestMaximize(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_maximize", listener);
    // Initial placement reads the latest request once the workspace is known.
    if (server.aqueous.mode.runsInternal() and toplevel.window.state != .initialized and
        toplevel.window.state != .mapped) return;
    if (toplevel.wlr_toplevel.requested.maximized) {
        toplevel.window.wm_scheduled.maximize_requested = .maximize;
    } else {
        toplevel.window.wm_scheduled.maximize_requested = .unmaximize;
    }
    server.wm.dirtyWindowing();
}

fn handleRequestMinimize(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_minimize", listener);
    toplevel.window.wm_scheduled.minimize_requested = .minimize;
    server.wm.dirtyWindowing();
}

fn handleRequestMove(
    listener: *wl.Listener(*wlr.XdgToplevel.event.Move),
    event: *wlr.XdgToplevel.event.Move,
) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_move", listener);
    const seat: *Seat = @ptrCast(@alignCast(event.seat.seat.data));

    // Moving windows with touch or tablet tool is not yet supported.
    if (seat.wlr_seat.validatePointerGrabSerial(null, event.serial)) {
        toplevel.window.wm_scheduled.pointer_move_requested = seat;
        server.wm.dirtyWindowing();
    }
}

fn handleRequestResize(listener: *wl.Listener(*wlr.XdgToplevel.event.Resize), event: *wlr.XdgToplevel.event.Resize) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("request_resize", listener);
    const seat: *Seat = @ptrCast(@alignCast(event.seat.seat.data));

    // Resizing windows with touch or tablet tool is not yet supported.
    if (seat.wlr_seat.validatePointerGrabSerial(null, event.serial)) {
        toplevel.window.wm_scheduled.pointer_resize_requested = .{
            .seat = seat,
            .edges = @bitCast(event.edges),
        };
        server.wm.dirtyWindowing();
    }
}

fn handleSetParent(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("set_parent", listener);
    if (toplevel.wlr_toplevel.parent == null) {
        toplevel.window.policy_state.cancelPendingNaturalSize();
        toplevel.window.policy_state.auto_float_parent = 0;
    }
    server.wm.dirtyWindowing();
}

/// Called when the client sets / updates its title
fn handleSetTitle(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("set_title", listener);
    toplevel.window.notifyTitle();
}

/// Called when the client sets / updates its app_id
fn handleSetAppId(listener: *wl.Listener(void)) void {
    const toplevel: *XdgToplevel = @fieldParentPtr("set_app_id", listener);
    toplevel.window.notifyAppId();
}
