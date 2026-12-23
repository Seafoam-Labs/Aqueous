const std = @import("std");
const operations = @import("operations.zig");
const control = @import("control.zig");
pub const Control = control.Control;
pub const receipts = @import("receipts.zig");
pub const transaction = @import("display_config").transaction;
pub const Document = @import("config_document.zig").Document;
pub const ReloadStatus = control.ReloadStatus;
pub const Command = operations.Command;
pub const Shell = operations.Shell;
pub const writeFailure = operations.writeFailure;
pub const errorCode = operations.errorCode;
/// Caller owns allocator/I/O and keeps control alive until completion. No UI access.
pub fn execute(a: std.mem.Allocator, io: std.Io, command: Command, shell: Shell, request: []const u8, state: *Control, writer: *std.Io.Writer) !void {
    control.current = state;
    defer {
        control.current = null;
        state.phase.store(.done, .release);
    }
    if (command != .version) state.writer_lock = try @import("writer_lock.zig").Lock.acquire(a, io, command == .apply);
    defer state.unlock();
    if (command == .validate) {
        // Validation is read-only even after an interrupted writer. A
        // snapshot/status/startup recovery must establish a generation first.
        if (try transaction.pending(a, io)) return error.RecoveryRequired;
    } else if (state.writer_lock != null) _ = try transaction.recover(a, io);

    // Recovery can confirm a durable save even when the writer reports an error.
    errdefer if (state.saved and state.reload == .not_requested) @import("reload.zig").afterSave(a, io, state);
    try operations.execute(a, io, command, shell, request, writer);
    if (state.phase.load(.acquire) == .preparing or state.phase.load(.acquire) == .cancelled) try control.check();
}
test {
    std.testing.refAllDecls(@This());
    _ = @import("config_document.zig");
    _ = @import("schema.zig");
    _ = @import("toolkit_sync.zig");
    _ = @import("cursor_sync.zig");
    _ = @import("commands.zig");
    _ = @import("reload.zig");
    _ = @import("display_config");
    _ = @import("candidate_review.zig");
}
