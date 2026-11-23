// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const build_options = @import("build_options");
pub const aqueous_instance_name = build_options.instance_name;
const instance = @import("Instance.zig");
const std = @import("std");
const mem = std.mem;
const fs = std.fs;
const Io = std.Io;
const log = std.log;
const posix = std.posix;
const exit = std.process.exit;
const fatal = std.process.fatal;

const builtin = @import("builtin");
const wlr = @import("wlroots");
const flags = @import("flags");

const util = @import("util.zig");
const process = @import("process.zig");

const Server = @import("Server.zig");
const PolicyMode = @import("wm/Mode.zig").Mode;
const XwaylandScalingMode = @import("xwayland_projection.zig").Mode;
const config_loader = @import("wm/config/loader.zig");

const io = Io.Threaded.global_single_threaded.io();

const usage: []const u8 =
    \\usage: aqueous [options]
    \\
    \\  -h                 Print this help message and exit.
    \\  -version           Print the version number and exit.
    \\  -c <command>       Run `sh -c <command>` on startup instead of the default init executable.
    \\  -log-level <level> Set the log level to error, warning, info, or debug.
    \\  -policy <mode>      Select internal policy (or external/compare when built with compatibility support).
    \\  -no-xwayland       Disable xwayland even if built with support.
    \\  -xwayland-scaling <mode>
    \\                     Select legacy or native embedded Xwayland scaling.
    \\  -drm-overlay-planes
    \\                     Enable rule-controlled DRM overlay-plane promotion.
    \\  -no-drm-overlay-planes
    \\                     Disable DRM overlay-plane promotion.
    \\
;

const full_version = std.fmt.comptimePrint("aqueous {s} {c}xwayland", .{
    build_options.version,
    if (build_options.xwayland) '+' else '-',
});

pub var server: Server = undefined;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

