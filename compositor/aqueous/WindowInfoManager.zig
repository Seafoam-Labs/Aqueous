// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Aqueous-specific extension of ext_foreign_toplevel_handle_v1.
//! Snapshot requests retain no Window pointer; layout control is output-scoped.

const WindowInfoManager = @This();

const std = @import("std");
const build_options = @import("build_options");
const wl = @import("wayland").server.wl;
const aqueous = @import("wayland").server.aqueous;
const wlr = @import("wlroots");
const c = @import("c");

const server = &@import("main.zig").server;
const SceneNodeData = @import("SceneNodeData.zig");
const Window = @import("Window.zig");
const Aqueous = @import("wm/Aqueous.zig");
const InputManager = @import("InputManager.zig");
const util = @import("util.zig");

const log = std.log.scoped(.wm);
extern fn getenv([*:0]const u8) ?[*:0]const u8;

// Opt-in, read-only diagnostics for timing-sensitive lifecycle tests. Scene
// requests do not schedule frames, unlike screencopy, so inspect these before
// taking a screenshot of a potentially stalled output.
var window_state_diagnostics: ?bool = null;

pub fn windowStateDiagnostics() bool {
    if (window_state_diagnostics) |enabled| return enabled;
    const value = getenv("AQUEOUS_DEBUG_WINDOW_STATE") orelse {
        window_state_diagnostics = false;
        return false;
    };
    const enabled = std.mem.eql(u8, std.mem.span(value), "1");
    window_state_diagnostics = enabled;
    return enabled;
}

global: *wl.Global,
server_destroy: wl.Listener(*wl.Server) = .init(handleServerDestroy),

pub fn init(manager: *WindowInfoManager) !void {
    manager.* = .{
        .global = try wl.Global.create(
            server.wl_server,
            aqueous.WindowInfoManagerV1,
            12,
            *WindowInfoManager,
            manager,
            bind,
        ),
    };
    server.wl_server.addDestroyListener(&manager.server_destroy);
}

fn handleServerDestroy(listener: *wl.Listener(*wl.Server), _: *wl.Server) void {
    const manager: *WindowInfoManager = @fieldParentPtr("server_destroy", listener);
    manager.global.destroy();
}

fn bind(client: *wl.Client, _: *WindowInfoManager, version: u32, id: u32) void {
    const resource = aqueous.WindowInfoManagerV1.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    resource.setHandler(?*anyopaque, handleManagerRequest, null, null);
}

fn handleManagerRequest(
    resource: *aqueous.WindowInfoManagerV1,
    request: aqueous.WindowInfoManagerV1.Request,
    _: ?*anyopaque,
) void {
    switch (request) {
        .get_unmanaged_snapshot => |args| sendUnmanagedSnapshot(resource, args.id),
        .get_window_info => |args| sendSnapshot(resource, args.id, args.toplevel),
        .get_scene_snapshot => |args| sendSceneSnapshot(resource, args.id),
        .get_overlay_plane_snapshot => |args| sendOverlayPlaneSnapshot(resource, args.id),
        .get_active_workspace_layout => |args| sendActiveWorkspaceLayout(resource, std.mem.span(args.output)),
        .set_active_workspace_layout => |args| {
            const output = std.mem.span(args.output);
            const status = server.aqueous.setActiveWorkspaceLayout(output, std.mem.span(args.layout));
            if (status == .success) {
                sendActiveWorkspaceLayout(resource, output);
            } else {
                resource.sendActiveWorkspaceLayout(
                    @fromBackingInt(@intCast(@backingInt(status))),
                    args.output,
                    0,
                    "",
                );
            }
        },
        .get_cursor_theme => sendCursorTheme(resource, .success),
        .set_cursor_theme => |args| {
            const status = server.input_manager.setCursorConfig(std.mem.span(args.name), args.size);
            sendCursorTheme(resource, status);
        },
        .get_cursor_position => sendCursorPosition(resource),
        .destroy => {},
    }
}

fn sendCursorTheme(manager: *aqueous.WindowInfoManagerV1, status: InputManager.CursorConfigStatus) void {
    const config = &server.input_manager.cursor_config;
    manager.sendCursorTheme(switch (status) {
        .success => .success,
        .invalid_theme => .invalid_theme,
        .invalid_size => .invalid_size,
        .load_failed => .load_failed,
        .environment_failed => .environment_failed,
    }, config.themeZ().ptr, config.size);
}

