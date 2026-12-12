// SPDX-FileCopyrightText: © 2024 The River Developers
// SPDX-License-Identifier: GPL-3.0-only

const Scene = @This();

const std = @import("std");
const assert = std.debug.assert;
const build_options = @import("build_options");
const c = @import("c");
const wlr = @import("wlroots");
const zwlr = @import("wayland").server.zwlr;

const server = &@import("main.zig").server;

const Window = @import("Window.zig");
const SceneNodeData = @import("SceneNodeData.zig");
const SnapOverlay = @import("SnapOverlay.zig");
const DragOverlay = @import("DragOverlay.zig");
const fx = @import("fx.zig");
const scene_buffer_clone = @import("scene_buffer_clone.zig");
const color_management = @import("color_management.zig");
const EffectMetadata = @import("render/EffectMetadata.zig");

/// Resolve render policy before a snapshot loses access to its live surface.
/// Already-frozen snapshots retain their own policy when cloned again.
pub fn bufferHdrPolicy(buffer: *wlr.SceneBuffer) EffectMetadata.SnapshotHdrPolicy {
    if (comptime !build_options.vulkan_effects) return .{};
    if (server.effect_metadata.bufferData(buffer)) |effect| {
        if (effect.snapshot_hdr) |policy| return policy;
    }
    const native_windows_hdr = if (wlr.SceneSurface.tryFromBuffer(buffer)) |surface|
        color_management.surfaceHasWindowsHdrDescription(surface.surface)
    else
        false;
    const owner = SceneNodeData.fromNode(&buffer.node) orelse return .{ .native_windows_hdr = native_windows_hdr };
    return .{
        .eligible = switch (owner.data) {
            .window => |window| window.hdr_expand_rule orelse
                (window.wm_requested.fullscreen != null or window.content_type == .game),
            else => false,
        },
        .native_windows_hdr = native_windows_hdr,
    };
}

wlr_scene: *wlr.Scene,
/// All windows, status bars, drowdown menus, etc. that can recieve pointer events and similar.
interactive_tree: *wlr.SceneTree,
/// Drag icons, which cannot recieve e.g. pointer events and are therefore kept
/// in a separate tree from the interactive tree.
drag_icons: *wlr.SceneTree,
snap_overlay: ?SnapOverlay,
/// Input-inert tiled-drop preview, kept under drag_icons (outside the
/// interactive tree) so it can never become a pointer hit-test result.
drag_overlay: DragOverlay,
/// Always disabled, used for staging changes
/// TODO can this be refactored away?
hidden_tree: *wlr.SceneTree,
/// Direct child of interactive_tree, disabled when the session is locked
normal_tree: *wlr.SceneTree,
/// Direct child of interactive_tree, enabled when the session is locked
locked_tree: *wlr.SceneTree,

/// All direct children of the normal_tree scene node
layers: struct {
    /// Background layer shell layer
    background: *wlr.SceneTree,
    /// Bottom layer shell layer
    bottom: *wlr.SceneTree,
    /// Windows and shell surfaces of the window manager
    wm: *wlr.SceneTree,
    /// Top layer shell layer
    top: *wlr.SceneTree,
    /// Fullscreen windows and river shell surfaces placed above them.
    fullscreen: *wlr.SceneTree,
    /// Picture-in-picture windows: above fullscreen windows and shell surfaces
    /// so a video pop-out stays visible over games and players, below the
    /// layer-shell overlay (notifications, lock screen).
    pip: *wlr.SceneTree,
    /// The pinboard overlay: the pinned window shown above every workspace's
    /// content (including fullscreen), below the layer-shell overlay.
    pinboard: *wlr.SceneTree,
    /// Overlay layer shell layer
    overlay: *wlr.SceneTree,
    /// Popups from xdg-shell and input-method-v2 clients
    popups: *wlr.SceneTree,
    /// Xwayland override redirect windows are a legacy wart that decide where
    /// to place themselves in layout coordinates. Unfortunately this is how
    /// X11 decided to make dropdown menus and the like possible.
    override_redirect: if (build_options.xwayland) *wlr.SceneTree else void,
},

