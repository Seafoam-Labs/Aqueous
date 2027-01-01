// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");

/// Lease devices have one global per DRM backend, created before the manager
/// has stored its returned global pointer. Keep them privileged at creation.
pub fn dynamicallyBlocklistedInterface(interface_name: [*:0]const u8) bool {
    return std.mem.orderZ(u8, interface_name, "wp_drm_lease_device_v1") == .eq or
        std.mem.orderZ(u8, interface_name, "aqueous_output_warming_manager_v1") == .eq;
}

test "every DRM lease device is privileged without blocklisting wl_output" {
    try std.testing.expect(dynamicallyBlocklistedInterface("wp_drm_lease_device_v1"));
    try std.testing.expect(dynamicallyBlocklistedInterface("aqueous_output_warming_manager_v1"));
    try std.testing.expect(!dynamicallyBlocklistedInterface("wl_output"));
    try std.testing.expect(!dynamicallyBlocklistedInterface("wp_drm_lease_v1"));
}