fn sendCursorPosition(manager: *aqueous.WindowInfoManagerV1) void {
    const position = server.aqueous.api.pointerPosition() orelse {
        manager.sendCursorPosition(0, 0, "");
        return;
    };
    const output_name: [*:0]const u8 = if (server.aqueous.api.pointerOutputId()) |output_id| blk: {
        var outputs = server.om.outputs.iterator(.forward);
        while (outputs.next()) |output| {
            if (output.policyId() != output_id) continue;
            if (output.wlr_output) |wlr_output| break :blk wlr_output.name;
        }
        break :blk "";
    } else "";
    manager.sendCursorPosition(position.x, position.y, output_name);
}

fn splitU64(value: u64) struct { u32, u32 } {
    return .{ @truncate(value >> 32), @truncate(value) };
}

fn sendOverlayPlaneSnapshot(manager: *aqueous.WindowInfoManagerV1, id: u32) void {
    // Manager version 10 is the first bind that knows snapshot version 2;
    // older binds must keep receiving the version 1 event set.
    const version: u32 = if (manager.getVersion() >= 10) 2 else 1;
    const snapshot = aqueous.OverlayPlaneSnapshotV1.create(manager.getClient(), version, id) catch {
        manager.getClient().postNoMemory();
        return;
    };
    snapshot.setHandler(?*anyopaque, handleOverlayPlaneSnapshotRequest, null, null);

    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        const state = output.overlaySnapshot();
        const candidate_hi, const candidate_lo = splitU64(state.candidate_id);
        const modifier_hi, const modifier_lo = splitU64(state.modifier);
        snapshot.sendOutputState(
            wlr_output.name,
            @intFromBool(state.enabled),
            @fromBackingInt(@intCast(@backingInt(state.capability))),
            @fromBackingInt(@intCast(@backingInt(state.phase))),
            @fromBackingInt(@intCast(@backingInt(state.reason))),
            candidate_hi,
            candidate_lo,
            state.destination.x,
            state.destination.y,
            state.destination.width,
            state.destination.height,
            state.format,
            modifier_hi,
            modifier_lo,
            state.backoff_remaining_ms,
        );
        const attempts_hi, const attempts_lo = splitU64(state.counters.attempts);
        const accepted_hi, const accepted_lo = splitU64(state.counters.accepted_tests);
        const rejected_hi, const rejected_lo = splitU64(state.counters.backend_rejections);
        const skips_hi, const skips_lo = splitU64(state.counters.backoff_skips);
        const fallback_hi, const fallback_lo = splitU64(state.counters.fallback_retries);
        const promotions_hi, const promotions_lo = splitU64(state.counters.promotions);
        const demotions_hi, const demotions_lo = splitU64(state.counters.demotions);
        snapshot.sendOutputCounters(
            wlr_output.name,
            attempts_hi,
            attempts_lo,
            accepted_hi,
            accepted_lo,
            rejected_hi,
            rejected_lo,
            skips_hi,
            skips_lo,
            fallback_hi,
            fallback_lo,
            promotions_hi,
            promotions_lo,
            demotions_hi,
            demotions_lo,
        );
        if (version >= 2) {
            snapshot.sendOutputScanout(wlr_output.name, @intFromBool(state.full_output_scanout));
        }
    }
    snapshot.sendDone();
}

fn handleOverlayPlaneSnapshotRequest(
    _: *aqueous.OverlayPlaneSnapshotV1,
    request: aqueous.OverlayPlaneSnapshotV1.Request,
    _: ?*anyopaque,
) void {
    switch (request) {
        .destroy => {},
    }
}

fn sendActiveWorkspaceLayout(manager: *aqueous.WindowInfoManagerV1, output: []const u8) void {
    const output_z = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{output}, 0) catch {
        manager.getClient().postNoMemory();
        return;
    };
    defer std.heap.c_allocator.free(output_z);
    const current = server.aqueous.activeWorkspaceLayout(output) orelse {
        manager.sendActiveWorkspaceLayout(.output_not_found, output_z.ptr, 0, "");
        return;
    };
    manager.sendActiveWorkspaceLayout(
        .success,
        output_z.ptr,
        current.workspace,
        Aqueous.layoutName(current.layout).ptr,
    );
}