pub fn init(scene: *Scene) !void {
    const wlr_scene = try wlr.Scene.create();
    errdefer wlr_scene.tree.node.destroy();

    if (server.linux_dmabuf) |linux_dmabuf| wlr_scene.setLinuxDmabufV1(linux_dmabuf);
    if (server.color_manager) |color_manager| wlr_scene.setColorManagerV1(color_manager);

    const interactive_tree = try wlr_scene.tree.createSceneTree();
    const drag_icons = try wlr_scene.tree.createSceneTree();
    const drag_overlay = try DragOverlay.init(drag_icons);
    const hidden_tree = try wlr_scene.tree.createSceneTree();
    hidden_tree.node.setEnabled(false);

    const normal_tree = try interactive_tree.createSceneTree();
    const locked_tree = try interactive_tree.createSceneTree();
    locked_tree.node.setEnabled(false);

    scene.* = .{
        .wlr_scene = wlr_scene,
        .interactive_tree = interactive_tree,
        .drag_icons = drag_icons,
        .snap_overlay = null,
        .drag_overlay = drag_overlay,
        .hidden_tree = hidden_tree,
        .normal_tree = normal_tree,
        .locked_tree = locked_tree,
        .layers = .{
            .background = try normal_tree.createSceneTree(),
            .bottom = try normal_tree.createSceneTree(),
            .wm = try normal_tree.createSceneTree(),
            .top = try normal_tree.createSceneTree(),
            .fullscreen = try normal_tree.createSceneTree(),
            .pip = try normal_tree.createSceneTree(),
            .pinboard = try normal_tree.createSceneTree(),
            .overlay = try normal_tree.createSceneTree(),
            .popups = try normal_tree.createSceneTree(),
            .override_redirect = if (build_options.xwayland) try normal_tree.createSceneTree(),
        },
    };
}

pub const AtResult = struct {
    node: *wlr.SceneNode,
    surface: ?*wlr.Surface,
    sx: f64,
    sy: f64,
    data: SceneNodeData.Data,
};

/// Return information about what is currently rendered in the interactive_tree
/// tree at the given layout coordinates, taking surface input regions into account.
pub fn at(scene: *const Scene, lx: f64, ly: f64) ?AtResult {
    var sx: f64 = undefined;
    var sy: f64 = undefined;
    const node = scene.interactive_tree.node.at(lx, ly, &sx, &sy) orelse return null;

    return resultFromNode(node, sx, sy);
}

/// Search each leaf through wlroots so input regions and fractional scene
/// projection use the same implementation as ordinary picking.
pub fn atDrag(scene: *const Scene, lx: f64, ly: f64, excluded: ?*Window) ?AtResult {
    const window = excluded orelse return scene.at(lx, ly);
    return dragNodeAt(&scene.interactive_tree.node, lx, ly, window);
}

fn dragNodeAt(node: *wlr.SceneNode, lx: f64, ly: f64, excluded: *Window) ?AtResult {
    if (!node.enabled) return null;
    if (SceneNodeData.fromNode(node)) |data| {
        if (data.data == .window and data.data.window == excluded) return null;
    }
    if (node.type == .tree) {
        var children = wlr.SceneTree.fromNode(node).children.iterator(.reverse);
        while (children.next()) |child| {
            if (dragNodeAt(child, lx, ly, excluded)) |result| return result;
        }
        return null;
    }
    var sx: f64 = undefined;
    var sy: f64 = undefined;
    const hit = node.at(lx, ly, &sx, &sy) orelse return null;
    return resultFromNode(hit, sx, sy);
}

fn resultFromNode(node: *wlr.SceneNode, sx: f64, sy: f64) ?AtResult {
    const surface: ?*wlr.Surface = blk: {
        if (node.type == .buffer) {
            const scene_buffer = wlr.SceneBuffer.fromNode(node);
            if (wlr.SceneSurface.tryFromBuffer(scene_buffer)) |scene_surface| {
                break :blk scene_surface.surface;
            }
        }
        break :blk null;
    };

    if (SceneNodeData.fromNode(node)) |scene_node_data| {
        return .{
            .node = node,
            .surface = surface,
            .sx = sx,
            .sy = sy,
            .data = scene_node_data.data,
        };
    } else {
        return null;
    }
}

pub fn layerSurfaceTree(scene: *Scene, layer: zwlr.LayerShellV1.Layer) *wlr.SceneTree {
    return switch (layer) {
        .background => scene.layers.background,
        .bottom => scene.layers.bottom,
        .top => scene.layers.top,
        .overlay => scene.layers.overlay,
        _ => unreachable,
    };
}

