// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
//! sway-style startup output configuration fallback.
//!
//! When the very first modeset cannot commit the preferred configuration (for
//! example a display whose native mode needs DSC that the link will not carry),
//! river would normally exit. Instead we search for a configuration the backend
//! will accept, mirroring sway's `search_valid_config`:
//!
//!   * depth-first across outputs, validating the *whole* set with the
//!     swapchain manager's TEST_ONLY commit (`wlr_backend_test`),
//!   * per output, try the requested mode first, then the preferred mode and
//!     every other advertised mode best-first, degrading HDR and adaptive-sync
//!     within a mode,
//!   * as a last resort disable an output so the remaining ones can come up.
//!
//! The search only runs while `OutputManager.first_modeset` is true, so it never
//! interferes with runtime transactions, display preview or warming leases. The
//! winning configuration is written back into `Output.sent`/`Output.scheduled`
//! and the caller proceeds with the ordinary scene build + commit.

const std = @import("std");
const wlr = @import("wlroots");
const util = @import("util.zig");
const Output = @import("Output.zig");
const policy = @import("output_search_policy.zig");

const log = std.log.scoped(.output);

/// Upper bound on advertised modes considered per output.
const max_modes = 64;
/// Hard cap on TEST_ONLY commits across the whole search.
const max_prepare_calls = 512;
/// Wall-clock budget for the search, kept well inside the startup presentation
/// timeout so a pathological mode list cannot stall login.
const budget_ms = 4000;

fn outputOf(s: wlr.Backend.OutputState) *Output {
    return @ptrCast(@alignCast(s.output.data));
}

fn desc(m: *wlr.Output.Mode) policy.ModeDesc {
    return .{ .width = m.width, .height = m.height, .refresh = m.refresh, .preferred = m.preferred };
}

/// Collect advertised modes best-first (preferred, then area, then refresh),
/// then move the requested mode to the front so the search degrades HDR/VRR on
/// the configured mode before trading it for the EDID preferred one.
fn collectModes(w: *wlr.Output, buf: []*wlr.Output.Mode, requested: ?policy.ModeDesc) usize {
    var n: usize = 0;
    var it = w.modes.iterator(.forward);
    while (it.next()) |m| {
        if (n >= buf.len) break;
        buf[n] = m;
        n += 1;
    }
    // Insertion sort; mode lists are small and this avoids allocator use.
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const key = buf[i];
        var j = i;
        while (j > 0 and policy.modeLess(desc(key), desc(buf[j - 1]))) {
            buf[j] = buf[j - 1];
            j -= 1;
        }
        buf[j] = key;
    }
    var descs: [max_modes]policy.ModeDesc = undefined;
    for (buf[0..n], 0..) |m, k| descs[k] = desc(m);
    if (policy.requestedIndex(descs[0..n], requested)) |k| {
        if (k > 0) std.mem.rotate(*wlr.Output.Mode, buf[0..n], k);
    }
    return n;
}

/// Rebuild a backend output state from a candidate Output.State so HDR/color,
/// scale and transform stay consistent with the compositor's state model.
fn rebuild(o: *Output, s: *wlr.Backend.OutputState, cand: Output.State) void {
    const w = o.wlr_output orelse return;
    s.base.finish();
    s.base = wlr.Output.State.init();
    _ = cand.applyModeset(w, &s.base, cand.adaptive_sync);
}

const Ctx = struct {
    states: []wlr.Backend.OutputState,
    sm: *wlr.OutputSwapchainManager,
    saved: []const Output.State,
    start_ms: u32,
    prepares_left: usize = max_prepare_calls,

    fn exhausted(self: *const Ctx) bool {
        return self.prepares_left == 0 or
            util.msecTimestamp() -% self.start_ms >= budget_ms;
    }

    fn testCommit(self: *Ctx) bool {
        if (self.prepares_left == 0) return false;
        self.prepares_left -= 1;
        return self.sm.prepare(self.states);
    }
};

/// Disable every output after `from` so they cannot conflict with the partial
/// configuration being tested (sway's clear_later_output_states).
fn disableLater(ctx: *Ctx, from: usize) void {
    for (ctx.states[from..], from..) |*s, i| {
        const o = outputOf(s.*);
        var off = ctx.saved[i];
        off.state = .disabled_hard;
        off.mode = .none;
        o.sent = off;
        rebuild(o, s, off);
    }
}