pub fn main(init: std.process.Init.Minimal) anyerror!void {
    var arena_alloc = std.heap.ArenaAllocator.init(util.gpa);
    defer arena_alloc.deinit();
    const arena = arena_alloc.allocator();

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [64]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const args = try init.args.toSlice(arena);

    const result = flags.parser(&.{
        .{ .name = "h", .kind = .boolean },
        .{ .name = "version", .kind = .boolean },
        .{ .name = "c", .kind = .arg },
        .{ .name = "input-activity-test-fd", .kind = .arg },
        .{ .name = "log-level", .kind = .arg },
        .{ .name = "policy", .kind = .arg },
        .{ .name = "log-scopes", .kind = .arg },
        .{ .name = "no-xwayland", .kind = .boolean },
        .{ .name = "xwayland-scaling", .kind = .arg },
        .{ .name = "xwayland-dpi-worker", .kind = .arg },
        .{ .name = "drm-overlay-planes", .kind = .boolean },
        .{ .name = "no-drm-overlay-planes", .kind = .boolean },
    }).parse(args[1..]) catch {
        try stderr.writeAll(usage);
        try stderr.flush();
        exit(1);
    };
    if (result.flags.h) {
        try stdout.writeAll(usage);
        try stdout.flush();
        exit(0);
    }
    if (result.flags.@"xwayland-dpi-worker") |display| {
        if (comptime build_options.xwayland) {
            const display_z = try arena.dupeSentinel(u8, display, 0);
            exit(@import("xwayland_dpi.zig").run(display_z));
        } else exit(2);
    }
    if (result.args.len != 0) {
        log.err("unknown option '{s}'", .{result.args[0]});
        try stderr.writeAll(usage);
        try stderr.flush();
        exit(1);
    }

    if (result.flags.version) {
        try stdout.writeAll(full_version ++ "\n");
        try stdout.flush();
        exit(0);
    }
    if (result.flags.@"log-level") |level| {
        if (mem.eql(u8, level, "error")) {
            runtime_log_level = .err;
        } else if (mem.eql(u8, level, "warning")) {
            runtime_log_level = .warn;
        } else if (mem.eql(u8, level, "info")) {
            runtime_log_level = .info;
        } else if (mem.eql(u8, level, "debug")) {
            runtime_log_level = .debug;
        } else {
            fatal("invalid log level '{s}'", .{level});
        }
    }
    if (result.flags.@"log-scopes") |scopes| {
        // Examples:
        // -log-scopes input,wm     (only default, input, and wm scopes)
        // -log-scopes all,~wlroots (all scopes except wlroots)
        log_scopes = .empty;
        var it = mem.splitScalar(u8, scopes, ',');
        while (it.next()) |raw| {
            if (mem.eql(u8, raw, "all")) {
                log_scopes = .full;
            } else if (raw.len > 0 and raw[0] == '~') {
                // I'd rather use an exclamation mark than a tilde but the
                // former requires quoting in most shells.
                const scope = std.meta.stringToEnum(LogScope, raw[1..]) orelse {
                    fatal("invalid log scope '{s}'", .{raw});
                };
                log_scopes.remove(scope);
            } else {
                const scope = std.meta.stringToEnum(LogScope, raw) orelse {
                    fatal("invalid log scope '{s}'", .{raw});
                };
                log_scopes.insert(scope);
            }
        }
    }
    const runtime_xwayland = !result.flags.@"no-xwayland";
    const xwayland_scaling = if (result.flags.@"xwayland-scaling") |value|
        XwaylandScalingMode.parse(value) orelse fatal("invalid Xwayland scaling mode '{s}'", .{value})
    else
        XwaylandScalingMode.legacy;
    const policy_mode = if (result.flags.policy) |value|
        PolicyMode.parse(value) orelse fatal("invalid policy mode '{s}'", .{value})
    else
        PolicyMode.internal;
    if (!build_options.external_policy and policy_mode != .internal) {
        fatal("policy mode '{s}' requires a build with -Dexternal-policy=true", .{@tagName(policy_mode)});
    }
    if (result.flags.@"drm-overlay-planes" and result.flags.@"no-drm-overlay-planes") {
        fatal("-drm-overlay-planes and -no-drm-overlay-planes are mutually exclusive", .{});
    }
    const startup_lock = try @import("ConfigTransaction.zig").Lock.acquire(util.gpa, std.Io.Threaded.global_single_threaded.io(), false);
    var startup_locked = true;
    defer if (startup_locked) startup_lock.release();
    var startup_config = try config_loader.load(util.gpa);
    // wlroots negotiates this capability while creating the DRM backend.
    // Keep the environment switch as an explicit troubleshooting override.
    if (init.environ.getPosix("AQUEOUS_DRM_COLOR_PIPELINE")) |value| {
        if (std.meta.stringToEnum(@import("wm/config/wm.zig").DrmColorPipeline, value)) |mode| {
            startup_config.wm.color_pipeline = mode;
        } else {
            log.warn("ignoring invalid AQUEOUS_DRM_COLOR_PIPELINE '{s}'; using render.color_pipeline", .{value});
        }
    }
    if (setenv("AQUEOUS_DRM_COLOR_PIPELINE", @tagName(startup_config.wm.color_pipeline), 1) != 0)
        return error.SetEnvironmentFailed;
    // Diagnostic flip/fence trace; wlroots reads AQUEOUS_TRACE_FLIP at the first
    // page-flip. Keep the environment switch as an explicit troubleshooting override.
    if (init.environ.getPosix("AQUEOUS_TRACE_FLIP")) |value| {
        startup_config.wm.trace_flip = std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
    }
    if (setenv("AQUEOUS_TRACE_FLIP", if (startup_config.wm.trace_flip) "1" else "0", 1) != 0)
        return error.SetEnvironmentFailed;
    if (init.environ.getPosix("AQUEOUS_DRM_COLOR_PIPELINE_POST_BLEND")) |value| {
        if (std.mem.eql(u8, value, "1")) {
            startup_config.wm.color_pipeline_post_blend = true;
        } else if (std.mem.eql(u8, value, "0")) {
            startup_config.wm.color_pipeline_post_blend = false;
        } else {
            log.warn("ignoring invalid AQUEOUS_DRM_COLOR_PIPELINE_POST_BLEND '{s}'; using render.color_pipeline_post_blend", .{value});
        }
    }
    if (setenv("AQUEOUS_DRM_COLOR_PIPELINE_POST_BLEND", if (startup_config.wm.color_pipeline_post_blend) "1" else "0", 1) != 0)
        return error.SetEnvironmentFailed;
    const overlay_planes_enabled = if (result.flags.@"drm-overlay-planes")
        true
    else if (result.flags.@"no-drm-overlay-planes")
        false
    else
        startup_config.wm.overlay_planes;
    startup_config.wm.overlay_planes = overlay_planes_enabled;
    if (overlay_planes_enabled) {
        // Older Aqueous sessions exported FORCE to their child processes.
        // Do not let that inherited setting disable startup recovery.
        if (unsetenv("WLR_DRM_FORCE_LIBLIFTOFF") != 0) return error.SetEnvironmentFailed;
        if (setenv("WLR_DRM_PREFER_LIBLIFTOFF", "1", 1) != 0) return error.SetEnvironmentFailed;
    } else {
        if (unsetenv("WLR_DRM_PREFER_LIBLIFTOFF") != 0) return error.SetEnvironmentFailed;
        if (result.flags.@"no-drm-overlay-planes") {
            if (unsetenv("WLR_DRM_FORCE_LIBLIFTOFF") != 0) return error.SetEnvironmentFailed;
        }
    }
    const startup_command = blk: {
        if (result.flags.c) |command| {
            break :blk try util.gpa.dupeSentinel(u8, command, 0);
        } else {
            break :blk try defaultInitPath(init.environ);
        }
    };
    defer if (startup_command) |cmd| util.gpa.free(cmd);

    try detectClassic(startup_command);

    log.info("initializing Aqueous version {s}", .{full_version});
    if (build_options.xwayland and !runtime_xwayland) {
        log.info("Xwayland disabled at runtime with -no-xwayland", .{});
    }

    river_init_wlroots_log(switch (runtime_log_level) {
        .debug => .debug,
        .info => .info,
        .warn, .err => .err,
    });

    // A prior desktop's client selectors must not constrain enumeration while
    // choosing this compositor's renderer. Explicit compositor selection uses
    // WLR_RENDER_DRM_DEVICE; inherit opts into caller-managed client selectors.
    const gpu_policy = if (std.c.getenv("AQUEOUS_GPU_POLICY")) |value| mem.span(value) else "follow";
    if (!mem.eql(u8, gpu_policy, "follow") and !mem.eql(u8, gpu_policy, "inherit")) return error.InvalidGpuPolicy;
    if (mem.eql(u8, gpu_policy, "follow")) {
        try (Server.GpuPin{}).apply();
    }
    var renderer_selection: @import("render/RendererSelection.zig") = .{};
    defer renderer_selection.deinit();
    while (true) {
        try server.init(
            &renderer_selection,
            runtime_xwayland,
            policy_mode,
            xwayland_scaling,
            overlay_planes_enabled,
            startup_config,
        );
        server.startBackend() catch |err| {
            server.deinit();
            if (comptime build_options.vulkan_effects) {
                if (err == error.PresentationUnavailable) {
                    log.warn("Vulkan candidate rejected by initial presentation; trying next candidate", .{});
                    continue;
                }
            }
            return err;
        };
        break;
    }
    defer server.deinit();

    // Xwayland is a graphics client too. Apply the renderer's GPU selection
    // before its first fork, so initial startup and automatic restarts inherit
    // the same environment as the applications it will serve.
    try server.gpu_pin.apply();

    // wlroots starts the Xwayland process from an idle event source, the reasoning being that
    // this gives the compositor time to set up event listeners before Xwayland is actually
    // started. We want Xwayland to be started by wlroots before we modify our rlimits in
    // process.setup() since wlroots does not offer a way for us to reset the rlimit post-fork.
    if (build_options.xwayland and runtime_xwayland) {
        try server.startXwayland();
        server.wl_server.getEventLoop().dispatchIdle();
    }

    process.setup();

    var buf: [11]u8 = undefined;
    const socket = try server.wl_server.addSocketAuto(&buf);
    // Native [[exec]] and keybinding children inherit the compositor socket.
    // This is intentionally delayed until addSocketAuto() has produced it.
    if (setenv("WAYLAND_DISPLAY", socket.ptr, 1) != 0) return error.SetEnvironmentFailed;
    if (setenv("AQUEOUS_INSTANCE", instance.name ++ "\x00", 1) != 0) return error.SetEnvironmentFailed;
    if (build_options.xwayland) {
        if (server.xwayland) |xwayland| _ = setenv("DISPLAY", xwayland.display_name, 1);
    }
    if (unsetenv("AQUEOUS_SOCKET") != 0) return error.SetEnvironmentFailed;
    server.ipc_server.start() catch |err| log.warn("IPC socket unavailable: {}", .{err});
    if (server.ipc_server.path) |path| {
        if (setenv("AQUEOUS_SOCKET", path.ptr, 1) != 0) return error.SetEnvironmentFailed;
        server.input_activity.start(path);
    }
    if (result.flags.@"input-activity-test-fd") |value| {
        if (comptime build_options.input_activity_testing) {
            try @import("InputActivityTest.zig").start(try std.fmt.parseInt(c_int, value, 10));
        } else return error.TestSupportDisabled;
    }
    // Finish every canonical startup reader before releasing the generation
    // lock; user startup commands run after release.
    server.aqueous.output_service.start();
    startup_lock.release();
    startup_locked = false;
    // Dispatch the Wayland loop while the X11 worker connects: blocking on an
    // X reply here would deadlock Xwayland's own Wayland initialization. Bound
    // readiness so external ownership or a broken helper cannot block login.
    if (build_options.xwayland and runtime_xwayland and xwayland_scaling == .native) {
        const since = util.msecTimestamp();
        while (server.xwayland_dpi.startupPending() and util.msecTimestamp() -% since < 3000) {
            if (Server.termination_requested) return error.StartupCancelled;
            server.wl_server.flushClients();
            try server.wl_server.getEventLoop().dispatch(10);
        }
        if (server.xwayland_dpi.startupPending()) log.warn("Xwayland DPI startup timed out; continuing session startup", .{});
    }
    server.aqueous.start();

    // Run the child in a new process group so that we can send SIGTERM to all
    // descendants on exit.
    const child_pgid = if (startup_command) |cmd| blk: {
        log.info("running init executable '{s}'", .{cmd});

        // Build child env directly from the inherited environ, reusing the
        // original NUL-terminated KEY=VALUE strings unchanged. This avoids
        // round-tripping through EnvMap, which can mis-handle values containing
        // whitespace or other characters on certain stdlib code paths and
        // crash Aqueous on startup. Spaces in values are perfectly valid
        // POSIX, so passing the kernel-supplied entries through verbatim is
        // both correct and robust.
        const wayland_display = try std.fmt.allocPrintSentinel(
            util.gpa,
            "WAYLAND_DISPLAY={s}",
            .{socket},
            0,
        );
        defer util.gpa.free(wayland_display);

        const ipc_env = if (server.ipc_server.path) |path|
            try std.fmt.allocPrintSentinel(util.gpa, "AQUEOUS_SOCKET={s}", .{path}, 0)
        else
            null;
        defer if (ipc_env) |value| util.gpa.free(value);

        var display_buf: ?[:0]u8 = null;
        defer if (display_buf) |d| util.gpa.free(d);
        if (build_options.xwayland) {
            if (server.xwayland) |xwayland| {
                display_buf = try std.fmt.allocPrintSentinel(
                    util.gpa,
                    "DISPLAY={s}",
                    .{mem.sliceTo(xwayland.display_name, 0)},
                    0,
                );
            }
        }

        var env_list: std.ArrayList(?[*:0]const u8) = .empty;
        defer env_list.deinit(util.gpa);

        // Iterate the inherited envp via its NUL-terminated many-pointer so we
        // stop at the sentinel rather than walking past it. Using
        // `block.view().slice` would include the trailing null entry and cause
        // `mem.sliceTo` to dereference a null pointer.
        const envp_in: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
        var i: usize = 0;
        while (envp_in[i]) |entry| : (i += 1) {
            const name = mem.sliceTo(entry, '=');
            if (mem.eql(u8, name, "WAYLAND_DISPLAY")) continue;
            if (mem.eql(u8, name, "DISPLAY")) continue;
            if (mem.eql(u8, name, "AQUEOUS_SOCKET")) continue;
            if (mem.eql(u8, name, "AQUEOUS_INSTANCE")) continue;
            if (mem.eql(u8, name, "XCURSOR_THEME")) continue;
            if (mem.eql(u8, name, "XCURSOR_SIZE")) continue;
            if (server.gpu_pin.state != .inherited and Server.GpuPin.managed(name)) continue;
            try env_list.append(util.gpa, entry);
        }
        try env_list.append(util.gpa, wayland_display.ptr);
        try env_list.append(util.gpa, "AQUEOUS_INSTANCE=" ++ instance.name);
        if (ipc_env) |value| try env_list.append(util.gpa, value.ptr);
        if (display_buf) |d| try env_list.append(util.gpa, d.ptr);
        // Export the resolved cursor theme/size so the shell and the clients it
        // launches inherit libXcursor's env channel, matching the compositor.
        const cursor_theme_env = try std.fmt.allocPrintSentinel(arena, "XCURSOR_THEME={s}", .{server.input_manager.cursor_config.theme()}, 0);
        try env_list.append(util.gpa, cursor_theme_env.ptr);
        const cursor_size_env = try std.fmt.allocPrintSentinel(arena, "XCURSOR_SIZE={d}", .{server.input_manager.cursor_config.size}, 0);
        try env_list.append(util.gpa, cursor_size_env.ptr);
        if (server.gpu_pin.state != .inherited) {
            for (Server.GpuPin.keys, server.gpu_pin.values) |key, value| {
                if (value) |v| {
                    const assignment = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ key, v }, 0);
                    try env_list.append(util.gpa, assignment.ptr);
                }
            }
        }
        try env_list.append(util.gpa, null);

        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(env_list.items.ptr);

        const child_args = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd, null };

        const pid: posix.pid_t = fork: {
            const rc = posix.system.fork();
            switch (posix.errno(rc)) {
                .SUCCESS => break :fork @intCast(rc),
                .AGAIN => return error.SystemResources,
                .NOMEM => return error.SystemResources,
                .NOSYS => return error.OperationUnsupported,
                else => |err| return posix.unexpectedErrno(err),
            }
        };

        if (pid == 0) {
            process.cleanupChild();
            if (posix.errno(posix.system.execve("/bin/sh", &child_args, envp)) != .SUCCESS) {
                posix.system.exit(1);
            }
        }
        // Since the child has called setsid, the pid is the pgid
        break :blk pid;
    } else null;
    defer if (child_pgid) |pgid| posix.kill(-pgid, posix.SIG.TERM) catch |err| {
        log.err("failed to kill init process group: {s}", .{@errorName(err)});
    };

    log.info("running server", .{});

    server.wl_server.run();
    if (server.fatal_error) |err| return err;
}