pub const SaveableSurfaces = struct {
    enabled: bool,
    saved: bool,
    tree: *wlr.SceneTree,
    saved_tree: *wlr.SceneTree,

    pub fn init(parent: *wlr.SceneTree) !SaveableSurfaces {
        const surfaces: SaveableSurfaces = .{
            .enabled = true,
            .saved = false,
            .tree = try parent.createSceneTree(),
            .saved_tree = try parent.createSceneTree(),
        };
        surfaces.syncEnabled();
        return surfaces;
    }

    fn syncEnabled(surfaces: *const SaveableSurfaces) void {
        // Zig 0.16 may pass a computed `true` to a C `_Bool` parameter as
        // 0xff. Route these expressions through an integer C shim so wlroots
        // always stores a canonical 0 or 1 in the scene node.
        c.aqueous_scene_node_set_enabled(
            @ptrCast(&surfaces.tree.node),
            @intFromBool(surfaces.enabled and !surfaces.saved),
        );
        c.aqueous_scene_node_set_enabled(
            @ptrCast(&surfaces.saved_tree.node),
            @intFromBool(surfaces.enabled and surfaces.saved),
        );
    }

    pub fn setEnabled(surfaces: *SaveableSurfaces, enabled: bool) void {
        if (enabled == surfaces.enabled) return;
        surfaces.enabled = enabled;
        surfaces.syncEnabled();
    }

    pub fn save(surfaces: *SaveableSurfaces) void {
        if (surfaces.saved) return;
        assert(surfaces.tree.node.enabled == surfaces.enabled);
        assert(!surfaces.saved_tree.node.enabled);
        assert(surfaces.saved_tree.children.empty());
        surfaces.tree.node.forEachBuffer(*wlr.SceneTree, saveSurfaceTreeIter, surfaces.saved_tree);
        surfaces.saved = true;
        surfaces.syncEnabled();
    }

    fn saveSurfaceTreeIter(
        buffer: *wlr.SceneBuffer,
        sx: c_int,
        sy: c_int,
        saved_tree: *wlr.SceneTree,
    ) void {
        _ = cloneBuffer(saved_tree, buffer, sx, sy);
    }

    fn cloneBuffer(
        target: *wlr.SceneTree,
        buffer: *wlr.SceneBuffer,
        sx: c_int,
        sy: c_int,
    ) ?*wlr.SceneBuffer {
        const scene_buffer = scene_buffer_clone.clone(target, buffer, sx, sy) catch {
            std.log.err("out of memory", .{});
            return null;
        };
        fx.copyBufferFx(scene_buffer, buffer);
        server.background_effect_manager.clone(buffer, scene_buffer) catch {
            scene_buffer.node.destroy();
            return null;
        };
        if (comptime build_options.vulkan_effects) {
            server.effect_metadata.setSnapshotHdrPolicy(scene_buffer, bufferHdrPolicy(buffer)) catch {
                scene_buffer.node.destroy();
                std.log.err("could not preserve snapshot HDR policy: out of memory", .{});
                return null;
            };
        }
        return scene_buffer;
    }

    pub const CloneObserver = *const fn (
        source: *wlr.SceneBuffer,
        clone: *wlr.SceneBuffer,
        sx: c_int,
        sy: c_int,
        data: *anyopaque,
    ) void;

    const CloneContext = struct {
        target: *wlr.SceneTree,
        observer: CloneObserver,
        data: *anyopaque,
        failed: bool = false,
    };

    fn cloneSurfaceTreeIter(
        buffer: *wlr.SceneBuffer,
        sx: c_int,
        sy: c_int,
        context: *CloneContext,
    ) void {
        const clone = cloneBuffer(context.target, buffer, sx, sy) orelse {
            context.failed = true;
            return;
        };
        context.observer(buffer, clone, sx, sy, context.data);
    }

    /// Clone the current live surface buffers into an arbitrary target tree,
    /// reusing the same per-buffer effect-metadata copy as `save`.
    /// Unlike `save`, this neither toggles `saved` nor disables the live tree, so
    /// the clones can be displayed simultaneously with live surfaces for overview
    /// cards. The observer runs after each clone is created, before Vulkan import
    /// can release the public
    /// buffer handle needed to capture its original source geometry.
    pub fn cloneInto(
        surfaces: *const SaveableSurfaces,
        target: *wlr.SceneTree,
        observer: CloneObserver,
        data: *anyopaque,
    ) bool {
        var context: CloneContext = .{
            .target = target,
            .observer = observer,
            .data = data,
        };
        surfaces.tree.node.forEachBuffer(
            *CloneContext,
            cloneSurfaceTreeIter,
            &context,
        );
        return !context.failed;
    }

    pub fn dropSaved(surfaces: *SaveableSurfaces) void {
        if (!surfaces.saved) return;
        assert(!surfaces.tree.node.enabled);
        assert(surfaces.saved_tree.node.enabled == surfaces.enabled);
        {
            var it = surfaces.saved_tree.children.safeIterator(.forward);
            while (it.next()) |node| node.destroy();
        }
        surfaces.saved = false;
        surfaces.syncEnabled();
    }
};
