// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const Service = @This();
const std = @import("std");
const instance = @import("../../Instance.zig");
const build_options = @import("build_options");
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const linux = std.os.linux;
const util = @import("../../util.zig");
const scaling = @import("scaling");
const Output = @import("../../Output.zig");
const OutputManager = @import("../../OutputManager.zig");
const Config = @import("config.zig");
const color_filter = @import("../../color_filter.zig");

const server = &@import("../../main.zig").server;
const log = std.log.scoped(.output_service);
const max_clients = 16;
const max_request = 64 * 1024;
const max_response = 256 * 1024;
const max_config_bytes = 1024 * 1024;

listen_fd: i32 = -1,
listen_source: ?*wl.EventSource = null,
clients: [max_clients]Client = undefined,
socket_path: [std.fs.max_path_bytes]u8 = undefined,
socket_path_len: usize = 0,
config: Config.Snapshot = .{},
persisted: Config.Snapshot = .{},
active_profile: Config.Text = .{},
preview_config: ?*const Config.Snapshot = null,
preview_persisted: ?*const Config.Snapshot = null,
known_outputs: [Config.max_outputs]Config.Text = undefined,
known_output_count: u8 = 0,
output_fingerprint: u64 = 0,
wm_fingerprint: u64 = 0,
persisted_fingerprint: u64 = 0,
started: bool = false,
primary_ambiguity_logged: bool = false,

const Client = struct {
    service: *Service,
    fd: i32 = -1,
    source: ?*wl.EventSource = null,
    input: [max_request]u8 = undefined,
    input_len: usize = 0,
    subscribed: bool = false,
};

const ResolvedOutput = struct {
    output: *wlr.Output,
    spec: ?Config.Spec,
};

pub fn init(service: *Service) void {
    service.* = .{};
    for (&service.clients) |*client| client.* = .{ .service = service };
}

pub fn start(service: *Service) void {
    if (service.started) return;
    _ = service.reload(false);
    if (service.applyOnStart()) _ = service.applyConfigured();
    service.openSocket() catch |err| {
        log.warn("unable to create output compatibility socket: {}", .{err});
        return;
    };
    service.captureOutputNames();
    service.output_fingerprint = outputFingerprint();
    service.started = true;
}

pub fn deinit(service: *Service) void {
    for (&service.clients) |*client| service.closeClient(client);
    if (service.listen_source) |source| source.remove();
    service.listen_source = null;
    if (service.listen_fd >= 0) _ = linux.close(service.listen_fd);
    service.listen_fd = -1;
    if (service.socket_path_len != 0) {
        service.socket_path[service.socket_path_len] = 0;
        _ = linux.unlink(@ptrCast(&service.socket_path));
    }
    service.started = false;
}

pub fn reload(service: *Service, apply: bool) ?OutputManager.ApplyReport {
    if (@import("../../DisplayPreview.zig").active()) return null;
    const tx = @import("../../ConfigTransaction.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    const lock = tx.Lock.acquire(util.gpa, io, false) catch return null;
    defer lock.release();
    _ = tx.recover(util.gpa, io) catch return null;
    const adopted = @import("../../DisplayPreview.zig").consumeAdoptedGeneration(server.aqueous.config.canonical_generation);
    var previous_resolved: [Config.max_outputs]ResolvedOutput = undefined;
    const previous = if (apply and !adopted) service.captureConfiguredResolved(&previous_resolved) else &[_]ResolvedOutput{};
    service.config = loadWmConfig();
    service.preview_config = null;
    service.preview_persisted = null;
    service.persisted = loadOutputsConfig();
    service.wm_fingerprint = configFingerprint(true);
    service.persisted_fingerprint = configFingerprint(false);
    service.primary_ambiguity_logged = false;
    server.om.display_revision += 1;
    if (!(apply and service.applyOnReload() and !adopted)) return null;
    return service.applyConfiguredChanges(previous);
}

fn outputsPreferred(service: *const Service) bool {
    return (service.preview_persisted orelse &service.persisted).declarative;
}

fn applyOnStart(service: *const Service) bool {
    return Config.effectiveApplyOnStart(&service.config, &service.persisted);
}

fn applyOnReload(service: *const Service) bool {
    return Config.effectiveApplyOnReload(&service.config, &service.persisted);
}

fn fallbackProfile(service: *const Service) []const u8 {
    return Config.effectiveFallbackProfile(&service.config, &service.persisted);
}

/// Return the configured primary output when it is currently usable. Specs are
/// folded in declaration order, matching applySpecs' wildcard-then-specific
/// override behavior. Until outputs.toml contains declarative policy this
/// preserves the legacy wm.toml-first behavior exactly. Once it does, wm.toml
/// is folded first as a base and outputs.toml supplies the final overrides.
pub fn primaryOutput(service: *Service) ?*Output {
    return service.resolvePrimaryOutput(false);
}

/// Recovery must never choose a powered-off or mirrored primary.
pub fn primaryRecoveryOutput(service: *Service) ?*Output {
    return service.resolvePrimaryOutput(true);
}

/// The configured primary output when it can receive a window-rule placement
/// (the reserved `output = "primary"` target). Applies the same usability
/// checks as an explicit connector name so a powered-off or hidden primary
/// falls back to normal admission instead of admitting windows onto it.
pub fn primaryRuleTarget(service: *Service) ?*Output {
    const primary = service.primaryOutput() orelse return null;
    const box = primary.policyFullBox();
    if (!primary.policyTransferTarget() or box.width <= 0 or box.height <= 0) return null;
    return primary;
}

fn resolvePrimaryOutput(service: *Service, recovery: bool) ?*Output {
    const sources = service.primarySpecs();
    if (sources.base.len == 0 and sources.preferred.len == 0) return null;

    var primary: ?*Output = null;
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        if (recovery and !output.policyTransferTarget()) continue;
        var preferred = false;
        for (sources.base) |*spec| if (OutputManager.matchesSpec(spec, wlr_output)) {
            if (spec.primary) |value| preferred = value;
        };
        for (sources.preferred) |*spec| if (OutputManager.matchesSpec(spec, wlr_output)) {
            if (spec.primary) |value| preferred = value;
        };
        if (!preferred) continue;
        const box = output.policyFullBox();
        if (output.active_workspace == null or box.width <= 0 or box.height <= 0) continue;
        if (primary != null) {
            if (!service.primary_ambiguity_logged) {
                log.warn("multiple usable outputs are configured primary; using {s}", .{primary.?.wlr_output.?.name});
                service.primary_ambiguity_logged = true;
            }
            continue;
        }
        primary = output;
    }
    return primary;
}

pub const PrimarySpecs = struct {
    base: []const Config.Spec = &.{},
    preferred: []const Config.Spec = &.{},
};

fn primarySpecs(service: *const Service) PrimarySpecs {
    return resolvePrimarySpecs(service.preview_config orelse &service.config, service.preview_persisted orelse &service.persisted, service.active_profile);
}
pub fn resolvePrimarySpecs(legacy: *const Config.Snapshot, preferred: *const Config.Snapshot, active_profile: Config.Text) PrimarySpecs {
    if (preferred.declarative) {
        if (!active_profile.empty()) {
            const profile = preferred.profile(active_profile.slice()) orelse legacy.profile(active_profile.slice());
            if (profile) |entry| if (hasPrimary(entry.outputs[0..entry.output_count])) return .{ .preferred = entry.outputs[0..entry.output_count] };
        }
        const wm_specs = legacy.outputs[0..legacy.output_count];
        const output_specs = preferred.outputs[0..preferred.output_count];
        if (hasPrimary(wm_specs) or hasPrimary(output_specs)) return .{ .base = wm_specs, .preferred = output_specs };
        return .{};
    }

    if (!active_profile.empty()) {
        if (legacy.profile(active_profile.slice()) orelse preferred.profile(active_profile.slice())) |profile| {
            if (hasPrimary(profile.outputs[0..profile.output_count])) return .{ .preferred = profile.outputs[0..profile.output_count] };
        }
    }
    if (hasPrimary(legacy.outputs[0..legacy.output_count])) return .{ .preferred = legacy.outputs[0..legacy.output_count] };
    if (hasPrimary(preferred.outputs[0..preferred.output_count])) return .{ .preferred = preferred.outputs[0..preferred.output_count] };
    return .{};
}

fn hasPrimary(specs: []const Config.Spec) bool {
    for (specs) |spec| if (spec.primary != null) return true;
    return false;
}