fn defaultInitPath(environ: std.process.Environ) !?[:0]const u8 {
    const path = blk: {
        if (environ.getPosix("XDG_CONFIG_HOME")) |xdg_config_home| {
            break :blk try fs.path.joinZ(util.gpa, &[_][]const u8{ xdg_config_home, instance.name ++ "/init" });
        } else if (environ.getPosix("HOME")) |home| {
            break :blk try fs.path.joinZ(util.gpa, &[_][]const u8{ home, ".config/" ++ instance.name ++ "/init" });
        } else {
            return null;
        }
    };

    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| {
        if (err == error.PermissionDenied) {
            if (Io.Dir.cwd().access(io, path, .{})) {
                fatal("failed to run init executable {s}: the file is not executable", .{path});
            } else |_| {}
        }
        log.err("failed to run init executable {s}: {s}", .{ path, @errorName(err) });
        util.gpa.free(path);
        return null;
    };

    return path;
}

fn detectClassic(startup_command: ?[:0]const u8) !void {
    const path = startup_command orelse return;
    if (mem.indexOfScalar(u8, path, '/') == null) return;

    const classic = grepRiverctl(path) catch |err| {
        log.debug("failed to detect riverctl usage in init file: {s}", .{@errorName(err)});
        return;
    };
    if (classic) {
        fatal(
            \\The init file {[path]s} contains the string "riverctl".
            \\This Aqueous version ({[version]s}) does not support riverctl, you may
            \\wish to install river-classic instead.
            \\
            \\Aqueous {[version]s} uses its integrated window-management policy;
            \\riverctl configuration is not supported.
            \\
        , .{
            .path = path,
            .version = build_options.version,
        });
    }
}

