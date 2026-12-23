// SPDX-License-Identifier: GPL-3.0-only

test {
    _ = @import("types.zig");
    _ = @import("KeyboardMonitor.zig");
    _ = @import("Identity.zig");
    _ = @import("AtSpiTransport.zig");
}
