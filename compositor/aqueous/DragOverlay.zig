// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Input-inert drop preview for tiled (swap) drags.
//!
//! Colors are supplied by the caller from the configured border palette: the
//! outline matches a real window border, with a translucent tint of the same
//! color for the fill. The overlay lives under the drag-icons scene tree,
//! outside the interactive tree, so it can never win pointer hit-testing and
//! hide the tiled window beneath it.
//!
//! Motion and fade are advanced from the output frame loop (see Output.
//! stepAnimations), never from pointer events, so easing is frame-rate
//! independent. With -Danimations=false the overlay snaps and hides immediately
//! because no frame loop will step it.

const DragOverlay = @This();

const std = @import("std");
const build_options = @import("build_options");
const wlr = @import("wlroots");
const fx = @import("fx.zig");

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

tree: *wlr.SceneTree,
fill: *wlr.SceneRect,
outline: *wlr.SceneRect,

output_id: u64 = 0,
current: [4]f64 = .{ 0, 0, 0, 0 },
target: [4]f64 = .{ 0, 0, 0, 0 },
/// Premultiplied base colors at full overlay alpha; scaled by `alpha` in apply.
fill_color: [4]f32 = .{ 0, 0, 0, 0 },
outline_color: [4]f32 = .{ 0, 0, 0, 0 },
alpha: f64 = 0,
visible: bool = false,
fading: bool = false,

const move_rate: f64 = 24.0;
const fade_rate: f64 = 18.0;
const epsilon: f64 = 0.02;
const radius: u31 = 12;
const border_width: i32 = 2;

pub fn init(parent: *wlr.SceneTree) !DragOverlay {
    const tree = try parent.createSceneTree();
    const fill = try tree.createSceneRect(1, 1, &.{ 0, 0, 0, 0 });
    const outline = try tree.createSceneRect(1, 1, &.{ 0, 0, 0, 0 });
    tree.node.setEnabled(false);
    fx.setRectInputEnabled(fill, false);
    fx.setRectInputEnabled(outline, false);
    fx.setRectRadius(fill, radius);
    return .{ .tree = tree, .fill = fill, .outline = outline };
}

/// Point the preview at a new drop box. The first target snaps into place and
/// fades in; later targets ease from the current box. Colors are premultiplied
/// and derived from the configured border palette by the caller.
pub fn retarget(
    overlay: *DragOverlay,
    output_id: u64,
    geometry: Rect,
    fill_color: [4]f32,
    outline_color: [4]f32,
) void {
    if (geometry.width <= 0 or geometry.height <= 0) return;
    overlay.output_id = output_id;
    overlay.target = .{
        @floatFromInt(geometry.x),
        @floatFromInt(geometry.y),
        @floatFromInt(geometry.width),
        @floatFromInt(geometry.height),
    };
    overlay.fill_color = fill_color;
    overlay.outline_color = outline_color;

    const first = !overlay.visible;
    overlay.visible = true;
    overlay.fading = false;
    if (first or !fx.anim_enabled) {
        overlay.current = overlay.target;
        overlay.alpha = if (fx.anim_enabled) 0 else 1;
    }
    overlay.tree.node.setEnabled(true);
    overlay.tree.node.raiseToTop();
    overlay.apply();
}

/// Begin a fade-out. The frame loop disables the tree once alpha reaches zero.
/// Without animations there is no frame loop, so hide immediately.
pub fn hide(overlay: *DragOverlay) void {
    if (!fx.anim_enabled) {
        overlay.cancel();
        return;
    }
    if (!overlay.tree.node.enabled) return;
    overlay.fading = true;
}

/// Immediately remove the preview. Use for shutdown, session lock, or output
/// teardown where another frame is not guaranteed to run the fade.
pub fn cancel(overlay: *DragOverlay) void {
    overlay.visible = false;
    overlay.fading = false;
    overlay.alpha = 0;
    overlay.tree.node.setEnabled(false);
}

/// Whether this output still needs frames to ease or fade the preview. Mirrors
/// the overview animation contract: a settled, fully opaque preview is idle.
pub fn animatingOn(overlay: *const DragOverlay, output_id: u64) bool {
    if (!overlay.tree.node.enabled or overlay.output_id != output_id) return false;
    if (overlay.fading) return true;
    if (overlay.alpha < 1.0 - epsilon) return true;
    for (overlay.current, overlay.target) |value, destination| {
        if (@abs(destination - value) > epsilon) return true;
    }
    return false;
}

/// Advance easing and fade by one output frame. Returns true when scene state
/// changed so the caller can damage and commit.
pub fn step(overlay: *DragOverlay, output_id: u64, dt_s: f64) bool {
    if (!overlay.tree.node.enabled or overlay.output_id != output_id) return false;
    if (dt_s <= 0) return false;

    const move_t = 1.0 - @exp(-move_rate * dt_s);
    const fade_t = 1.0 - @exp(-fade_rate * dt_s);
    const wanted_alpha: f64 = if (overlay.fading) 0 else 1;

    var changed = false;
    for (&overlay.current, overlay.target) |*value, destination| {
        var next = value.* + (destination - value.*) * move_t;
        if (@abs(destination - next) <= epsilon) next = destination;
        if (next != value.*) {
            value.* = next;
            changed = true;
        }
    }
    var next_alpha = overlay.alpha + (wanted_alpha - overlay.alpha) * fade_t;
    if (@abs(wanted_alpha - next_alpha) <= epsilon) next_alpha = wanted_alpha;
    if (next_alpha != overlay.alpha) {
        overlay.alpha = next_alpha;
        changed = true;
    }

    if (overlay.fading and overlay.alpha <= epsilon) {
        overlay.cancel();
        return true;
    }
    if (changed) overlay.apply();
    return changed;
}

fn scaleColor(color: [4]f32, alpha: f64) [4]f32 {
    const a: f32 = @floatCast(std.math.clamp(alpha, 0, 1));
    return .{ color[0] * a, color[1] * a, color[2] * a, color[3] * a };
}

fn apply(overlay: *DragOverlay) void {
    const x: i32 = @intFromFloat(@round(overlay.current[0]));
    const y: i32 = @intFromFloat(@round(overlay.current[1]));
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(overlay.current[2]))));
    const height: i32 = @max(1, @as(i32, @intFromFloat(@round(overlay.current[3]))));

    overlay.tree.node.setPosition(x, y);
    overlay.fill.node.setPosition(0, 0);
    overlay.fill.setSize(width, height);
    const fill_color = scaleColor(overlay.fill_color, overlay.alpha);
    overlay.fill.setColor(&fill_color);
    fx.setRectRadius(overlay.fill, radius);

    if (comptime build_options.vulkan_effects) {
        // One hollow rectangle (outer coverage minus inner) rather than four
        // overlapping edges: no seams and correct antialiasing at the corners.
        const bw = border_width;
        overlay.outline.node.setEnabled(true);
        overlay.outline.node.setPosition(-bw, -bw);
        overlay.outline.setSize(width + 2 * bw, height + 2 * bw);
        const outline_color = scaleColor(overlay.outline_color, overlay.alpha);
        overlay.outline.setColor(&outline_color);
        fx.setRectRadius(overlay.outline, radius + @as(u31, @intCast(border_width)));
        fx.setRectClippedRegion(
            overlay.outline,
            .{ .x = bw, .y = bw, .width = width, .height = height },
            fx.CornerRadii.uniform(radius),
        );
    } else {
        // The stock renderer does not understand Aqueous's hollow-rect metadata;
        // keep the translucent fill as the diagnostic fallback.
        overlay.outline.node.setEnabled(false);
    }
}