pub fn pollReload(service: *Service) bool {
    if (@import("../../DisplayPreview.zig").active()) return false;
    const tx = @import("../../ConfigTransaction.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    const lock = tx.Lock.acquire(util.gpa, io, false) catch return false;
    defer lock.release();
    _ = tx.recover(util.gpa, io) catch return false;
    const wm_fingerprint = configFingerprint(true);
    const persisted_fingerprint = configFingerprint(false);
    if (wm_fingerprint == service.wm_fingerprint and persisted_fingerprint == service.persisted_fingerprint) return false;
    _ = service.reload(true);
    log.info("output configuration hot-reloaded", .{});
    return true;
}

/// Pure projection of applyConfigured, including its all-rejected fallback.
/// No state is published until the caller tests/accepts the complete plan.
pub const ConfiguredPlan = struct { plan: OutputManager.Plan, activated_profile: ?Config.Text = null };
pub fn prepareConfigured(legacy: *const Config.Snapshot, preferred: *const Config.Snapshot) !ConfiguredPlan {
    var selected: [Config.max_outputs * 2]Config.Spec = undefined;
    const specs = Config.configuredSpecs(legacy, preferred, &selected);
    if (specs.len == 0) return .{ .plan = .{} };
    const fallback = Config.effectiveFallbackProfile(legacy, preferred);
    const prepared = server.om.prepareSpecs(specs) catch |err| {
        const profile = Config.effectiveProfile(legacy, preferred, fallback) orelse return err;
        const plan = try server.om.prepareSpecs(profile.outputs[0..profile.output_count]);
        return .{ .plan = plan, .activated_profile = if (reportOk(&plan.report)) profile.name else null };
    };
    if (prepared.report.applied == 0 and prepared.report.total_rejections != 0 and fallback.len != 0) {
        if (Config.effectiveProfile(legacy, preferred, fallback)) |profile| {
            const plan = server.om.prepareSpecs(profile.outputs[0..profile.output_count]) catch return .{ .plan = prepared };
            return .{ .plan = plan, .activated_profile = if (reportOk(&plan.report)) profile.name else null };
        }
    }
    return .{ .plan = prepared };
}

fn applyConfiguredSpecs(service: *Service, specs: []const Config.Spec, allow_fallback: bool) OutputManager.ApplyReport {
    if (specs.len == 0) return .{};
    const report = server.om.applySpecs(specs) catch |err| {
        log.warn("configured output transaction rejected: {}", .{err});
        if (allow_fallback) {
            const fallback = service.fallbackProfile();
            if (fallback.len != 0) _ = service.applyProfile(fallback) catch .{};
        }
        return .{};
    };
    logApplyReport("configured output", &report);
    if (allow_fallback) {
        const fallback = service.fallbackProfile();
        if (report.applied == 0 and report.total_rejections != 0 and fallback.len != 0) {
            return service.applyProfile(fallback) catch report;
        }
    }
    return report;
}

fn applyConfigured(service: *Service) OutputManager.ApplyReport {
    var selected: [Config.max_outputs * 2]Config.Spec = undefined;
    const specs = Config.configuredSpecs(&service.config, &service.persisted, &selected);
    return service.applyConfiguredSpecs(specs, true);
}

fn resolveConfiguredOutputs(specs: []const Config.Spec, destination: []ResolvedOutput) []ResolvedOutput {
    var count: usize = 0;
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        if (count == destination.len) break;
        var resolved: Config.Spec = .{};
        for (specs) |*spec| if (OutputManager.matchesSpec(spec, wlr_output)) Config.mergeResolved(&resolved, spec);
        destination[count] = .{ .output = wlr_output, .spec = if (Config.hasStateField(&resolved)) resolved else null };
        count += 1;
    }
    return destination[0..count];
}

fn captureConfiguredResolved(service: *const Service, destination: []ResolvedOutput) []ResolvedOutput {
    var selected: [Config.max_outputs * 2]Config.Spec = undefined;
    const specs = Config.configuredSpecs(&service.config, &service.persisted, &selected);
    return resolveConfiguredOutputs(specs, destination);
}

/// Reconcile a config reload by applying only fields whose effective declaration
/// changed. Unchanged declarations leave runtime edits (for example a stream
/// session disabling an output while outputs.toml still says enabled = true) intact.
fn applyConfiguredChanges(service: *Service, previous: []const ResolvedOutput) ?OutputManager.ApplyReport {
    var selected: [Config.max_outputs * 2]Config.Spec = undefined;
    const specs = Config.configuredSpecs(&service.config, &service.persisted, &selected);
    var changes: [Config.max_outputs]Config.Spec = undefined;
    var change_count: usize = 0;
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        var next: Config.Spec = .{};
        for (specs) |*spec| if (OutputManager.matchesSpec(spec, wlr_output)) Config.mergeResolved(&next, spec);
        const next_spec: ?Config.Spec = if (Config.hasStateField(&next)) next else null;
        var old_spec: ?Config.Spec = null;
        for (previous) |entry| if (entry.output == wlr_output) {
            old_spec = entry.spec;
            break;
        };
        const diff = Config.changedSpec(old_spec, next_spec) orelse continue;
        if (change_count == changes.len) break;
        var targeted = diff;
        if (!targeted.name.set(std.mem.span(wlr_output.name))) continue;
        changes[change_count] = targeted;
        change_count += 1;
    }
    if (change_count == 0) return null;
    // A global fallback profile is a full application, which would overwrite
    // runtime state on outputs this incremental reload did not touch.
    const report = service.applyConfiguredSpecs(changes[0..change_count], false);
    return report;
}

/// Apply the configured policy to one newly connected output only. Existing
/// outputs keep any runtime state established by output-management, power
/// management or stream-session clients.
fn applyConfiguredToOutput(service: *Service, output: *Output) void {
    const wlr_output = output.wlr_output orelse return;
    var selected: [Config.max_outputs * 2]Config.Spec = undefined;
    const specs = Config.configuredSpecs(&service.config, &service.persisted, &selected);
    var matching: [Config.max_outputs * 2]Config.Spec = undefined;
    var count: usize = 0;
    for (specs) |spec| {
        if (!Config.hasStateField(&spec)) continue;
        if (!OutputManager.matchesSpec(&spec, wlr_output)) continue;
        if (count == matching.len) break;
        var targeted = spec;
        targeted.edid = .{};
        if (!targeted.name.set(std.mem.span(wlr_output.name))) continue;
        matching[count] = targeted;
        count += 1;
    }
    if (count == 0) return;
    _ = service.applyConfiguredSpecs(matching[0..count], false);
}

/// Apply a runtime-only clockwise quarter turn to one exact output. The
/// transform-only spec preserves every other scheduled field and rides the
/// normal atomic output transaction and rollback path.
pub fn rotateOutputClockwise(_: *Service, output_id: u64) bool {
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        if (output.policyId() != output_id) continue;
        const wlr_output = output.wlr_output orelse return false;
        const current = Config.parseTransform(OutputManager.transformName(output.scheduled.transform)) orelse return false;
        var spec: Config.Spec = .{ .transform = Config.rotateClockwise(current) };
        if (!spec.name.set(std.mem.span(wlr_output.name))) return false;
        const report = server.om.applySpecs(&.{spec}) catch |err| {
            log.warn("output rotation transaction rejected: {}", .{err});
            return false;
        };
        logApplyReport("output rotation keybinding", &report);
        return report.applied == 1 and report.total_rejections == 0;
    }
    return false;
}

fn applyProfile(service: *Service, name: []const u8) !OutputManager.ApplyReport {
    const profile = Config.effectiveProfile(&service.config, &service.persisted, name) orelse return error.UnknownProfile;
    const report = try server.om.applySpecs(profile.outputs[0..profile.output_count]);
    logApplyReport("output profile", &report);
    if (reportOk(&report)) {
        _ = service.active_profile.set(name);
        server.om.display_revision += 1;
        service.broadcastProfileChanged();
    }
    return report;
}

fn noteHotplug(service: *Service) void {
    @import("../../DisplayPreview.zig").hotplug();
    service.broadcastHotplug();
    service.captureOutputNames();
}

pub fn outputAdded(service: *Service, output: *Output) void {
    if (!service.started) return;
    service.noteHotplug();
    service.applyConfiguredToOutput(output);
    service.output_fingerprint = outputFingerprint();
    service.broadcastOutputChanged();
}

pub fn outputsChanged(service: *Service, hotplug: bool) void {
    if (!service.started) return;
    if (hotplug) service.noteHotplug();
    const fingerprint = outputFingerprint();
    if (!hotplug and fingerprint == service.output_fingerprint) return;
    service.output_fingerprint = fingerprint;
    service.broadcastOutputChanged();
}

fn openSocket(service: *Service) !void {
    const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    var directory: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&directory, "{s}/" ++ instance.name, .{runtime});
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const path = try std.fmt.bufPrint(&service.socket_path, "{s}/outputd.sock", .{dir_path});
    service.socket_path_len = path.len;
    service.socket_path[path.len] = 0;
    _ = linux.unlink(@ptrCast(&service.socket_path));

    const socket_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket_rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(socket_rc);
    errdefer _ = linux.close(fd);
    var address: linux.sockaddr.un = .{ .path = @as([108]u8, @splat(0)) };
    if (path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..path.len], path);
    const bind_rc = linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un));
    if (linux.errno(bind_rc) != .SUCCESS) return error.BindFailed;
    if (linux.errno(linux.listen(fd, max_clients)) != .SUCCESS) return error.ListenFailed;
    _ = linux.chmod(@ptrCast(&service.socket_path), 0o600);
    service.listen_fd = fd;
    service.listen_source = try server.wl_server.getEventLoop().addFd(*Service, fd, .{ .readable = true }, handleAccept, service);
    log.info("output protocol=1 listening on {s}", .{path});
}

