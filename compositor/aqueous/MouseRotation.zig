// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");

/// The libinput configuration status values used by the rotation API.
pub const success_status: u32 = 0;

pub const Result = struct {
    status: u32,
    changed: bool,
};

pub const Backend = struct {
    context: *anyopaque,
    is_available: *const fn (*anyopaque) bool,
    get_default_angle: *const fn (*anyopaque) u32,
    get_angle: *const fn (*anyopaque) u32,
    set_angle: *const fn (*anyopaque, u32) u32,
};

pub const Failure = struct {
    angle: u32,
    status: u32,
    restore: bool,
};

pub const Outcome = union(enum) {
    no_update,
    update: bool,
    failure: Failure,
};

/// Convert a configured angle to libinput's integer API, truncating toward zero.
pub fn toLibinputAngle(angle: f64) ?u32 {
    if (!std.math.isFinite(angle) or angle < 0 or angle >= 360) return null;
    return @intFromFloat(angle);
}

/// Apply a TOML rotation policy while tracking whether TOML owns the angle.
/// The ownership bit is retained for unsupported devices and failed updates so
/// a later reload can retry or restore the device default.
pub fn apply(policy: *?f64, requested: ?f64, backend: Backend) Outcome {
    if (requested) |configured_angle| {
        const angle = toLibinputAngle(configured_angle) orelse return .no_update;
        policy.* = configured_angle;
        if (!backend.is_available(backend.context)) return .no_update;

        const result = setAngle(backend, angle);
        if (result.status != success_status) {
            return .{ .failure = .{
                .angle = angle,
                .status = result.status,
                .restore = false,
            } };
        }
        return .{ .update = result.changed };
    }

    if (policy.* == null) return .no_update;
    if (!backend.is_available(backend.context)) return .no_update;

    const angle = backend.get_default_angle(backend.context);
    const result = setAngle(backend, angle);
    if (result.status != success_status) {
        return .{ .failure = .{
            .angle = angle,
            .status = result.status,
            .restore = true,
        } };
    }
    policy.* = null;
    return .{ .update = result.changed };
}

pub fn setAngle(backend: Backend, angle: u32) Result {
    if (backend.get_angle(backend.context) == angle) {
        return .{ .status = success_status, .changed = false };
    }
    const status = backend.set_angle(backend.context, angle);
    return .{
        .status = status,
        .changed = status == success_status,
    };
}

const FakeBackend = struct {
    available: bool = true,
    default_angle: u32 = 0,
    current_angle: u32 = 0,
    set_status: u32 = success_status,
    set_calls: usize = 0,
    last_angle: ?u32 = null,

    fn backend(self: *FakeBackend) Backend {
        return .{
            .context = self,
            .is_available = isAvailable,
            .get_default_angle = getDefaultAngle,
            .get_angle = getAngle,
            .set_angle = writeAngle,
        };
    }

    fn fromContext(context: *anyopaque) *FakeBackend {
        return @ptrCast(@alignCast(context));
    }

    fn isAvailable(context: *anyopaque) bool {
        return fromContext(context).available;
    }

    fn getDefaultAngle(context: *anyopaque) u32 {
        return fromContext(context).default_angle;
    }

    fn getAngle(context: *anyopaque) u32 {
        return fromContext(context).current_angle;
    }

    fn writeAngle(context: *anyopaque, angle: u32) u32 {
        const self = fromContext(context);
        self.set_calls += 1;
        self.last_angle = angle;
        if (self.set_status == success_status) self.current_angle = angle;
        return self.set_status;
    }
};

fn expectNoUpdate(outcome: Outcome) !void {
    switch (outcome) {
        .no_update => {},
        else => return error.ExpectedNoUpdate,
    }
}

fn expectUpdate(outcome: Outcome, changed: bool) !void {
    switch (outcome) {
        .update => |actual| try std.testing.expectEqual(changed, actual),
        else => return error.ExpectedUpdate,
    }
}

fn expectFailure(outcome: Outcome, angle: u32, status: u32, restore: bool) !void {
    switch (outcome) {
        .failure => |failure| {
            try std.testing.expectEqual(angle, failure.angle);
            try std.testing.expectEqual(status, failure.status);
            try std.testing.expectEqual(restore, failure.restore);
        },
        else => return error.ExpectedFailure,
    }
}

test "mouse rotation libinput conversion validates and truncates angles" {
    try std.testing.expectEqual(@as(?u32, 0), toLibinputAngle(0));
    try std.testing.expectEqual(@as(?u32, 0), toLibinputAngle(0.999));
    try std.testing.expectEqual(@as(?u32, 90), toLibinputAngle(90.9));
    try std.testing.expectEqual(@as(?u32, 359), toLibinputAngle(359.99999999999994));

    const invalid = [_]f64{ -0.001, 360, 360.001, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) };
    for (invalid) |angle| {
        try std.testing.expectEqual(@as(?u32, null), toLibinputAngle(angle));
    }
}

