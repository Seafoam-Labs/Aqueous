// SPDX-License-Identifier: GPL-3.0-only
//! C ABI preserved for the hermetic AT-SPI integration test and any external
//! consumer of the discovery transport.

const std = @import("std");
const linux = std.os.linux;
const AtSpiTransport = @import("AtSpiTransport.zig");

const allocator = std.heap.page_allocator;

const einval: c_int = -@as(c_int, @intCast(@backingInt(linux.E.INVAL)));
const eio: c_int = -@as(c_int, @intCast(@backingInt(linux.E.IO)));

fn optionalSlice(ptr: ?[*:0]const u8) ?[:0]const u8 {
    const value = ptr orelse return null;
    return std.mem.sliceTo(value, 0);
}

export fn aq_a11y_atspi_create(session_address: ?[*:0]const u8, atspi_address: ?[*:0]const u8, callbacks: ?*const AtSpiTransport.Callbacks) ?*AtSpiTransport {
    const cbs = callbacks orelse return null;
    const handle = allocator.create(AtSpiTransport) catch return null;
    handle.* = AtSpiTransport.create(optionalSlice(session_address), optionalSlice(atspi_address), cbs) catch {
        allocator.destroy(handle);
        return null;
    };
    return handle;
}

export fn aq_a11y_atspi_destroy(transport: ?*AtSpiTransport) void {
    const handle = transport orelse return;
    handle.deinit();
    allocator.destroy(handle);
}

export fn aq_a11y_atspi_start(transport: ?*AtSpiTransport) c_int {
    const handle = transport orelse return einval;
    handle.start() catch return einval;
    return 0;
}

export fn aq_a11y_atspi_refresh(transport: ?*AtSpiTransport) void {
    const handle = transport orelse return;
    handle.refresh();
}

export fn aq_a11y_atspi_process(transport: ?*AtSpiTransport) c_int {
    const handle = transport orelse return 0;
    handle.process() catch return eio;
    return 0;
}

export fn aq_a11y_atspi_get_fd(transport: ?*AtSpiTransport) c_int {
    const handle = transport orelse return -1;
    return handle.fd();
}

export fn aq_a11y_atspi_get_events(transport: ?*AtSpiTransport) c_int {
    const handle = transport orelse return 0;
    const events = handle.events();
    var mask: c_int = 0;
    if (events.readable) mask |= 1;
    if (events.writable) mask |= 2;
    return mask;
}

export fn aq_a11y_atspi_timeout_ms(transport: ?*AtSpiTransport, timeout_ms: ?*c_int) c_int {
    const out = timeout_ms orelse return 0;
    out.* = -1;
    const handle = transport orelse return 0;
    const timeout = handle.timeoutMs() orelse return 0;
    out.* = timeout;
    return 1;
}

export fn aq_a11y_atspi_connected(transport: ?*AtSpiTransport) bool {
    const handle = transport orelse return false;
    return handle.connected();
}