fn sendSceneSnapshot(manager: *aqueous.WindowInfoManagerV1, id: u32) void {
    const snapshot = aqueous.SceneSnapshotV1.create(manager.getClient(), 1, id) catch {
        manager.getClient().postNoMemory();
        return;
    };
    snapshot.setHandler(?*anyopaque, handleSceneSnapshotRequest, null, null);

    var context: SceneSnapshotContext = .{ .snapshot = snapshot };
    sendSceneNode(&context, &server.scene.wlr_scene.tree.node, 0);
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const state = output.retry;
        var buffer: [512]u8 = undefined;
        const label = std.mem.printSentinel(&buffer, "output-retry output={s} pending={} failures={} total_failures={} retries={} deadline_ms={} stage={s} recovery_commit={?} presented_commit={?}", .{ output.policyName(), state.pending, state.failures, state.total_failures, state.retries, state.deadline_ms, @tagName(state.last_stage), state.recovery_commit, state.presented_commit }, 0) catch continue;
        // Synthetic diagnostic node; reads never damage or schedule the scene.
        snapshot.sendNode(context.next_id, 0, label.ptr, .tree, 1, 0, 0, 0, 0);
        context.next_id +%= 1;
    }
    snapshot.sendDone();
}

fn handleSceneSnapshotRequest(
    _: *aqueous.SceneSnapshotV1,
    request: aqueous.SceneSnapshotV1.Request,
    _: ?*anyopaque,
) void {
    switch (request) {
        .destroy => {},
    }
}

const SceneSnapshotContext = struct {
    snapshot: *aqueous.SceneSnapshotV1,
    next_id: u32 = 1,
};

fn sendSceneNode(context: *SceneSnapshotContext, node: *wlr.SceneNode, parent_id: u32) void {
    const id = context.next_id;
    context.next_id +%= 1;
    if (context.next_id == 0) context.next_id = 1;

    var label_buffer: [512]u8 = undefined;
    const label = sceneNodeLabel(node, &label_buffer);
    const width, const height = sceneNodeDimensions(node);
    context.snapshot.sendNode(
        id,
        parent_id,
        label.ptr,
        switch (node.type) {
            .tree => .tree,
            .rect => .rect,
            .buffer => .buffer,
        },
        @intFromBool(node.enabled),
        node.x,
        node.y,
        width,
        height,
    );

    if (node.type == .tree) {
        const tree: *wlr.SceneTree = @fieldParentPtr("node", node);
        var it = tree.children.iterator(.forward);
        while (it.next()) |child| sendSceneNode(context, child, id);
    }
}

fn sceneNodeDimensions(node: *wlr.SceneNode) struct { i32, i32 } {
    return switch (node.type) {
        .tree => .{ 0, 0 },
        .rect => blk: {
            const rect = wlr.SceneRect.fromNode(node);
            break :blk .{ rect.width, rect.height };
        },
        .buffer => blk: {
            const scene_buffer = wlr.SceneBuffer.fromNode(node);
            if (scene_buffer.dst_width > 0 and scene_buffer.dst_height > 0) {
                break :blk .{ scene_buffer.dst_width, scene_buffer.dst_height };
            }
            if (scene_buffer.buffer) |buffer| break :blk .{ buffer.width, buffer.height };
            break :blk .{ 0, 0 };
        },
    };
}

