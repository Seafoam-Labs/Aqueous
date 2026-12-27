// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const types = @import("types.zig");

test {
    _ = @import("types.zig");
    _ = @import("KeyboardMonitor.zig");
    _ = @import("Identity.zig");
    _ = @import("AtSpiTransport.zig");
}

test "owner state parsing accepts only the bounded state vocabulary" {
    const cases = [_]struct { []const u8, types.ScreenReaderOwnerState }{
        .{ "disabled", .disabled },
        .{ "starting\n", .starting },
        .{ " \trunning\r\n", .running },
        .{ "backoff\n", .backoff },
        .{ "gave_up", .gave_up },
        .{ "unavailable\n", .unavailable },
        .{ "stopped", .stopped },
        .{ "", .unavailable },
        .{ " \n\t", .unavailable },
        .{ "unknown", .unavailable },
        .{ "running extra", .unavailable },
        .{ "running\nstopped", .unavailable },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], types.ScreenReaderOwnerState.parse(case[0]));
    }
}