fn handleAccept(_: c_int, mask: wl.EventMask, service: *Service) c_int {
    if (mask.hangup or mask.@"error") return 0;
    while (true) {
        const rc = linux.accept4(service.listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN => return 0,
            else => return 0,
        }
        const fd: i32 = @intCast(rc);
        if (!sameUid(fd)) {
            _ = linux.close(fd);
            continue;
        }
        const client = service.freeClient() orelse {
            _ = linux.close(fd);
            continue;
        };
        client.fd = fd;
        client.source = server.wl_server.getEventLoop().addFd(*Client, fd, .{ .readable = true }, handleClient, client) catch {
            service.closeClient(client);
            continue;
        };
    }
}

fn handleClient(fd: c_int, mask: wl.EventMask, client: *Client) c_int {
    if (mask.hangup or mask.@"error") {
        client.service.closeClient(client);
        return 0;
    }
    var temp: [8192]u8 = undefined;
    var peer_closed = false;
    while (true) {
        const rc = linux.recvfrom(fd, &temp, temp.len, 0, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN => break,
            else => {
                client.service.closeClient(client);
                return 0;
            },
        }
        if (rc == 0) {
            peer_closed = true;
            break;
        }
        const amount: usize = rc;
        if (client.input_len + amount > client.input.len) {
            client.service.sendError(client, "request too large");
            client.service.closeClient(client);
            return 0;
        }
        @memcpy(client.input[client.input_len .. client.input_len + amount], temp[0..amount]);
        client.input_len += amount;
    }
    while (std.mem.indexOfScalar(u8, client.input[0..client.input_len], '\n')) |newline| {
        const line = std.mem.trim(u8, client.input[0..newline], "\r \t");
        if (line.len != 0) client.service.handleRequest(client, line);
        const consumed = newline + 1;
        std.mem.copyForwards(u8, client.input[0 .. client.input_len - consumed], client.input[consumed..client.input_len]);
        client.input_len -= consumed;
        if (client.fd < 0) return 0;
    }
    if (peer_closed and client.input_len != 0) {
        const line = std.mem.trim(u8, client.input[0..client.input_len], "\r \t");
        if (line.len != 0) client.service.handleRequest(client, line);
        client.input_len = 0;
    }
    if (peer_closed) client.service.closeClient(client);
    return 0;
}

fn handleRequest(service: *Service, client: *Client, line: []const u8) void {
    var parsed = std.json.parseFromSlice(std.json.Value, util.gpa, line, .{}) catch {
        service.sendError(client, "bad json");
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return service.sendError(client, "expected object");
    const op_value = parsed.value.object.get("op") orelse return service.sendError(client, "unknown op ''");
    if (op_value != .string) return service.sendError(client, "op must be a string");
    const op = op_value.string;
    if (std.mem.eql(u8, op, "create_virtual")) return service.handleCreateVirtual(client, parsed.value.object);
    if (std.mem.eql(u8, op, "remove_virtual")) return service.handleRemoveVirtual(client, parsed.value.object);
    if (comptime build_options.toplevel_drag_testing) {
        if (std.mem.eql(u8, op, "test_toplevel_drag_touch")) {
            var buffer: [256]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            @import("../../ToplevelDragTest.zig").request(parsed.value.object, &writer) catch |err| return service.sendError(client, @errorName(err));
            return service.sendStatic(client, writer.buffered());
        }
    }
    if (comptime build_options.tablet_testing) {
        if (std.mem.eql(u8, op, "test_tablet")) {
            var buffer: [2048]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            @import("../../TabletTest.zig").request(parsed.value.object, &writer) catch |err| return service.sendError(client, @errorName(err));
            return service.sendStatic(client, writer.buffered());
        }
    }
    if (comptime build_options.output_retry_testing) {
        if (std.mem.eql(u8, op, "test_output_retry")) return service.handleRetryTest(client, parsed.value.object);
    }
    if (std.mem.eql(u8, op, "version")) return service.sendStatic(client, "{\"ok\":true,\"daemon\":\"aqueous-outputd\",\"version\":\"0.0.1\",\"protocol\":1}\n");
    if (std.mem.eql(u8, op, "list")) return service.sendList(client, true, null);
    if (std.mem.eql(u8, op, "input_devices")) {
        if (parsed.value.object.count() != 1) return service.sendError(client, "unexpected input_devices parameters");
        service.sendInputDevices(client) catch service.sendError(client, "input discovery failed");
        return;
    }
    if (std.mem.eql(u8, op, "cursor_state")) return service.sendCursorState(client);
    if (std.mem.eql(u8, op, "reload")) {
        if (@import("../../DisplayPreview.zig").active()) return service.sendError(client, "display_preview_busy");
        const tx = @import("../../ConfigTransaction.zig");
        const io = std.Io.Threaded.global_single_threaded.io();
        const lock = tx.Lock.acquire(util.gpa, io, false) catch |err| return service.sendError(client, @errorName(err));
        defer lock.release();
        _ = tx.recover(util.gpa, io) catch |err| return service.sendError(client, @errorName(err));
        const report = service.reload(true);
        service.broadcastOutputChanged();
        if (report) |*value| return service.sendList(client, reportOk(value), value);
        return service.sendList(client, true, null);
    }
    if (std.mem.eql(u8, op, "subscribe")) {
        client.subscribed = true;
        return service.sendStatic(client, "{\"ok\":true,\"subscribed\":true}\n");
    }
    if (std.mem.eql(u8, op, "apply_profile")) {
        const name = jsonString(parsed.value.object.get("name")) orelse return service.sendError(client, "missing 'name'");
        const report = service.applyProfile(name) catch |err| return switch (err) {
            error.UnknownProfile => service.sendError(client, "unknown profile"),
            else => service.sendApplyError(client, @errorCast(err)),
        };
        return service.sendList(client, reportOk(&report), &report);
    }
    if (std.mem.eql(u8, op, "set")) return service.handleSet(client, parsed.value.object.get("changes"));
    if (std.mem.eql(u8, op, "save_profile")) return service.handleSaveProfile(client, &parsed.value);
    service.sendError(client, "unknown op");
}

/// Compiled out of production. The existing mode-0600 output socket lives in
/// the isolated test session's runtime directory. Arming/clearing never repaints.
fn handleRetryTest(service: *Service, client: *Client, request: std.json.ObjectMap) void {
    if (comptime !build_options.output_retry_testing) unreachable;
    const action = jsonString(request.get("action")) orelse "status";
    if (std.mem.eql(u8, action, "create")) {
        _ = OutputManager.createHeadlessOutputForTest(.{
            .name = jsonString(request.get("name")),
            // Preserve the fixture's original 1280x720 refresh-less output.
            .width = 1280,
            .height = 720,
            .refresh_mhz = 0,
        }) catch |err| return service.sendError(client, switch (err) {
            error.InvalidName => "invalid name",
            error.OutputAlreadyExists => "output already exists",
            error.HeadlessBackendUnavailable => "headless backend required",
            error.TooManyOutputs => "too many outputs",
            error.DisplayPreviewBusy => "display preview busy",
            else => "output allocation failed",
        });
        return service.sendStatic(client, "{\"ok\":true}\n");
    }
    if (std.mem.eql(u8, action, "destroy")) {
        const name = jsonString(request.get("name")) orelse return service.sendError(client, "missing name");
        OutputManager.removeHeadlessOutputForTest(name) catch |err| return service.sendError(client, switch (err) {
            error.OutputNotFound => "output not found",
            error.NotVirtualOutput => "headless output required",
            error.DisplayPreviewBusy => "display preview busy",
        });
        return service.sendStatic(client, "{\"ok\":true}\n");
    }
    if (std.mem.eql(u8, action, "recover_renderer")) {
        if (comptime !build_options.vulkan_effects) return service.sendError(client, "Vulkan effects disabled");
        server.requestRendererRecovery("test harness");
        return service.sendStatic(client, "{\"ok\":true}\n");
    }
    if (std.mem.eql(u8, action, "recover_renderer_resume")) {
        if (comptime !build_options.vulkan_effects) return service.sendError(client, "Vulkan effects disabled");
        server.requestResumeRendererRecovery();
        return service.sendStatic(client, "{\"ok\":true}\n");
    }
    const name = jsonString(request.get("name")) orelse return service.sendError(client, "missing name");
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        if (!std.mem.eql(u8, name, output.policyName())) continue;
        if (std.mem.eql(u8, action, "arm")) {
            const stage = std.meta.stringToEnum(@import("../../output_retry.zig").Stage, jsonString(request.get("stage")) orelse "output_commit") orelse return service.sendError(client, "invalid stage");
            const count = jsonInt(request.get("count") orelse return service.sendError(client, "missing count")) orelse return service.sendError(client, "invalid count");
            if (count < -1) return service.sendError(client, "invalid count");
            output.retry_test = .{
                .stage = stage,
                .remaining = count,
                .disable_retry = jsonBool(request.get("disable_retry")) orelse false,
                .simulate_overlay = jsonBool(request.get("simulate_overlay")) orelse false,
                .simulate_color_pipeline = jsonBool(request.get("simulate_color_pipeline")) orelse false,
            };
        } else if (std.mem.eql(u8, action, "preview_test_failure")) {
            @import("../../DisplayPreview.zig").test_fail_next = true;
        } else if (std.mem.eql(u8, action, "preview_reject_present")) {
            @import("../../DisplayPreview.zig").test_reject_present = true;
        } else if (std.mem.eql(u8, action, "preview_fail_all_tests")) {
            @import("../../DisplayPreview.zig").test_fail_all = jsonBool(request.get("fail")) orelse return service.sendError(client, "missing fail");
        } else if (std.mem.eql(u8, action, "preview_commit_failure")) {
            @import("../../DisplayPreview.zig").test_fail_commit = true;
        } else if (std.mem.eql(u8, action, "preview_hold_completion")) {
            @import("../../DisplayPreview.zig").test_hold_completion = jsonBool(request.get("hold")) orelse return service.sendError(client, "missing hold");
        } else if (std.mem.eql(u8, action, "preview_partial_commit")) {
            @import("../../DisplayPreview.zig").test_partial_commit = true;
        } else if (std.mem.eql(u8, action, "preview_session_inactive")) {
            @import("../../DisplayPreview.zig").test_session_inactive = jsonBool(request.get("inactive")) orelse return service.sendError(client, "missing inactive");
        } else if (std.mem.eql(u8, action, "vrr_backend")) {
            if (!wlr_output.isHeadless()) return service.sendError(client, "headless output required");
            output.adaptive_sync_test.enabled = jsonBool(request.get("enabled")) orelse return service.sendError(client, "missing enabled");
            output.adaptive_sync_test.actual = false;
            output.adaptive_sync_policy.reset();
            server.wm.dirtyWindowing();
        } else if (std.mem.eql(u8, action, "vrr_fail")) {
            output.adaptive_sync_test.fail_next = true;
        } else if (std.mem.eql(u8, action, "vrr_inactive")) {
            output.adaptive_sync_test.inactive = jsonBool(request.get("inactive")) orelse return service.sendError(client, "missing inactive");
            output.adaptive_sync_policy.reset();
            server.wm.dirtyWindowing();
        } else if (std.mem.eql(u8, action, "damage")) {
            if (output.scene_output) |scene_output| scene_output.damage_ring.addWhole();
            wlr_output.scheduleFrame();
        } else if (!std.mem.eql(u8, action, "status") and !std.mem.eql(u8, action, "mirror_pixels")) return service.sendError(client, "invalid action");
        var pixels: [5]?u32 = @splat(null);
        if (std.mem.eql(u8, action, "mirror_pixels")) {
            if (output.mirror.submitted) |buffer| {
                if (wlr.Texture.fromBuffer(server.renderer, buffer)) |texture| {
                    defer texture.destroy();
                    const points = [_][2]i32{ .{ @divTrunc(buffer.width, 2), @divTrunc(buffer.height, 2) }, .{ 0, @divTrunc(buffer.height, 2) }, .{ buffer.width - 1, @divTrunc(buffer.height, 2) }, .{ @divTrunc(buffer.width, 2), 0 }, .{ @divTrunc(buffer.width, 2), buffer.height - 1 } };
                    for (points, 0..) |point, i| {
                        var pixel: u32 = 0;
                        if (texture.readPixels(&.{ .data = &pixel, .format = 0x34325241, .stride = 4, .dst_x = 0, .dst_y = 0, .src_box = .{ .x = point[0], .y = point[1], .width = 1, .height = 1 } })) pixels[i] = pixel & 0xffffff;
                    }
                }
            }
        }
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        std.json.Stringify.value(.{
            .ok = true,
            .mirror_pixels = pixels,
            .vrr_attempts = output.adaptive_sync_policy.attempts,
            .repaint_delay = @tagName(output.repaint_delay),
            .repaint_content = output.repaint_content,
            .repaint_pace = output.repaint_pace,
            .effective_adaptive_sync = output.adaptiveSyncTarget(output.current),
            .actual_vrr = output.actualAdaptiveSync(),
            .adaptive_sync_error = output.adaptiveSyncError(),
            .mirror_copies = output.mirror.copies,
            .policy_exposed = output.policyExposed(),
            .mirror_status = output.mirror.status(output),
            .now_ms = Output.retryNowMs(),
            .retry = output.retry,
            .timer_armed = output.retry_timer_armed,
            .pacing_timer_armed = output.pacing_timer_armed,
            .pacing_max_gap_ms = output.pacing_max_gap_ms,
            .retry_episodes = output.retry_episodes,
            .frame_pending = wlr_output.frame_pending,
            .commit_seq = wlr_output.commit_seq,
            .render_locks = wlr_output.attach_render_locks,
            .presentation_path = @import("../../render/Presentation.zig").name(wlr_output),
            .fault_remaining = output.retry_test.remaining,
            .session_locked = server.lock_manager.state == .locked,
            .lock_render_state = @tagName(output.lock_render_state),
        }, .{}, &writer) catch return;
        writer.writeByte('\n') catch return;
        return service.sendStatic(client, writer.buffered());
    }
    service.sendError(client, "output not found");
}