fn grepRiverctl(path: [:0]const u8) !bool {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    const reader = &file_reader.interface;
    while (true) {
        _ = try reader.discardDelimiterExclusive('r');
        const bytes = reader.peekArray("riverctl".len) catch |err| switch (err) {
            error.EndOfStream => return false,
            else => |e| return e,
        };
        if (mem.eql(u8, bytes, "riverctl")) {
            return true;
        }
        reader.toss(1);
    }
}

// Scopes should be added to this list sparingly.
// Only add new scopes if filtering based on them would be meaningful.
const LogScope = enum {
    drm_lease,
    ipc,
    default,
    wlroots,
    output,
    input,
    lock,
    wm,
    overview,
    aqueous,
    output_service,
    workspace,
    xdg,
    xwayland,
};

var log_scopes: std.EnumSet(LogScope) = .full;

/// Set the default log level based on the build mode.
var runtime_log_level: log.Level = switch (builtin.optimize) {
    .debug => .debug,
    .safe, .fast, .small => .info,
};

pub const std_options: std.Options = .{
    // Tell std.log to leave all log level filtering to us.
    .log_level = .debug,
    .logFn = logFn,
};

pub fn logFn(
    comptime level: log.Level,
    comptime scope: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > @backingInt(runtime_log_level)) return;

    if (scope != .default and !log_scopes.contains(scope)) return;

    log.defaultLog(level, scope, format, args);
}

/// See wlroots_log_wrapper.c
extern fn river_init_wlroots_log(importance: wlr.log.Importance) void;
export fn river_wlroots_log_callback(importance: wlr.log.Importance, ptr: [*:0]const u8, len: usize) void {
    const wlr_log = log.scoped(.wlroots);
    switch (importance) {
        .err => wlr_log.err("{s}", .{ptr[0..len]}),
        .info => wlr_log.info("{s}", .{ptr[0..len]}),
        .debug => wlr_log.debug("{s}", .{ptr[0..len]}),
        .silent, .last => unreachable,
    }
}
