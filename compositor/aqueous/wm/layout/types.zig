// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const wp = @import("wayland").server.wp;

pub const Handle = u64;

pub const StackLayer = enum { below, normal, above };

/// Placement of a newly managed scrolling window relative to the focus anchor.
/// `append` extends the far end of the column order; every other value inserts
/// adjacent to the anchor and overrides portrait stacking.
pub const NewWindowPosition = enum { append, right, left, above, below };

/// Outward extent of a window's shell-drawn server-side decorations, in
/// logical pixels beyond the content box on each edge. Tiling layouts reserve
/// these inside the tile cell so a titlebar drawn above the content (negative
/// offset) stays within the cell instead of overlapping the bar or the window
/// above. Only `above`-placement decorations contribute; invisible resize
/// grips/shadows may spill into gaps like compositor borders do.
pub const Extents = struct {
    top: i32 = 0,
    left: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    pub const empty: Extents = .{};

    pub fn horizontal(e: Extents) i32 {
        return e.left + e.right;
    }

    pub fn vertical(e: Extents) i32 {
        return e.top + e.bottom;
    }

    pub fn isEmpty(e: Extents) bool {
        return e.top == 0 and e.left == 0 and e.right == 0 and e.bottom == 0;
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub const empty: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    pub fn right(rect: Rect) i32 {
        return rect.x + rect.width;
    }

    pub fn bottom(rect: Rect) i32 {
        return rect.y + rect.height;
    }
};

/// Recover the content box from an outer rectangle (tile cell, snap zone,
/// maximized area) by reserving the shell-decoration extents on each edge. The
/// titlebar drawn above the content then fits inside the outer rectangle
/// instead of overlapping the bar or a neighbouring window. Dimensions clamp
/// to 1 so a degenerate outer rectangle never yields a zero/negative configure.
pub fn insetRect(rect: Rect, extents: Extents) Rect {
    return .{
        .x = rect.x + extents.left,
        .y = rect.y + extents.top,
        .width = @max(1, rect.width - extents.horizontal()),
        .height = @max(1, rect.height - extents.vertical()),
    };
}

/// A pointer-driven tiled resize changes at most one dimension per
/// interaction. Null dimensions retain the layout's existing override state.
pub const ResizeUpdate = struct {
    width: ?i32 = null,
    height: ?i32 = null,
};

pub const Window = struct {
    handle: Handle,
    /// Toplevel parent, when the client declared this window as a transient.
    /// The policy uses this relationship to keep dialogs and file pickers out
    /// of the tiling set.
    parent: ?Handle = null,
    dialog: bool = false,
    app_id: ?[]u8 = null,
    title: ?[]u8 = null,
    tag: ?[]u8 = null,
    content_type: wp.ContentTypeV1.Type = .none,
    accepts_focus: bool = true,
    min_width: i32 = 0,
    min_height: i32 = 0,
    max_width: i32 = 0,
    max_height: i32 = 0,
    base_width: i32 = 0,
    base_height: i32 = 0,
    width_inc: i32 = 0,
    height_inc: i32 = 0,
    min_aspect_num: i32 = 0,
    min_aspect_den: i32 = 0,
    max_aspect_num: i32 = 0,
    max_aspect_den: i32 = 0,
    /// Client's current/natural content size. Floating placement prefers this
    /// over a compositor-chosen fraction when it is usable.
    preferred_width: i32 = 0,
    preferred_height: i32 = 0,
    /// Apply the initial XDG maximize request after resolving placement rules.
    initial_maximized: bool = false,
    floating: bool = false,
    fullscreen: bool = false,
    scrolling_full_width: bool = false,
    scrolling_width: ?f64 = null,
    /// Admission-only column slot (1-based) requested by a window rule. The
    /// scrolling sync consumes it when the window first joins the order and
    /// ignores it for already-arranged windows, so manual reorders survive.
    scrolling_index: ?u32 = null,
    /// Admission-only override of the layout's new-window position. Null
    /// follows the configured global position.
    scrolling_position: ?NewWindowPosition = null,
    /// Shell-drawn SSD extents beyond the content box. Layouts allocate cells
    /// large enough for content + extents, then emit the content box inset by
    /// these amounts (see engine.arrange).
    decoration: Extents = .{},
};

pub const FloatingPlacement = enum {
    cascade,
    center,
    under_pointer,
    minimal_overlap,
};

pub const Border = struct {
    width: i32,
    focused: u32,
    normal: u32,
    urgent: u32,

    pub const none: Border = .{ .width = 0, .focused = 0, .normal = 0, .urgent = 0 };
};

pub const Options = struct {
    gaps_outer: i32 = 8,
    gaps_inner: i32 = 4,
    master_ratio: f64 = 0.55,
    master_count: u32 = 1,
    center_single_window: bool = false,
    single_window_aspect_ratio: f64 = 16.0 / 9.0,
    border: Border = .none,
    floating_placement: FloatingPlacement = .cascade,
    floating_cascade_step: i32 = 32,
    /// Runtime pointer coordinates injected into the per-output snapshot.
    /// They are deliberately optional so layout/config tests remain pure.
    pointer_x: ?i32 = null,
    pointer_y: ?i32 = null,
    /// Runtime focus before admission can automatically focus a new window.
    /// Scrolling resolves this handle only within its own existing columns.
    new_window_anchor: ?Handle = null,
    /// Runtime-only handles temporarily outside the tiled presentation that
    /// still own a layout slot (for example a fullscreen window). Empty in
    /// persisted configuration; populated on the per-cycle output snapshot.
    suspended_handles: []const Handle = &.{},
    floating_move_step: i32 = 10,
    floating_move_step_coarse: i32 = 50,
    floating_resize_step: i32 = 10,
    /// Explicit legacy outer inset; null inherits shared layout gaps.
    floating_snap_gap: ?i32 = null,
    floating_snap_threshold: i32 = 24,
    floating_resistance: i32 = 12,
    floating_top_edge_maximize: bool = true,
};

pub const Placement = struct {
    handle: Handle,
    /// No client configure may use this placement. Policy transfers the window
    /// to another workspace before publishing the layout.
    overflow: bool = false,
    geometry: Rect,
    /// Scale of the output which owns this placement. It is deliberately not
    /// part of layout arithmetic: it resolves compositor geometry onto the
    /// destination output's physical pixel grid at the rendering boundary.
    output_scale: f32 = 1,
    output_origin_x: i32 = 0,
    output_origin_y: i32 = 0,
    /// Optional rendering clip in window-local coordinates. Layouts which
    /// expose only part of a full-sized window use this to describe their
    /// viewport without changing the configured window dimensions.
    clip: ?Rect = null,
    z_order: i32,
    /// Persistent raise order within a semantic stacking band. Layout engines
    /// may leave this at zero; policy overlays populate it from window state.
    stack_order: u64 = 0,
    visible: bool,
    border: Border,
    /// Snapped windows retain tiled client hints while participating in
    /// floating raise order. This does not change their geometry ownership.
    tiling: enum { untiled, tiled, snapped } = .tiled,
    maximized: bool = false,
    /// Keep the current placement while the client chooses its normal size.
    natural_size: bool = false,
};

pub const Size = struct { width: i32, height: i32 };

/// Smallest content box a tiled cell may shrink to before a layout reports
/// overflow. Client minimums still raise this per window.
pub const minimum_tile: Size = .{ .width = 1, .height = 1 };

/// Initial content size offered to an unmapped window whose placement is
/// hidden during a workspace transfer. This is not a layout capacity floor.
pub const initial_configure_minimum: Size = .{ .width = 320, .height = 200 };

pub const Direction = enum {
    left,
    right,
    up,
    down,
    prev,
    next,
};

pub const DropZone = enum {
    stack_before,
    stack_after,
    column_before,
    column_after,
};