fn handleCreateVirtual(service: *Service, client: *Client, request: std.json.ObjectMap) void {
    const name_value = request.get("name");
    const requested_name: ?[]const u8 = if (name_value) |value| switch (value) {
        .string => |name| name,
        else => return service.sendError(client, "invalid name"),
    } else null;
    if (request.count() != 1 + @as(usize, @intFromBool(name_value != null))) {
        return service.sendError(client, "unexpected create_virtual parameters");
    }
    const output = OutputManager.createHeadlessOutput(.{ .name = requested_name }) catch |err| return service.sendError(client, switch (err) {
        error.InvalidName => "invalid name",
        error.InvalidMode => "invalid mode",
        error.OutputAlreadyExists => "output already exists",
        error.TooManyOutputs => "too many outputs",
        error.HeadlessBackendUnavailable => "headless backend unavailable",
        error.OutputCreationFailed => "output creation failed",
        error.DisplayPreviewBusy => "display preview busy",
        error.OutOfMemory => "out of memory",
    });
    var buffer: [max_response]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "ok", true) catch return;
    field(&json, "name", output.policyName()) catch return;
    json.objectField("output") catch return;
    writeOutput(&json, output) catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.sendStatic(client, writer.buffered());
}

fn handleRemoveVirtual(service: *Service, client: *Client, request: std.json.ObjectMap) void {
    const name = jsonString(request.get("name")) orelse return service.sendError(client, "missing 'name'");
    if (request.count() != 2) return service.sendError(client, "unexpected remove_virtual parameters");
    OutputManager.removeHeadlessOutput(name) catch |err| return service.sendError(client, switch (err) {
        error.OutputNotFound => "output not found",
        error.NotVirtualOutput => "output is not a virtual output",
        error.DisplayPreviewBusy => "display preview busy",
    });
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "ok", true) catch return;
    field(&json, "name", name) catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.sendStatic(client, writer.buffered());
}

fn handleSet(service: *Service, client: *Client, changes_value: ?std.json.Value) void {
    const changes = changes_value orelse return service.sendError(client, "missing 'changes' array");
    if (changes != .array) return service.sendError(client, "missing 'changes' array");
    var specs: [Config.max_outputs]Config.Spec = undefined;
    var count: usize = 0;
    for (changes.array.items) |value| {
        if (count == specs.len or value != .object) return service.sendError(client, "change must be an object");
        specs[count] = specFromJson(value.object) orelse return service.sendError(client, "invalid change");
        count += 1;
    }
    const report = server.om.applySpecs(specs[0..count]) catch |err| return service.sendApplyError(client, err);
    logApplyReport("output service set", &report);
    service.broadcastOutputChanged();
    service.sendList(client, reportOk(&report), &report);
}