fn sceneNodeLabel(node: *wlr.SceneNode, buffer: *[512]u8) [:0]const u8 {
    const scene = &server.scene;
    if (node == &scene.wlr_scene.tree.node) return "scene";
    if (node == &scene.interactive_tree.node) return "interactive";
    if (node == &scene.drag_icons.node) return "drag icons";
    if (node == &scene.hidden_tree.node) return "hidden staging";
    if (node == &scene.normal_tree.node) return "normal session";
    if (node == &scene.locked_tree.node) return "locked session";
    if (node == &scene.layers.background.node) return "layer: background";
    if (node == &scene.layers.bottom.node) return "layer: bottom";
    if (node == &scene.layers.wm.node) return "layer: windows";
    if (node == &scene.layers.top.node) return "layer: top";
    if (node == &scene.layers.fullscreen.node) return "layer: fullscreen";
    if (node == &scene.layers.pip.node) return "layer: picture-in-picture";
    if (node == &scene.layers.overlay.node) return "layer: overlay";
    if (node == &scene.layers.popups.node) return "layer: popups";
    if (build_options.xwayland and node == &scene.layers.override_redirect.node) {
        return "layer: XWayland override-redirect";
    }
    if (server.background_effect_manager.forNode(node)) |attachment| {
        if (attachment.marker) |marker| if (node == &marker.node) return "native background blur marker";
    }
    if (server.overview.nodeLabel(node, buffer)) |label| return label;

    if (SceneNodeData.fromNode(node)) |owner| switch (owner.data) {
        .drag_icon => return "drag icon",
        .window => |window| return windowNodeLabel(window, node, buffer),
        .shell_surface => |surface| {
            if (node == &surface.tree.node) return "shell surface";
            if (node == &surface.popup_tree.node) return "shell surface popups";
        },
        .lock_surface => |surface| if (node == &surface.tree.node) return "lock surface",
        .layer_surface => |surface| {
            if (node == &surface.scene_layer_surface.tree.node) {
                return std.mem.printSentinel(buffer, "layer surface: {s}", .{surface.wlr_layer_surface.namespace}, 0) catch "layer surface";
            }
            if (node == &surface.blur_marker.node) {
                return "layer backdrop blur marker";
            }
            if (node == &surface.popup_tree.node) return "layer surface popups";
        },
        .override_redirect => |surface| if (build_options.xwayland) {
            if (surface.surface_tree) |tree| {
                if (node == &tree.node) return "XWayland override-redirect";
            }
        },
    };

    var popups = server.layer_shell.popups.iterator();
    while (popups.next()) |popup| {
        if (popup.layer_owner == null or !popup.ownsNode(node)) continue;
        if (node == &popup.tree.node) return "layer XDG popup";
        if (node == &popup.blur_marker.node) {
            return "layer popup backdrop blur marker";
        }
    }

    return switch (node.type) {
        .tree => "tree",
        .rect => "rect",
        .buffer => if (wlr.SceneSurface.tryFromBuffer(wlr.SceneBuffer.fromNode(node)) != null)
            "surface buffer"
        else
            "buffer",
    };
}

fn windowNodeLabel(window: *Window, node: *wlr.SceneNode, buffer: *[512]u8) [:0]const u8 {
    if (node == &window.tree.node) {
        // Backend teardown may precede destruction of the scene node by a
        // transaction. Its title accessor is already invalid in that interval.
        if (window.impl == .destroying) return "window: destroying";
        const title = if (window.getTitle()) |title| std.mem.span(title) else "untitled";
        if (windowStateDiagnostics()) {
            const requested = window.rendering_requested;
            var px: f64 = 0;
            var py: f64 = 0;
            var lx: f64 = 0;
            var ly: f64 = 0;
            _ = c.wlr_scene_node_presentation_coords(@ptrCast(node), &px, &py);
            _ = c.wlr_scene_node_coords_f64(@ptrCast(node), &lx, &ly);
            return std.mem.printSentinel(buffer, "window: {s} {{state={s} hidden={} overview={} anim={} presentation={d:.2},{d:.2} pos={d:.1},{d:.1} target={d:.1},{d:.1} clip={d},{d},{d},{d} configure={s}}}", .{ title[0..@min(title.len, 80)], @tagName(window.state), requested.hidden, window.overview_hidden, window.anim_active, px - lx, py - ly, window.anim_x, window.anim_y, window.anim_target_x, window.anim_target_y, requested.clip.x, requested.clip.y, requested.clip.width, requested.clip.height, if (window.impl == .toplevel) @tagName(window.impl.toplevel.configure_state) else "x11" }, 0) catch "window diagnostics overflow";
        }
        return std.mem.printSentinel(buffer, "window: {s}", .{title}, 0) catch "window";
    }
    if (node == &window.popup_tree.node) return "window popups";
    if (node == &window.fullscreen_background.node) return "fullscreen background";
    if (node == &window.blur_marker.node) return "backdrop blur marker";
    if (node == &window.decorations_below_tree.node) return "decorations below";
    if (node == &window.surfaces.tree.node) return "live surfaces";
    if (node == &window.surfaces.saved_tree.node) return "saved surfaces";
    if (node == &window.border.rounded_outline.node) return "border: rounded outline";
    if (node == &window.border.left.node) return "border: left";
    if (node == &window.border.right.node) return "border: right";
    if (node == &window.border.top.node) return "border: top";
    if (node == &window.border.bottom.node) return "border: bottom";
    if (node == &window.decorations_above_tree.node) return "decorations above";
    if (node.type == .buffer and windowStateDiagnostics()) {
        const scene_buffer = wlr.SceneBuffer.fromNode(node);
        return std.mem.printSentinel(buffer, "window surface buffer {{opacity={d:.3}}}", .{scene_buffer.opacity}, 0) catch "window surface buffer";
    }
    return switch (node.type) {
        .tree => "window subtree",
        .rect => "window rect",
        .buffer => "window surface buffer",
    };
}