fn searchOutput(ctx: *Ctx, idx: usize) bool {
    if (ctx.exhausted()) return false;
    if (idx == ctx.states.len) return true;

    const s = &ctx.states[idx];
    const o = outputOf(s.*);
    const w = o.wlr_output orelse return false;
    const orig = ctx.saved[idx];

    // A mirrored output's mode is bound to its source; do not search it
    // independently. At startup no mirrors are configured, so this is a guard.
    if (orig.mirror_of.empty()) {
        var mode_buf: [max_modes]*wlr.Output.Mode = undefined;
        const requested: ?policy.ModeDesc = switch (orig.mode) {
            .standard => |m| desc(m),
            .custom => |m| .{ .width = m.width, .height = m.height, .refresh = m.refresh, .preferred = false },
            .none => null,
        };
        const n = collectModes(w, &mode_buf, requested);
        const f = policy.features(orig.hdr_enabled, orig.adaptive_sync);
        const count = policy.candidateCount(n, f);
        var linear: usize = 0;
        while (linear < count) : (linear += 1) {
            const ci = policy.candidateAt(linear, f);
            var cand = orig;
            cand.mode = .{ .standard = mode_buf[ci.mode] };
            cand.hdr_enabled = f.hdr[ci.hdr];
            cand.adaptive_sync = f.vrr[ci.vrr];
            o.sent = cand;
            rebuild(o, s, cand);
            disableLater(ctx, idx + 1);
            if (ctx.testCommit() and searchOutput(ctx, idx + 1)) return true;
            if (ctx.exhausted()) return false;
        }
    }

    // Last resort: power this output off so the others can still come up.
    var off = orig;
    off.state = .disabled_hard;
    off.mode = .none;
    o.sent = off;
    rebuild(o, s, off);
    disableLater(ctx, idx + 1);
    if (ctx.testCommit() and searchOutput(ctx, idx + 1)) return true;

    // Backtrack to the requested configuration.
    o.sent = orig;
    rebuild(o, s, orig);
    return false;
}

fn restoreAll(ctx: *Ctx) void {
    for (ctx.states, 0..) |*s, i| {
        const o = outputOf(s.*);
        o.sent = ctx.saved[i];
        rebuild(o, s, ctx.saved[i]);
    }
}

const Dims = struct { w: i32, h: i32, r: i32 };

fn dims(mode: anytype) Dims {
    return switch (mode) {
        .standard => |m| .{ .w = m.width, .h = m.height, .r = m.refresh },
        .custom => |m| .{ .w = m.width, .h = m.height, .r = m.refresh },
        .none => .{ .w = 0, .h = 0, .r = 0 },
    };
}

fn logFallback(o: *Output, orig: Output.State) void {
    const name = if (o.wlr_output) |w| std.mem.span(w.name) else "?";
    const a = dims(orig.mode);
    const b = dims(o.sent.mode);
    if (a.w != b.w or a.h != b.h or a.r != b.r) {
        log.info("output {s}: startup modeset fallback {d}x{d}@{d} -> {d}x{d}@{d}", .{
            name, a.w, a.h, a.r, b.w, b.h, b.r,
        });
    }
    if (orig.hdr_enabled and !o.sent.hdr_enabled)
        log.info("output {s}: startup fallback disabled HDR", .{name});
    if (orig.adaptive_sync and !o.sent.adaptive_sync)
        log.info("output {s}: startup fallback disabled adaptive sync", .{name});
    if (orig.state == .enabled and o.sent.state != .enabled)
        log.info("output {s}: startup fallback disabled output", .{name});
}

/// Search for a committable startup configuration. On success `states` and each
/// output's `sent`/`scheduled` hold the winning configuration and the caller can
/// re-run the ordinary prepare/build/commit. On failure the original state is
/// restored and the caller should treat the modeset as fatal, as before.
pub fn searchStartup(states: []wlr.Backend.OutputState, sm: *wlr.OutputSwapchainManager) bool {
    if (states.len == 0) return false;

    const saved = util.gpa.alloc(Output.State, states.len) catch return false;
    defer util.gpa.free(saved);
    for (states, 0..) |s, i| saved[i] = outputOf(s).sent;

    var ctx = Ctx{
        .states = states,
        .sm = sm,
        .saved = saved,
        .start_ms = util.msecTimestamp(),
    };

    if (!searchOutput(&ctx, 0)) {
        restoreAll(&ctx);
        return false;
    }

    // A configuration that only works by disabling every output is not a usable
    // startup; keep the existing fatal "no usable presentation path" behavior.
    var any_enabled = false;
    for (states) |s| {
        if (s.base.enabled) {
            any_enabled = true;
            break;
        }
    }
    if (!any_enabled) {
        restoreAll(&ctx);
        return false;
    }

    for (states, 0..) |s, i| {
        const o = outputOf(s);
        // Make the fallback sticky so the next manage cycle does not immediately
        // re-request the rejected preferred mode.
        o.scheduled = o.sent;
        logFallback(o, saved[i]);
    }
    return true;
}