fn specFromJson(object: std.json.ObjectMap) ?Config.Spec {
    var spec: Config.Spec = .{};
    if (jsonString(object.get("name"))) |value| if (!spec.name.set(value)) return null;
    if (jsonString(object.get("edid"))) |value| if (!spec.edid.set(value)) return null;
    if (object.get("mirror_of")) |value| {
        if (value != .string) return null;
        var name: Config.Text = .{};
        if (!name.set(value.string) or std.mem.indexOfAny(u8, value.string, "*?\n\r") != null) return null;
        spec.mirror_of = name;
    }
    spec.enabled = jsonBool(object.get("enabled"));
    if (jsonString(object.get("mode"))) |value| spec.mode = Config.parseMode(value) orelse return null;
    if (jsonNumber(object.get("scale"))) |value| {
        if (!std.math.isFinite(value)) return null;
        const scale: f32 = @floatCast(value);
        if (scaling.clampScale(scale) != scale) return null;
        spec.scale = scaling.normalizeScale(scale);
    }
    if (jsonString(object.get("transform"))) |value| spec.transform = Config.parseTransform(value) orelse return null;
    if (object.get("position")) |position| {
        if (position != .array or position.array.items.len != 2) return null;
        spec.x = jsonInt(position.array.items[0]) orelse return null;
        spec.y = jsonInt(position.array.items[1]) orelse return null;
    }
    spec.adaptive_sync = jsonBool(object.get("adaptive_sync"));
    if (object.get("fullscreen_only_adaptive_sync")) |value| {
        if (value != .bool) return null;
        spec.fullscreen_only_adaptive_sync = value.bool;
    }
    if (jsonString(object.get("tearing"))) |value| spec.tearing = Config.tearing_policy.Mode.parse(value) orelse return null;
    if (jsonNumber(object.get("vrr_cursor_hz"))) |value| {
        if (!std.math.isFinite(value) or value <= 0.0) return null;
        spec.vrr_cursor_hz = value;
    }
    spec.hdr = jsonBool(object.get("hdr"));
    if (object.get("hdr_level")) |value| spec.hdr_level = jsonHdrLevelChoice(value) orelse return null;
    if (object.get("sdr_white_level")) |value| {
        // Mirrors the 80–1000 cd/m² range enforced by the compositor's
        // output_hdr module.
        const white = jsonNumber(value) orelse return null;
        if (!std.math.isFinite(white) or white < 80.0 or white > 1000.0) return null;
        spec.sdr_white_level = white;
    }
    spec.auto_hdr = jsonBool(object.get("auto_hdr"));
    if (object.get("auto_hdr_boost")) |value| {
        const boost = jsonNumber(value) orelse return null;
        if (!std.math.isFinite(boost) or boost < 0.0 or boost > 1.0) return null;
        spec.auto_hdr_boost = boost;
    }
    if (object.get("color_filter")) |value| {
        spec.color_filter = switch (value) {
            .string => |text| color_filter.Mode.parse(text) orelse return null,
            else => return null,
        };
    }
    if (object.get("color_filter_strength")) |value| {
        const strength = jsonNumber(value) orelse return null;
        if (!std.math.isFinite(strength) or strength < 0.0 or strength > 1.0) return null;
        spec.color_filter_strength = strength;
    }
    if (spec.name.empty() and spec.edid.empty()) return null;
    return spec;
}

fn handleSaveProfile(service: *Service, client: *Client, request: *const std.json.Value) void {
    if (@import("../../DisplayPreview.zig").active()) return service.sendError(client, "display_preview_busy");
    const tx = @import("../../ConfigTransaction.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    const lock = tx.Lock.acquire(util.gpa, io, true) catch |err| return service.sendError(client, @errorName(err));
    defer lock.release();
    _ = tx.recover(util.gpa, io) catch |err| return service.sendError(client, @errorName(err));
    const name = jsonString(request.object.get("name")) orelse return service.sendError(client, "missing 'name'");
    const outputs = request.object.get("outputs") orelse return service.sendError(client, "missing 'outputs' array");
    if (outputs != .array) return service.sendError(client, "missing 'outputs' array");
    service.persistProfile(name, outputs.array.items) catch return service.sendError(client, "write failed");
    _ = service.reload(false);
    var response: [std.fs.max_path_bytes + 64]u8 = undefined;
    const path = outputsWritePath(&response) orelse return service.sendError(client, "write failed");
    var buffer: [std.fs.max_path_bytes + 80]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return service.sendError(client, "write failed");
    field(&json, "ok", true) catch return service.sendError(client, "write failed");
    field(&json, "path", path) catch return service.sendError(client, "write failed");
    json.endObject() catch return service.sendError(client, "write failed");
    writer.writeByte('\n') catch return service.sendError(client, "write failed");
    service.sendStatic(client, writer.buffered());
}

fn persistProfile(_: *Service, name: []const u8, outputs: []const std.json.Value) !void {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = outputsWritePath(&path_buffer) orelse return error.NoHome;
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = std.fs.path.dirname(path) orelse return error.NoHome;
    @memcpy(dir_buffer[0..directory.len], directory);
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, directory);
    const original_stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch null;
    const existing = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, util.gpa, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => try util.gpa.dupe(u8, ""),
        else => return err,
    };
    defer util.gpa.free(existing);
    var content: [max_config_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&content);
    try writer.writeAll(existing);
    try writer.writeAll("\n[[display.profile]]\nname = ");
    try writeTomlString(&writer, name);
    try writer.writeByte('\n');
    for (outputs) |value| {
        if (value != .object) continue;
        const spec = specFromJson(value.object) orelse continue;
        try writer.writeAll("\n[[display.profile.output]]\n");
        if (!spec.edid.empty()) {
            try writer.writeAll("edid = ");
            try writeTomlString(&writer, spec.edid.slice());
        } else {
            try writer.writeAll("name = ");
            try writeTomlString(&writer, spec.name.slice());
        }
        try writer.writeByte('\n');
        if (spec.mirror_of) |v| {
            try writer.writeAll("mirror_of = ");
            try writeTomlString(&writer, v.slice());
            try writer.writeByte('\n');
        }
        if (spec.enabled) |v| try writer.print("enabled = {}\n", .{v});
        if (spec.mode) |v| if (v.refresh_mhz) |refresh| try writer.print("mode = \"{d}x{d}@{d}.{d:0>3}\"\n", .{ v.width, v.height, @divTrunc(refresh, 1000), @mod(refresh, 1000) }) else try writer.print("mode = \"{d}x{d}\"\n", .{ v.width, v.height });
        if (spec.scale) |v| try writer.print("scale = {d}\n", .{v});
        if (spec.transform) |v| try writer.print("transform = \"{s}\"\n", .{configTransformName(v)});
        if (spec.x) |x| try writer.print("position = [{d}, {d}]\n", .{ x, spec.y.? });
        if (spec.adaptive_sync) |v| try writer.print("adaptive_sync = {}\n", .{v});
        if (spec.fullscreen_only_adaptive_sync) |v| try writer.print("fullscreen_only_adaptive_sync = {}\n", .{v});
        if (spec.tearing) |v| try writer.print("tearing = \"{s}\"\n", .{@tagName(v)});
        if (spec.vrr_cursor_hz) |v| try writer.print("vrr_cursor_hz = {d}\n", .{v});
        if (spec.hdr) |v| try writer.print("hdr = {}\n", .{v});
        if (spec.hdr_level) |v| switch (v) {
            .auto => try writer.writeAll("hdr_level = \"auto\"\n"),
            else => try writer.print("hdr_level = {s}\n", .{Config.hdrLevelChoiceName(v)}),
        };
        if (spec.sdr_white_level) |v| try writer.print("sdr_white_level = {d}\n", .{v});
        if (spec.auto_hdr) |v| try writer.print("auto_hdr = {}\n", .{v});
        if (spec.auto_hdr_boost) |v| try writer.print("auto_hdr_boost = {d}\n", .{v});
        if (spec.color_filter) |v| try writer.print("color_filter = \"{s}\"\n", .{@tagName(v)});
        if (spec.color_filter_strength) |v| try writer.print("color_filter_strength = {d}\n", .{v});
    }
    const tx = @import("../../ConfigTransaction.zig");
    const current = try tx.readOptional(util.gpa, io, path, max_config_bytes);
    defer if (current) |bytes| util.gpa.free(bytes);
    if ((current == null) != (original_stat == null)) return error.ExternalChange;
    if (current) |bytes| if (!std.mem.eql(u8, bytes, existing)) return error.ExternalChange;
    // One cooperating file: atomic replacement and parent fsync form the
    // complete generation boundary, under the same helper/loader lock.
    try tx.durableWrite(util.gpa, io, path, writer.buffered(), if (original_stat) |stat| @intCast(stat.permissions.toMode() & 0o777) else 0o600);
}