fn sendSnapshot(
    manager: *aqueous.WindowInfoManagerV1,
    id: u32,
    foreign_resource: *@import("wayland").server.ext.ForeignToplevelHandleV1,
) void {
    const foreign = wlr.ExtForeignToplevelHandleV1.fromResource(@ptrCast(foreign_resource)) orelse {
        manager.postError(.invalid_toplevel, "foreign toplevel is not owned by Aqueous");
        return;
    };
    const window: *Window = @ptrCast(@alignCast(foreign.data orelse {
        manager.postError(.invalid_toplevel, "foreign toplevel is no longer mapped");
        return;
    }));

    const info = aqueous.WindowInfoV1.create(manager.getClient(), manager.getVersion(), id) catch {
        manager.getClient().postNoMemory();
        return;
    };
    info.setHandler(?*anyopaque, handleInfoRequest, null, null);

    const snapshot = window.infoSnapshot();
    info.sendBackend(switch (snapshot.backend) {
        .xdg => .xdg,
        .xwayland => .xwayland,
    });
    if (manager.getVersion() >= 8) {
        if (snapshot.tag) |tag| info.sendTag(tag);
        if (snapshot.description) |description| info.sendDescription(description);
    }
    if (snapshot.app_id) |app_id| info.sendAppId(app_id);
    if (snapshot.class) |class| info.sendClass(class);
    if (snapshot.output) |output| info.sendOutput(output);
    if (snapshot.workspace != 0) info.sendWorkspace(snapshot.workspace);
    info.sendGeometry(
        snapshot.geometry.x,
        snapshot.geometry.y,
        snapshot.geometry.width,
        snapshot.geometry.height,
    );
    info.sendState(.{
        .focused = snapshot.focused,
        .floating = snapshot.floating,
        .fullscreen = snapshot.fullscreen,
        .maximized = snapshot.maximized,
        .minimized = snapshot.minimized,
        .visible = snapshot.visible,
        .always_above = snapshot.always_above,
        .always_below = snapshot.always_below,
        .snapped = snapshot.snapped,
        .fixed_position = snapshot.fixed_position,
        .skip_switcher = snapshot.skip_switcher,
        .skip_taskbar = snapshot.skip_taskbar,
        // The pinned bit was added with manager version 11; older binds keep
        // receiving the version 10 bit set.
        .pinned = manager.getVersion() >= 11 and snapshot.pinned,
    });
    info.sendLayout(snapshot.layout.ptr);
    // Content-type reporting was added with manager version 4; older clients
    // bind below that and must not receive the new event opcode.
    const supports_content_type = manager.getVersion() >= 4;
    if (supports_content_type and snapshot.content_type != .none) {
        info.sendContentType(@intCast(@backingInt(snapshot.content_type)));
    }
    if (manager.getVersion() >= 6) sendDecorationSnapshot(info, window);

    const fingerprint = window.matchedRuleFingerprint();
    if (fingerprint != 0) {
        for (server.aqueous.rules.rules, 0..) |rule, index| {
            if (rule.matcherFingerprint() != fingerprint) continue;
            info.sendMatchedRule(@intCast(index + 1));
            if (rule.app_id) |pattern| sendRuleMatcher(info, .app_id, pattern);
            if (rule.class) |pattern| sendRuleMatcher(info, .class, pattern);
            if (rule.title) |pattern| sendRuleMatcher(info, .title, pattern);
            if (manager.getVersion() >= 8) if (rule.tag) |pattern| sendRuleMatcher(info, .tag, pattern);
            if (supports_content_type) if (rule.content_type) |content_type| {
                sendRuleMatcher(info, .content_type, @tagName(content_type));
            };
            break;
        }
    }
    info.sendDone();
}