test "mouse rotation applies an angle and restores the default" {
    var fake: FakeBackend = .{ .default_angle = 45 };
    var policy: ?f64 = null;

    try expectUpdate(apply(&policy, 90.9, fake.backend()), true);
    try std.testing.expectEqual(@as(?f64, 90.9), policy);
    try std.testing.expectEqual(@as(u32, 90), fake.current_angle);
    try std.testing.expectEqual(@as(usize, 1), fake.set_calls);
    try std.testing.expectEqual(@as(?u32, 90), fake.last_angle);

    // Reapplying the same angle must not call libinput or emit another update.
    try expectUpdate(apply(&policy, 90.9, fake.backend()), false);
    try std.testing.expectEqual(@as(usize, 1), fake.set_calls);

    // A different fractional value with the same truncated angle only updates policy.
    try expectUpdate(apply(&policy, 90.1, fake.backend()), false);
    try std.testing.expectEqual(@as(?f64, 90.1), policy);
    try std.testing.expectEqual(@as(usize, 1), fake.set_calls);

    try expectUpdate(apply(&policy, null, fake.backend()), true);
    try std.testing.expectEqual(@as(?f64, null), policy);
    try std.testing.expectEqual(@as(u32, 45), fake.current_angle);
    try std.testing.expectEqual(@as(usize, 2), fake.set_calls);
    try std.testing.expectEqual(@as(?u32, 45), fake.last_angle);

    try expectNoUpdate(apply(&policy, null, fake.backend()));
    try std.testing.expectEqual(@as(usize, 2), fake.set_calls);
}

test "mouse rotation skips an unchanged default during removal" {
    var fake: FakeBackend = .{ .default_angle = 45, .current_angle = 45 };
    var policy: ?f64 = 90.5;

    try expectUpdate(apply(&policy, null, fake.backend()), false);
    try std.testing.expectEqual(@as(?f64, null), policy);
    try std.testing.expectEqual(@as(usize, 0), fake.set_calls);
    try std.testing.expectEqual(@as(?u32, null), fake.last_angle);
}

test "mouse rotation unsupported devices retain ownership until default restoration" {
    var fake: FakeBackend = .{ .available = false, .default_angle = 45 };
    var policy: ?f64 = null;

    try expectNoUpdate(apply(&policy, 90.5, fake.backend()));
    try std.testing.expectEqual(@as(?f64, 90.5), policy);
    try expectNoUpdate(apply(&policy, 180.25, fake.backend()));
    try std.testing.expectEqual(@as(?f64, 180.25), policy);
    try std.testing.expectEqual(@as(usize, 0), fake.set_calls);

    try expectNoUpdate(apply(&policy, null, fake.backend()));
    try std.testing.expectEqual(@as(?f64, 180.25), policy);
    try std.testing.expectEqual(@as(usize, 0), fake.set_calls);

    fake.available = true;
    try expectUpdate(apply(&policy, null, fake.backend()), true);
    try std.testing.expectEqual(@as(?f64, null), policy);
    try std.testing.expectEqual(@as(u32, 45), fake.current_angle);
    try std.testing.expectEqual(@as(usize, 1), fake.set_calls);
}

test "mouse rotation failures preserve policy and allow retry and restoration" {
    var fake: FakeBackend = .{ .set_status = 2 };
    var policy: ?f64 = null;

    try expectFailure(apply(&policy, 90.9, fake.backend()), 90, 2, false);
    try std.testing.expectEqual(@as(?f64, 90.9), policy);
    try std.testing.expectEqual(@as(u32, 0), fake.current_angle);

    fake.set_status = success_status;
    try expectUpdate(apply(&policy, 90.9, fake.backend()), true);
    try std.testing.expectEqual(@as(u32, 90), fake.current_angle);
    try std.testing.expectEqual(@as(usize, 2), fake.set_calls);

    fake.set_status = 1;
    try expectFailure(apply(&policy, null, fake.backend()), 0, 1, true);
    try std.testing.expectEqual(@as(?f64, 90.9), policy);
    try std.testing.expectEqual(@as(u32, 90), fake.current_angle);

    fake.set_status = success_status;
    try expectUpdate(apply(&policy, null, fake.backend()), true);
    try std.testing.expectEqual(@as(?f64, null), policy);
    try std.testing.expectEqual(@as(u32, 0), fake.current_angle);
    try std.testing.expectEqual(@as(usize, 4), fake.set_calls);
}