fn writeTomlString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| switch (byte) {
        '\\' => try writer.writeAll("\\\\"),
        '"' => try writer.writeAll("\\\""),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

fn reportOk(report: *const OutputManager.ApplyReport) bool {
    return report.applied != 0 or report.total_rejections == 0;
}

fn sendList(service: *Service, client: *Client, ok: bool, report: ?*const OutputManager.ApplyReport) void {
    var buffer: [max_response]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    json.objectField("ok") catch return;
    json.write(ok) catch return;
    if (report) |value| {
        field(&json, "applied", value.applied) catch return;
        field(&json, "partial", value.applied != 0 and value.total_rejections != 0) catch return;
        field(&json, "rejected", value.total_rejections) catch return;
        json.objectField("rejections") catch return;
        writeRejections(&json, value) catch return;
    }
    json.objectField("outputs") catch return;
    service.writeOutputs(&json) catch return;
    json.objectField("xwayland_scaling") catch return;
    server.xwayland_dpi.writeStatus(&json) catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.sendStatic(client, writer.buffered());
}

/// Exposes only the wlroots output-cursor state needed to qualify a real DRM
/// cursor plane. Screen-copy protocols force software cursors, so pixels from
/// grim cannot prove that the hardware plane received the scaled buffer.
fn sendCursorState(service: *Service, client: *Client) void {
    var buffer: [max_response]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "ok", true) catch return;
    const seat_cursor = server.input_manager.defaultSeat().cursor.wlr_cursor;
    field(&json, "x", seat_cursor.x) catch return;
    field(&json, "y", seat_cursor.y) catch return;
    json.objectField("outputs") catch return;
    json.beginArray() catch return;
    var it = server.om.outputs.iterator(.forward);
    while (it.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        const cursor = wlr_output.hardware_cursor;
        json.beginObject() catch return;
        field(&json, "name", std.mem.span(wlr_output.name)) catch return;
        field(&json, "scale", output.scheduled.scale) catch return;
        field(&json, "hardware_active", cursor != null) catch return;
        field(&json, "software_cursor_locks", wlr_output.software_cursor_locks) catch return;
        field(&json, "commit_seq", wlr_output.commit_seq) catch return;
        json.objectField("width") catch return;
        if (cursor) |value| json.write(value.width) catch return else json.write(null) catch return;
        json.objectField("height") catch return;
        if (cursor) |value| json.write(value.height) catch return else json.write(null) catch return;
        json.endObject() catch return;
    }
    json.endArray() catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.sendStatic(client, writer.buffered());
}