fn sendDecorationSnapshot(info: *aqueous.WindowInfoV1, window: *const Window) void {
    const unavailable = .{
        aqueous.WindowInfoV1.DecorationCapability.unavailable,
        aqueous.WindowInfoV1.DecorationMode.client_side,
        aqueous.WindowInfoV1.DecorationMode.client_side,
        false,
    };
    const capability, const requested, const effective, const pending = switch (window.impl) {
        .toplevel => |*toplevel| if (toplevel.decoration) |decoration| .{
            aqueous.WindowInfoV1.DecorationCapability.xdg_decoration,
            decorationMode(decoration.wlr_decoration.requested_mode),
            decorationMode(decoration.wlr_decoration.current.mode),
            toplevel.decoration_configure_pending,
        } else unavailable,
        .xwayland, .destroying => unavailable,
    };
    info.sendDecoration(capability, requested, effective, @intFromBool(pending));
}

fn decorationMode(mode: wlr.XdgToplevelDecorationV1.Mode) aqueous.WindowInfoV1.DecorationMode {
    return switch (mode) {
        .none => .none,
        .client_side => .client_side,
        .server_side => .server_side,
    };
}

fn handleInfoRequest(
    _: *aqueous.WindowInfoV1,
    request: aqueous.WindowInfoV1.Request,
    _: ?*anyopaque,
) void {
    switch (request) {
        .destroy => {},
    }
}

fn sendRuleMatcher(
    info: *aqueous.WindowInfoV1,
    matcher: aqueous.WindowInfoV1.Matcher,
    pattern: []const u8,
) void {
    const terminated = util.gpa.dupeSentinel(u8, pattern, 0) catch {
        log.err("out of memory while publishing rule matcher", .{});
        return;
    };
    defer util.gpa.free(terminated);
    info.sendRuleMatcher(matcher, terminated.ptr);
}

fn sendUnmanagedSnapshot(manager: *aqueous.WindowInfoManagerV1, id: u32) void {
    const snapshot = aqueous.UnmanagedSnapshotV1.create(manager.getClient(), 1, id) catch {
        manager.getClient().postNoMemory();
        return;
    };
    snapshot.setHandler(?*anyopaque, handleUnmanagedRequest, null, null);
    var arena = std.heap.ArenaAllocator.init(util.gpa);
    defer arena.deinit();
    var json: std.Io.Writer.Allocating = .init(arena.allocator());
    writeUnmanagedSnapshot(arena.allocator(), &json) catch {
        manager.getClient().postImplementationError("Unmanaged surface snapshot exceeds limits or allocation failed");
        return;
    };
    const bytes = json.written();
    var offset: usize = 0;
    while (offset < bytes.len) {
        const part = bytes[offset..@min(bytes.len, offset + 3000)];
        var array: wl.Array = .{ .size = part.len, .alloc = part.len, .data = @constCast(part.ptr) };
        snapshot.sendData(&array);
        offset += part.len;
    }
    snapshot.sendDone();
}

fn writeUnmanagedSnapshot(a: std.mem.Allocator, buffer: *std.Io.Writer.Allocating) !void {
    const writer = &buffer.writer;
    try writer.writeByte('[');
    if (build_options.xwayland) {
        var cursor = @import("XwaylandOverrideRedirect.zig").first;
        var first = true;
        while (cursor) |popup| : (cursor = popup.next) {
            if (popup.surface_tree == null) continue;
            if (!first) try writer.writeByte(',');
            first = false;
            try std.json.Stringify.value(try popup.snapshot(a), .{}, writer);
            if (buffer.written().len > 2 * 1024 * 1024 - 1) return error.StateTooLarge;
        }
    }
    try writer.writeByte(']');
}

fn handleUnmanagedRequest(resource: *aqueous.UnmanagedSnapshotV1, request: aqueous.UnmanagedSnapshotV1.Request, _: ?*anyopaque) void {
    switch (request) {
        .destroy => resource.destroy(),
    }
}
