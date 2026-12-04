// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Authorization bootstrap for the input-capture bridge, following the
//! input-activity model (activity_bootstrap.c) in Zig. The endpoint delivers
//! authorization only; socket path knowledge and same UID grant nothing.
//!
//! Before issuing a capability the compositor verifies, in one bounded worker
//! outside the event thread: kernel peer credentials, a live PIDFD, the
//! peer environment naming this instance's AQUEOUS_SOCKET, the executable
//! inode of the installed portal backend, the expected systemd user unit and
//! that the service manager reports this exact process as its MainPID.
//!
//! The capability is a sealed empty memfd transferred with SCM_RIGHTS,
//! single-use with a 10-second expiry, consumed by the bridge authorize
//! request. It contains no input data and no reusable text token.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const log = std.log.scoped(.input_capture);

const SdBus = opaque {};
const SdBusMessage = opaque {};
extern fn sd_pidfd_get_user_unit(pidfd: c_int, unit: *[*:0]u8) c_int;
extern fn sd_bus_open_user(bus: *?*SdBus) c_int;
extern fn sd_bus_unref(bus: ?*SdBus) ?*SdBus;
extern fn sd_bus_set_method_call_timeout(bus: *SdBus, usec: u64) c_int;
extern fn sd_bus_call_method(bus: *SdBus, destination: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8, err: ?*anyopaque, reply: *?*SdBusMessage, types: [*:0]const u8, ...) c_int;
extern fn sd_bus_message_read(message: *SdBusMessage, types: [*:0]const u8, ...) c_int;
extern fn sd_bus_message_unref(message: ?*SdBusMessage) ?*SdBusMessage;
extern fn sd_bus_get_property_trivial(bus: *SdBus, destination: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8, err: ?*anyopaque, kind: u8, ptr: *anyopaque) c_int;

const UCred = extern struct { pid: c_int, uid: u32, gid: u32 };

const so_peerpidfd: u32 = 77;
const expiry_ms: i64 = 10_000;