fn sendInputDevices(service: *Service, client: *Client) !void {
    const Mapping = @import("../../TabletMapping.zig");
    const policy = @import("tablet");
    var buffer: [max_response]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    try json.beginObject();
    try field(&json, "ok", true);
    try field(&json, "session", server.shell_manager.session[0..32]);
    try field(&json, "internal_policy", server.aqueous.mode.runsInternal());
    const config = &server.aqueous.config;
    const loader = @import("../config/loader.zig");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try field(&json, "wm_file", loader.resolveWmPath(&path_buffer, loader.Environment.read()) orelse "");
    try field(&json, "input_file", loader.resolveInputPath(&path_buffer, loader.Environment.read(), config.wm.input_path.slice()) orelse "");
    try field(&json, "base_tablets_valid", config.tablet_base.valid);
    var base = std.Io.Writer.Allocating.init(util.gpa);
    defer base.deinit();
    for (config.tablet_base.rules[0..config.tablet_base.count]) |*r| try policy.writeRule(&base.writer, r);
    try field(&json, "base_tablets", base.written());
    try json.objectField("devices");
    try json.beginArray();
    var devices = server.input_manager.devices.iterator(.forward);
    while (devices.next()) |device| {
        const id = Mapping.identity(device);
        try json.beginObject();
        var id_buf: [20]u8 = undefined;
        try field(&json, "id", try std.fmt.bufPrint(&id_buf, "{d}", .{device.shell_id}));
        try field(&json, "name", id.name);
        try field(&json, "type", @tagName(device.wlr_device.type));
        try field(&json, "vendor", id.vendor);
        try field(&json, "product", id.product);
        try field(&json, "path", id.path);
        try field(&json, "virtual", id.virtual);
        try field(&json, "seat", std.mem.span(device.seat.wlr_seat.name));
        const rule = if (config.wm.input.tablets.valid) config.wm.input.tablets.select(id) else null;
        try field(&json, "rule", if (rule) |r| r.id.slice() else "");
        try field(&json, "desired_output", if (rule) |r| r.output.slice() else "");
        try field(&json, "output_edid", if (rule) |r| r.output_edid.slice() else "");
        try field(&json, "status", @tagName(device.tablet_mapping.status));
        var pending = false;
        var relative_tools = false;
        var tools = server.input_manager.tablet_tools.iterator(.forward);
        while (tools.next()) |tool| if (tool.tablet) |tablet| {
            if (&tablet.device == device and tool.deferred_mapping) pending = true;
            if (&tablet.device == device and (tool.wp_tool.wlr_tool.type == .mouse or tool.wp_tool.wlr_tool.type == .lens)) relative_tools = true;
        };
        try field(&json, "pending", pending);
        try field(&json, "relative_tools", relative_tools);
        var name: []const u8 = "";
        var outputs = server.om.outputs.iterator(.forward);
        while (outputs.next()) |output| if (device.tablet_mapping.status == .resolved and output.policyId() == device.tablet_mapping.output_id) {
            name = output.policyName();
        };
        try field(&json, "output", name);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("outputs");
    try json.beginArray();
    var outputs = server.om.outputs.iterator(.forward);
    while (outputs.next()) |output| {
        const native = output.wlr_output orelse continue;
        var hash: [71]u8 = undefined;
        try json.beginObject();
        try field(&json, "name", output.policyName());
        try field(&json, "edid", OutputManager.outputIdentityHash(native, &hash) orelse "");
        try field(&json, "enabled", native.enabled and output.current.state == .enabled);
        try field(&json, "mirror", !output.current.mirror_of.empty());
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writer.writeByte('\n');
    service.sendStatic(client, writer.buffered());
}

fn writeRejections(json: *std.json.Stringify, report: *const OutputManager.ApplyReport) !void {
    try json.beginArray();
    for (report.rejections[0..report.rejection_count]) |rejection| {
        try json.beginObject();
        try field(json, "spec_index", rejection.spec_index);
        try field(json, "matcher_kind", @tagName(rejection.matcher_kind));
        try field(json, "matcher", rejection.matcher.slice());
        try json.objectField("output");
        if (rejection.output_name) |name| try json.write(name) else try json.write(null);
        try field(json, "error", OutputManager.rejectionMessage(rejection.reason));
        try json.endObject();
    }
    try json.endArray();
    if (report.total_rejections > report.rejection_count) {
        try field(json, "rejections_truncated", report.total_rejections - report.rejection_count);
    }
}

fn logApplyReport(context: []const u8, report: *const OutputManager.ApplyReport) void {
    for (report.rejections[0..report.rejection_count]) |rejection| {
        const matcher_kind = @tagName(rejection.matcher_kind);
        const matcher = rejection.matcher.slice();
        const reason = OutputManager.rejectionMessage(rejection.reason);
        if (rejection.output_name) |output_name| {
            log.warn("{s}: spec[{d}] {s}={s} rejected for output {s}: {s}", .{
                context,
                rejection.spec_index,
                matcher_kind,
                matcher,
                output_name,
                reason,
            });
        } else {
            log.warn("{s}: spec[{d}] {s}={s} rejected: {s}", .{
                context,
                rejection.spec_index,
                matcher_kind,
                matcher,
                reason,
            });
        }
    }
    if (report.total_rejections > report.rejection_count) {
        log.warn("{s}: {d} additional rejection(s) omitted", .{ context, report.total_rejections - report.rejection_count });
    }
    log.info("{s}: staged {d} output(s), rejected {d} setting(s)", .{ context, report.applied, report.total_rejections });
}

fn writeOutputs(_: *Service, json: *std.json.Stringify) !void {
    try json.beginArray();
    var it = server.om.outputs.iterator(.forward);
    while (it.next()) |output| {
        if (output.wlr_output == null) continue;
        try writeOutput(json, output);
    }
    try json.endArray();
}

fn writeOutput(json: *std.json.Stringify, output: *Output) !void {
    const wlr_output = output.wlr_output orelse return error.OutputDestroyed;
    const state = output.scheduled;
    try json.beginObject();
    try field(json, "name", std.mem.span(wlr_output.name));
    try field(json, "virtual", output.virtual);
    try optionalField(json, "make", wlr_output.make);
    try optionalField(json, "model", wlr_output.model);
    try optionalField(json, "serial", wlr_output.serial);
    var hash_buffer: [71]u8 = undefined;
    try json.objectField("edid_sha256");
    if (identityHash(wlr_output, &hash_buffer)) |hash| try json.write(hash) else try json.write(null);
    try field(json, "enabled", state.state == .enabled);
    try field(json, "x", state.x);
    try field(json, "y", state.y);
    try field(json, "scale", state.scale);
    try field(json, "transform", OutputManager.transformName(state.transform));
    try field(json, "mirror_of", state.mirror_of.slice());
    try field(json, "mirror_status", output.mirror.status(output));
    try field(json, "mirror_error", output.mirror.failure);
    try field(json, "presentation_path", @import("../../render/Presentation.zig").name(wlr_output));
    try field(json, "adaptive_sync", state.adaptive_sync);
    try field(json, "fullscreen_only_adaptive_sync", state.fullscreen_only_adaptive_sync);
    try field(json, "tearing", @tagName(state.tearing));
    try field(json, "vrr_cursor_hz", state.vrr_cursor_hz);
    try field(json, "effective_adaptive_sync", output.adaptiveSyncTarget(state));
    try field(json, "effective_tearing", output.tearingTarget(state));
    try field(json, "tearing_active", output.tearing_active);
    try field(json, "actual_vrr", output.actualAdaptiveSync());
    try field(json, "pacing_max_gap_ms", output.pacing_max_gap_ms);
    try field(json, "retry_episodes", output.retry_episodes);
    const refresh_now = util.timestamp();
    const refresh_now_ns: i64 = @as(i64, @intCast(refresh_now.sec)) * std.time.ns_per_s + @as(i64, @intCast(refresh_now.nsec));
    try field(json, "live_refresh_mhz", output.refresh_tracker.liveMhz());
    try field(json, "refresh_age_ms", output.refresh_tracker.ageMs(refresh_now_ns));
    try field(json, "refresh_source", @tagName(output.refresh_tracker.source));
    try field(json, "adaptive_sync_error", output.adaptiveSyncError());
    try field(json, "modeset_error", output.modeset_failure);
    try field(json, "hdr", state.hdr_enabled);
    try field(json, "hdr_level", @as(u16, @backingInt(state.hdr_level)));
    try field(json, "sdr_white_level", state.sdr_white_level);
    try field(json, "auto_hdr", state.auto_hdr);
    try field(json, "auto_hdr_boost", state.auto_hdr_boost);
    try field(json, "color_filter", @tagName(state.color_filter));
    try field(json, "color_filter_strength", state.color_filter_strength);
    try field(json, "color_filter_hw_capable", Output.colorFilterHwCapable(wlr_output));
    try field(json, "auto_hdr_capable", Output.hdr.capable(wlr_output) and build_options.vulkan_effects);
    try field(json, "hdr_capable", Output.hdr.capable(wlr_output));
    try field(json, "hdr_active", Output.hdr.active(wlr_output));
    try json.objectField("hdr_edid_max_luminance");
    if (Output.hdr.edidDesiredMaxLuminance(wlr_output)) |luminance| try json.write(luminance) else try json.write(null);
    var format_buffer: [4]u8 = undefined;
    try field(json, "render_format", Output.hdr.formatName(wlr_output.render_format, &format_buffer));
    try json.objectField("supported_primaries");
    try writeSupportedPrimaries(json, wlr_output.supported_primaries);
    try json.objectField("supported_transfer_functions");
    try writeSupportedTransferFunctions(json, wlr_output.supported_transfer_functions);
    try json.objectField("current_mode");
    try writeModeState(json, state);
    try json.objectField("modes");
    try json.beginArray();
    var modes = wlr_output.modes.iterator(.forward);
    while (modes.next()) |mode| {
        try json.beginObject();
        try field(json, "width", mode.width);
        try field(json, "height", mode.height);
        try field(json, "refresh", @as(f64, @floatFromInt(mode.refresh)) / 1000.0);
        try field(json, "preferred", mode.preferred);
        try field(json, "current", switch (state.mode) {
            .standard => |current| current == mode,
            else => false,
        });
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn writeModeState(json: *std.json.Stringify, state: Output.State) !void {
    const mode = switch (state.mode) {
        .standard => |value| .{ value.width, value.height, value.refresh },
        .custom => |value| .{ value.width, value.height, value.refresh },
        .none => return json.write(null),
    };
    try json.beginObject();
    try field(json, "width", mode[0]);
    try field(json, "height", mode[1]);
    try field(json, "refresh", @as(f64, @floatFromInt(mode[2])) / 1000.0);
    try json.endObject();
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

fn optionalField(json: *std.json.Stringify, name: []const u8, value: ?[*:0]u8) !void {
    try json.objectField(name);
    if (value) |text| try json.write(std.mem.span(text)) else try json.write(null);
}

fn writeSupportedPrimaries(json: *std.json.Stringify, mask: u32) !void {
    try json.beginArray();
    if (mask & @as(u32, @intCast(@backingInt(wlr.color.NamedPrimaries.srgb))) != 0) try json.write("srgb");
    if (mask & @as(u32, @intCast(@backingInt(wlr.color.NamedPrimaries.bt2020))) != 0) try json.write("bt2020");
    try json.endArray();
}

fn writeSupportedTransferFunctions(json: *std.json.Stringify, mask: u32) !void {
    try json.beginArray();
    const entries = .{
        .{ wlr.color.TransferFunction.srgb, "srgb" },
        .{ wlr.color.TransferFunction.st2084_pq, "st2084_pq" },
        .{ wlr.color.TransferFunction.ext_linear, "ext_linear" },
        .{ wlr.color.TransferFunction.gamma22, "gamma22" },
        .{ wlr.color.TransferFunction.bt1886, "bt1886" },
    };
    inline for (entries) |entry| {
        if (mask & @as(u32, @intCast(@backingInt(entry[0]))) != 0) try json.write(entry[1]);
    }
    try json.endArray();
}

fn sendApplyError(service: *Service, client: *Client, err: OutputManager.ApplyError) void {
    service.sendError(client, switch (err) {
        error.DisplayPreviewBusy => "display preview owns the output configuration",
        error.MissingMatcher => "missing 'name' or 'edid'",
        error.UnknownOutput => "unknown output or no valid wildcard matches",
        error.WildcardPosition => "position not allowed with wildcard name",
        error.ModeNotAdvertised => "mode not in availableModes",
        error.HdrUnsupported => "HDR10 is not supported by the output, renderer, or 10-bit scanout path",
        error.InvalidCoordinates => "coordinates are incompatible with Xwayland",
        error.TooManyOutputs => "too many outputs",
        error.InvalidMirror => "mirroring requires one SDR pair with normal transforms, fixed refresh on the destination, and a supported renderer; self references and chains are forbidden",
    });
}

fn sendError(service: *Service, client: *Client, message: []const u8) void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "ok", false) catch return;
    field(&json, "error", message) catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.sendStatic(client, writer.buffered());
}

fn sendStatic(_: *Service, client: *Client, message: []const u8) void {
    var sent: usize = 0;
    while (sent < message.len) {
        const rc = linux.sendto(client.fd, message[sent..].ptr, message.len - sent, linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(rc) != .SUCCESS) return;
        sent += rc;
    }
}

fn broadcastOutputChanged(service: *Service) void {
    var buffer: [max_response]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "event", "output-changed") catch return;
    json.objectField("data") catch return;
    json.beginObject() catch return;
    json.objectField("outputs") catch return;
    service.writeOutputs(&json) catch return;
    json.endObject() catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.broadcast(writer.buffered());
}

fn broadcastHotplug(service: *Service) void {
    var current: [Config.max_outputs]Config.Text = undefined;
    const current_count = collectOutputNames(&current);
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "event", "hotplug") catch return;
    json.objectField("data") catch return;
    json.beginObject() catch return;
    json.objectField("added") catch return;
    json.beginArray() catch return;
    for (current[0..current_count]) |*name| if (!containsName(service.known_outputs[0..service.known_output_count], name.slice())) json.write(name.slice()) catch return;
    json.endArray() catch return;
    json.objectField("removed") catch return;
    json.beginArray() catch return;
    for (service.known_outputs[0..service.known_output_count]) |*name| if (!containsName(current[0..current_count], name.slice())) json.write(name.slice()) catch return;
    json.endArray() catch return;
    json.endObject() catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.broadcast(writer.buffered());
}

fn broadcastProfileChanged(service: *Service) void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    json.beginObject() catch return;
    field(&json, "event", "profile-changed") catch return;
    json.objectField("data") catch return;
    json.beginObject() catch return;
    field(&json, "name", service.active_profile.slice()) catch return;
    json.endObject() catch return;
    json.endObject() catch return;
    writer.writeByte('\n') catch return;
    service.broadcast(writer.buffered());
}

fn broadcast(service: *Service, message: []const u8) void {
    for (&service.clients) |*client| if (client.fd >= 0 and client.subscribed) service.sendStatic(client, message);
}

fn freeClient(service: *Service) ?*Client {
    for (&service.clients) |*client| if (client.fd < 0) return client;
    return null;
}

fn captureOutputNames(service: *Service) void {
    service.known_output_count = collectOutputNames(&service.known_outputs);
}

fn collectOutputNames(names: *[Config.max_outputs]Config.Text) u8 {
    var count: u8 = 0;
    var it = server.om.outputs.iterator(.forward);
    while (it.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        if (count == names.len) break;
        names[count] = .{};
        if (names[count].set(std.mem.span(wlr_output.name))) count += 1;
    }
    return count;
}

fn containsName(names: []const Config.Text, wanted: []const u8) bool {
    for (names) |*name| if (std.mem.eql(u8, name.slice(), wanted)) return true;
    return false;
}

