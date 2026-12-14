// SPDX-License-Identifier: GPL-3.0-only
//! Independent per-output tearing policy.
//!
//! Tearing and adaptive sync (VRR) are orthogonal presentation choices. VRR is a
//! committed CRTC property (see adaptive_sync_policy.zig); tearing is a per-frame
//! decision to submit an async page flip, so it needs no commit/retry/failure
//! state — the render path already falls back to vsync when a tearing flip tests
//! unsupported. This module only resolves whether tearing is permitted for the
//! current output state.
//!
//! Modes follow jay's taxonomy:
//!   never             — tearing is never enabled
//!   always            — tearing is always enabled (while the output is usable)
//!   fullscreen        — one or more fullscreen applications on the output
//!   fullscreen_single — exactly one fullscreen application on the output
//!   requested         — a single fullscreen application that requested tearing
//!                       via wp_tearing_control_v1 (jay's variant3, the default)
const std = @import("std");

pub const Mode = enum {
    never,
    always,
    fullscreen,
    fullscreen_single,
    requested,

    pub fn parse(s: []const u8) ?Mode {
        return std.meta.stringToEnum(Mode, s);
    }
};

pub const Context = struct {
    enabled: bool = true,
    mirror: bool = false,
    session_active: bool = true,
    unlocked: bool = true,
    overview: bool = false,
    /// At least one visible mapped fullscreen window on the active workspace.
    fullscreen: bool = false,
    /// Exactly one visible mapped fullscreen window on the active workspace.
    fullscreen_single: bool = false,
    /// The single fullscreen window requests async presentation.
    requested_async: bool = false,
};

/// Resolve the tearing target. Every mode except `never` is gated on the output
/// being enabled and the session being active, unlocked and out of overview, and
/// on the output not being a mirror destination — tearing is a presentation choice
/// for visible foreground content, never for a locked/hidden/mirrored output.
pub fn target(mode: Mode, ctx: Context) bool {
    if (mode == .never) return false;
    if (!ctx.enabled or ctx.mirror or !ctx.session_active or !ctx.unlocked or ctx.overview) return false;
    return switch (mode) {
        .never => unreachable,
        .always => true,
        .fullscreen => ctx.fullscreen,
        .fullscreen_single => ctx.fullscreen_single,
        .requested => ctx.fullscreen_single and ctx.requested_async,
    };
}

test "tearing modes resolve against the fullscreen context" {
    try std.testing.expect(!target(.never, .{ .fullscreen_single = true, .requested_async = true }));
    try std.testing.expect(target(.always, .{}));
    try std.testing.expect(target(.fullscreen, .{ .fullscreen = true }));
    try std.testing.expect(!target(.fullscreen, .{}));
    try std.testing.expect(target(.fullscreen_single, .{ .fullscreen_single = true }));
    // More than one fullscreen window is not "single".
    try std.testing.expect(!target(.fullscreen_single, .{ .fullscreen = true }));
    try std.testing.expect(target(.requested, .{ .fullscreen_single = true, .requested_async = true }));
    try std.testing.expect(!target(.requested, .{ .fullscreen_single = true }));
    try std.testing.expect(!target(.requested, .{ .fullscreen = true, .requested_async = true }));
}

test "session, lock, overview, mirror and disable gate every tearing mode" {
    const full = Context{ .fullscreen = true, .fullscreen_single = true, .requested_async = true };
    for (std.enums.values(Mode)) |mode| {
        if (mode == .never) continue;
        try std.testing.expect(target(mode, full));
        try std.testing.expect(!target(mode, .{ .enabled = false, .fullscreen = true, .fullscreen_single = true, .requested_async = true }));
        try std.testing.expect(!target(mode, .{ .mirror = true, .fullscreen = true, .fullscreen_single = true, .requested_async = true }));
        try std.testing.expect(!target(mode, .{ .session_active = false, .fullscreen = true, .fullscreen_single = true, .requested_async = true }));
        try std.testing.expect(!target(mode, .{ .unlocked = false, .fullscreen = true, .fullscreen_single = true, .requested_async = true }));
        try std.testing.expect(!target(mode, .{ .overview = true, .fullscreen = true, .fullscreen_single = true, .requested_async = true }));
    }
}

test "mode parse round-trips and rejects unknown values" {
    for (std.enums.values(Mode)) |mode| {
        try std.testing.expectEqual(mode, Mode.parse(@tagName(mode)).?);
    }
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse("variant3"));
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse(""));
}