pub const Bootstrap = struct {
    listener: posix.socket_t = -1,
    path: [108]u8 = undefined,
    path_len: usize = 0,
    ipc: [:0]const u8 = "",
    unit: [:0]const u8 = "",
    exe: [:0]const u8 = "",

    peer: posix.socket_t = -1,
    peer_pidfd: c_int = -1,
    peer_pid: posix.pid_t = 0,
    /// Diagnostic-only override; never set in production builds because the
    /// sole caller (Manager.testOwner) is compiled out.
    test_pid: posix.pid_t = 0,

    capability: c_int = -1,
    owner_pidfd: c_int = -1,
    owner_pid: posix.pid_t = 0,
    consumed: bool = false,
    expires: i64 = 0,
    next_accept: i64 = 0,

    worker: ?std.Thread = null,
    verified: bool = false,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn create(ipc: []const u8, unit: []const u8, exe: []const u8) ?*Bootstrap {
        const a = std.heap.c_allocator;
        const self = a.create(Bootstrap) catch return null;
        self.* = .{};
        self.ipc = a.dupeSentinel(u8, ipc, 0) catch {
            a.destroy(self);
            return null;
        };
        self.unit = a.dupeSentinel(u8, unit, 0) catch {
            a.free(self.ipc);
            a.destroy(self);
            return null;
        };
        self.exe = a.dupeSentinel(u8, exe, 0) catch {
            a.free(self.ipc);
            a.free(self.unit);
            a.destroy(self);
            return null;
        };
        const slash = std.mem.lastIndexOfScalar(u8, ipc, '/') orelse {
            self.destroy();
            return null;
        };
        const suffix = "/input-capture.sock";
        if (slash + suffix.len >= self.path.len) {
            self.destroy();
            return null;
        }
        @memcpy(self.path[0..slash], ipc[0..slash]);
        @memcpy(self.path[slash .. slash + suffix.len], suffix);
        self.path[slash + suffix.len] = 0;
        self.path_len = slash + suffix.len;

        const sock_rc: isize = @bitCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        if (sock_rc < 0) {
            self.destroy();
            return null;
        }
        self.listener = @intCast(sock_rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
        @memcpy(addr.path[0..self.path_len], self.path[0..self.path_len]);
        addr.path[self.path_len] = 0;
        // The parent is the exclusive per-instance IPC directory. Never unlink
        // an existing endpoint belonging to another compositor.
        if (linux.bind(self.listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) != 0) {
            self.destroy();
            return null;
        }
        if (linux.fchmodat(linux.AT.FDCWD, self.path[0..self.path_len :0], 0o600) != 0) {
            _ = linux.unlinkat(linux.AT.FDCWD, self.path[0..self.path_len :0], 0);
            self.destroy();
            return null;
        }
        if (linux.listen(self.listener, 4) != 0) {
            _ = linux.unlinkat(linux.AT.FDCWD, self.path[0..self.path_len :0], 0);
            self.destroy();
            return null;
        }
        return self;
    }

    pub fn destroy(self: *Bootstrap) void {
        if (self.worker) |w| w.join();
        self.clearPeer();
        self.clearOwner();
        if (self.listener >= 0) _ = std.c.close(self.listener);
        if (self.path_len != 0) _ = linux.unlinkat(linux.AT.FDCWD, self.path[0..self.path_len :0], 0);
        const a = std.heap.c_allocator;
        a.free(self.ipc);
        a.free(self.unit);
        a.free(self.exe);
        a.destroy(self);
    }

    fn clearPeer(self: *Bootstrap) void {
        if (self.peer >= 0) _ = std.c.close(self.peer);
        if (self.peer_pidfd >= 0) _ = std.c.close(self.peer_pidfd);
        self.peer = -1;
        self.peer_pidfd = -1;
    }

    fn clearOwner(self: *Bootstrap) void {
        if (self.capability >= 0) _ = std.c.close(self.capability);
        if (self.owner_pidfd >= 0) _ = std.c.close(self.owner_pidfd);
        self.capability = -1;
        self.owner_pidfd = -1;
        self.owner_pid = 0;
        self.consumed = false;
    }

    fn nowMs() i64 {
        var ts: posix.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1_000_000);
    }

    fn alive(fd: c_int) bool {
        if (fd < 0) return false;
        var p = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        return (posix.poll(&p, 0) catch 1) == 0;
    }

    fn sameFile(a_fd: c_int, b_fd: c_int) bool {
        if (a_fd < 0 or b_fd < 0) return false;
        var sx: linux.Statx = undefined;
        var sy: linux.Statx = undefined;
        const flags: u32 = 0x1000; // AT_EMPTY_PATH
        if (linux.statx(a_fd, "", flags, .{ .INO = true }, &sx) != 0) return false;
        if (linux.statx(b_fd, "", flags, .{ .INO = true }, &sy) != 0) return false;
        return sx.ino == sy.ino and sx.dev_major == sy.dev_major and sx.dev_minor == sy.dev_minor;
    }

    fn peerEnvironment(self: *Bootstrap) bool {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/environ", .{self.peer_pid}, 0) catch return false;
        const fd = posix.openatZ(posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return false;
        defer _ = std.c.close(fd);
        var buf: [131072]u8 = undefined;
        const n = posix.read(fd, &buf) catch return false;
        if (n == 0 or n == buf.len or buf[n - 1] != 0) return false;
        var expected_buf: [160]u8 = undefined;
        const expected = std.fmt.bufPrint(&expected_buf, "AQUEOUS_SOCKET={s}", .{self.ipc}) catch return false;
        var found = false;
        var i: usize = 0;
        while (i < n) {
            const entry = std.mem.sliceTo(buf[i..n], 0);
            if (std.mem.startsWith(u8, entry, "AQUEOUS_SOCKET=")) {
                if (found or !std.mem.eql(u8, entry, expected)) return false;
                found = true;
            }
            i += entry.len + 1;
        }
        return found;
    }

    fn verify(self: *Bootstrap) bool {
        if (!alive(self.peer_pidfd) or !self.peerEnvironment()) return false;
        if (self.test_pid > 0 and self.peer_pid == self.test_pid) return true;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{self.peer_pid}, 0) catch return false;
        const exe_fd = posix.openatZ(posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .PATH = true }, 0) catch return false;
        defer _ = std.c.close(exe_fd);
        const expected_fd = posix.openatZ(posix.AT.FDCWD, self.exe, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .PATH = true }, 0) catch return false;
        defer _ = std.c.close(expected_fd);
        if (!sameFile(exe_fd, expected_fd)) return false;

        var unit_ptr: [*:0]u8 = undefined;
        if (sd_pidfd_get_user_unit(self.peer_pidfd, &unit_ptr) < 0) return false;
        const unit = std.mem.span(unit_ptr);
        defer std.heap.c_allocator.free(std.mem.span(unit_ptr));
        if (!std.mem.eql(u8, unit, self.unit)) return false;

        var bus: ?*SdBus = null;
        if (sd_bus_open_user(&bus) < 0) return false;
        defer _ = sd_bus_unref(bus);
        const b = bus.?;
        _ = sd_bus_set_method_call_timeout(b, 500_000);
        var reply: ?*SdBusMessage = null;
        defer _ = sd_bus_message_unref(reply);
        if (sd_bus_call_method(b, "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", "GetUnit", null, &reply, "s", self.unit.ptr) < 0) return false;
        var unit_path: ?[*:0]const u8 = null;
        if (sd_bus_message_read(reply.?, "o", &unit_path) < 0) return false;
        var main_pid: u32 = 0;
        if (sd_bus_get_property_trivial(b, "org.freedesktop.systemd1", unit_path.?, "org.freedesktop.systemd1.Service", "MainPID", null, 'u', &main_pid) < 0) return false;
        return main_pid == @as(u32, @intCast(self.peer_pid)) and alive(self.peer_pidfd);
    }

    fn workerMain(self: *Bootstrap) void {
        self.verified = self.verify();
        self.done.store(true, .release);
    }

    fn sendCapability(peer: posix.socket_t, fd: c_int) bool {
        const IOVec = extern struct { base: [*]const u8, len: usize };
        var byte: [1]u8 = .{1};
        var iov = [_]IOVec{.{ .base = &byte, .len = 1 }};
        var control: [24]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        @memset(&control, 0);
        const hdr: *linux.cmsghdr = @ptrCast(&control);
        hdr.* = .{ .len = 20, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        const data: *c_int = @ptrCast(@alignCast(control[16..20]));
        data.* = fd;
        var msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = @ptrCast(&iov),
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const rc = linux.sendmsg(peer, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        return @as(isize, @bitCast(rc)) == 1;
    }

    pub fn tick(self: *Bootstrap) void {
        const now = nowMs();
        if (self.owner_pid != 0 and (!alive(self.owner_pidfd) or (!self.consumed and now >= self.expires))) self.clearOwner();
        if (self.worker != null) {
            if (!self.done.load(.acquire)) return;
            self.worker.?.join();
            self.worker = null;
            if (self.verified and self.owner_pid == 0 and alive(self.peer_pidfd)) {
                const fd = posix.memfd_create("aqueous-input-capture", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING) catch -1;
                const seals = linux.F.SEAL_SEAL | linux.F.SEAL_WRITE | linux.F.SEAL_SHRINK | linux.F.SEAL_GROW;
                if (fd >= 0 and linux.fcntl(fd, linux.F.ADD_SEALS, seals) == 0 and sendCapability(self.peer, fd)) {
                    self.capability = fd;
                    self.owner_pid = self.peer_pid;
                    self.owner_pidfd = self.peer_pidfd;
                    self.peer_pidfd = -1;
                    self.expires = now + expiry_ms;
                } else if (fd >= 0) _ = std.c.close(fd);
            }
            self.clearPeer();
        }
        if (now < self.next_accept) return;
        self.next_accept = now + 250;
        const accept_rc: isize = @bitCast(linux.accept4(self.listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC));
        if (accept_rc < 0) return;
        const fd: c_int = @intCast(accept_rc);
        if (self.owner_pid != 0) {
            _ = std.c.close(fd);
            return;
        }
        var cred: UCred = undefined;
        var len: posix.socklen_t = @sizeOf(UCred);
        if (linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len) != 0 or len != @sizeOf(UCred) or cred.uid != linux.getuid()) {
            _ = std.c.close(fd);
            return;
        }
        var pidfd: c_int = -1;
        len = @sizeOf(c_int);
        if (linux.getsockopt(fd, linux.SOL.SOCKET, so_peerpidfd, @ptrCast(&pidfd), &len) != 0 or len != @sizeOf(c_int)) {
            _ = std.c.close(fd);
            return;
        }
        _ = linux.fcntl(pidfd, linux.F.SETFD, linux.FD_CLOEXEC);
        self.peer = fd;
        self.peer_pidfd = pidfd;
        self.peer_pid = cred.pid;
        self.done.store(false, .release);
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.clearPeer();
            return;
        };
    }

    /// Consume the capability presented over the Wayland bridge. The fd is
    /// closed by the caller in all cases.
    pub fn claim(self: *Bootstrap, fd: c_int, pid: posix.pid_t) bool {
        if (self.consumed or pid != self.owner_pid or nowMs() >= self.expires or
            !alive(self.owner_pidfd) or !sameFile(fd, self.capability)) return false;
        self.consumed = true;
        _ = std.c.close(self.capability);
        self.capability = -1;
        return true;
    }

    pub fn ownerAlive(self: *Bootstrap) bool {
        return self.consumed and alive(self.owner_pidfd);
    }

    pub fn revoke(self: *Bootstrap) void {
        self.clearOwner();
    }

    pub fn testOwner(self: *Bootstrap, pid: posix.pid_t) void {
        self.test_pid = pid;
    }
};