fn outputFingerprint() u64 {
    var hash = std.hash.Wyhash.init(0);
    var it = server.om.outputs.iterator(.forward);
    while (it.next()) |output| {
        const wlr_output = output.wlr_output orelse continue;
        hash.update(std.mem.span(wlr_output.name));
        const state = output.scheduled;
        hash.update(state.mirror_of.slice());
        hash.update(output.mirror.status(output));
        const enabled: u8 = if (state.state == .enabled) 1 else 0;
        hash.update(std.mem.asBytes(&enabled));
        hash.update(std.mem.asBytes(&state.x));
        hash.update(std.mem.asBytes(&state.y));
        hash.update(std.mem.asBytes(&state.scale));
        const transform: c_int = @backingInt(state.transform);
        hash.update(std.mem.asBytes(&transform));
        hash.update(std.mem.asBytes(&state.adaptive_sync));
        hash.update(std.mem.asBytes(&state.fullscreen_only_adaptive_sync));
        hash.update(std.mem.asBytes(&state.tearing));
        hash.update(std.mem.asBytes(&state.vrr_cursor_hz));
        const effective_tearing = output.tearingTarget(state);
        hash.update(std.mem.asBytes(&effective_tearing));
        hash.update(std.mem.asBytes(&output.tearing_active));
        const effective_vrr = output.adaptiveSyncTarget(state);
        const actual_vrr = output.actualAdaptiveSync();
        hash.update(std.mem.asBytes(&effective_vrr));
        hash.update(std.mem.asBytes(&actual_vrr));
        if (output.adaptiveSyncError()) |reason| hash.update(reason);
        hash.update(std.mem.asBytes(&state.hdr_enabled));
        const hdr_level: u16 = @backingInt(state.hdr_level);
        hash.update(std.mem.asBytes(&hdr_level));
        hash.update(std.mem.asBytes(&state.sdr_white_level));
        hash.update(std.mem.asBytes(&state.auto_hdr));
        hash.update(std.mem.asBytes(&state.auto_hdr_boost));
        hash.update(std.mem.asBytes(&state.color_filter));
        hash.update(std.mem.asBytes(&state.color_filter_strength));
        switch (state.mode) {
            .standard => |mode| {
                hash.update(std.mem.asBytes(&mode.width));
                hash.update(std.mem.asBytes(&mode.height));
                hash.update(std.mem.asBytes(&mode.refresh));
            },
            .custom => |mode| {
                hash.update(std.mem.asBytes(&mode.width));
                hash.update(std.mem.asBytes(&mode.height));
                hash.update(std.mem.asBytes(&mode.refresh));
            },
            .none => {},
        }
    }
    return hash.final();
}

fn closeClient(_: *Service, client: *Client) void {
    if (client.source) |source| source.remove();
    client.source = null;
    if (client.fd >= 0) _ = linux.close(client.fd);
    client.fd = -1;
    client.input_len = 0;
    client.subscribed = false;
}

fn sameUid(fd: i32) bool {
    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len);
    return linux.errno(rc) != .SUCCESS or cred.uid == linux.getuid();
}

fn loadWmConfig() Config.Snapshot {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = wmPath(&buffer) orelse return .{};
    return loadPath(path);
}

fn loadOutputsConfig() Config.Snapshot {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = outputsPath(&buffer) orelse return .{};
    return loadPath(path);
}

fn loadPath(path: []const u8) Config.Snapshot {
    const io = std.Io.Threaded.global_single_threaded.io();
    const source = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, util.gpa, .limited(max_config_bytes)) catch return .{};
    defer util.gpa.free(source);
    return Config.parse(source);
}

fn configFingerprint(wm_config: bool) u64 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = (if (wm_config) wmPath(&buffer) else outputsPath(&buffer)) orelse return 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    const source = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, util.gpa, .limited(max_config_bytes)) catch return 0;
    defer util.gpa.free(source);
    return std.hash.Wyhash.hash(0, source);
}

fn wmPath(buffer: []u8) ?[]const u8 {
    if (getenv("AQUEOUS_CONFIG")) |path| return std.fmt.bufPrint(buffer, "{s}", .{path}) catch null;
    if (getenv("XDG_CONFIG_HOME")) |xdg| {
        const candidate = std.fmt.bufPrint(buffer, "{s}/" ++ instance.name ++ "/wm.toml", .{xdg}) catch return null;
        if (pathExists(candidate)) return candidate;
    }
    if (getenv("HOME")) |home| {
        const candidate = std.fmt.bufPrint(buffer, "{s}/.config/" ++ instance.name ++ "/wm.toml", .{home}) catch return null;
        if (pathExists(candidate)) return candidate;
    }
    return if (pathExists("/etc/xdg/" ++ instance.name ++ "/wm.toml")) std.fmt.bufPrint(buffer, "/etc/xdg/" ++ instance.name ++ "/wm.toml", .{}) catch null else null;
}

fn outputsPath(buffer: []u8) ?[]const u8 {
    if (outputsOverride(buffer)) |path| return path;
    // Preserve the historical XDG/HOME resolution exactly when no explicit
    // override is present. This keeps legacy profile-only files behaviorally
    // inert and avoids discovering a different pre-existing file by accident.
    if (getenv("XDG_CONFIG_HOME")) |xdg| return std.fmt.bufPrint(buffer, "{s}/" ++ instance.name ++ "/outputs.toml", .{xdg}) catch null;
    if (getenv("HOME")) |home| return std.fmt.bufPrint(buffer, "{s}/.config/" ++ instance.name ++ "/outputs.toml", .{home}) catch null;
    if (pathExists("/etc/xdg/" ++ instance.name ++ "/outputs.toml")) return std.fmt.bufPrint(buffer, "/etc/xdg/" ++ instance.name ++ "/outputs.toml", .{}) catch null;
    return null;
}

fn outputsWritePath(buffer: []u8) ?[]const u8 {
    if (outputsOverride(buffer)) |path| return path;
    if (getenv("XDG_CONFIG_HOME")) |xdg| return std.fmt.bufPrint(buffer, "{s}/" ++ instance.name ++ "/outputs.toml", .{xdg}) catch null;
    if (getenv("HOME")) |home| return std.fmt.bufPrint(buffer, "{s}/.config/" ++ instance.name ++ "/outputs.toml", .{home}) catch null;
    return null;
}

fn outputsOverride(buffer: []u8) ?[]const u8 {
    const path = getenv("AQUEOUS_OUTPUTS") orelse return null;
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = getenv("HOME") orelse return null;
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ home, path[2..] }) catch null;
    }
    return std.fmt.bufPrint(buffer, "{s}", .{path}) catch null;
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |value| std.mem.span(value) else null;
}

fn pathExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const actual = value orelse return null;
    return if (actual == .string) actual.string else null;
}

fn jsonBool(value: ?std.json.Value) ?bool {
    const actual = value orelse return null;
    return if (actual == .bool) actual.bool else null;
}

fn jsonHdrLevelChoice(value: std.json.Value) ?Config.HdrLevelChoice {
    return switch (value) {
        .string => |text| Config.parseHdrLevelChoice(text),
        .integer => |v| intToHdrLevelChoice(v),
        .float => |v| if (std.math.isFinite(v) and @floor(v) == v and v >= 0 and v <= 10000) intToHdrLevelChoice(@intFromFloat(v)) else null,
        else => null,
    };
}

fn intToHdrLevelChoice(value: i64) ?Config.HdrLevelChoice {
    if (value == 100) return .l100;
    if (value == 400) return .l400;
    if (value == 600) return .l600;
    if (value == 1000) return .l1000;
    return null;
}

fn jsonNumber(value: ?std.json.Value) ?f64 {
    const actual = value orelse return null;
    return switch (actual) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => null,
    };
}

fn jsonInt(value: std.json.Value) ?i32 {
    return switch (value) {
        .integer => |v| std.math.cast(i32, v),
        .float => |v| if (std.math.isFinite(v) and @floor(v) == v and v >= std.math.minInt(i32) and v <= std.math.maxInt(i32)) @intFromFloat(v) else null,
        else => null,
    };
}

fn configTransformName(value: Config.Transform) []const u8 {
    return switch (value) {
        .normal => "normal",
        .rotate_90 => "90",
        .rotate_180 => "180",
        .rotate_270 => "270",
        .flipped => "flipped",
        .flipped_90 => "flipped-90",
        .flipped_180 => "flipped-180",
        .flipped_270 => "flipped-270",
    };
}

pub fn identityHash(output: *const @import("wlroots").Output, buffer: *[71]u8) ?[]const u8 {
    if (output.make == null and output.model == null and output.serial == null) return null;
    var identity: [768]u8 = undefined;
    const source = std.fmt.bufPrint(&identity, "{s}|{s}|{s}", .{ if (output.make) |v| std.mem.span(v) else "", if (output.model) |v| std.mem.span(v) else "", if (output.serial) |v| std.mem.span(v) else "" }) catch return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.bufPrint(buffer, "sha256:{s}", .{hex}) catch null;
}
