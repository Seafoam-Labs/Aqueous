// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const layout = @import("layout.zig");
const scaling = @import("scaling");
const color_filter = @import("../../color_filter.zig");

pub const max_mappings = 32;

pub const ScreenReaderPolicy = @import("../../a11y/types.zig").ScreenReaderPolicy;

/// DRM hardware color-pipeline policy. Physical color acceptance has passed:
/// `auto` (the default) and `on` enable the base implementation on AMD and
/// NVIDIA; only `off` disables it. Renderer composition remains the fallback
/// whenever a recipe cannot be expressed or a commit is rejected.
pub const DrmColorPipeline = enum { auto, on, off };

/// Who draws server-side decorations. `compositor` keeps the built-in
/// border-only SSD rendering; `shell` hands decoration drawing to a connected
/// shell client (Pearl) through aqueous_shell_manager_v1.get_window_decoration.
pub const DecorationRenderer = enum { compositor, shell };

/// Axis along which a workspace-swap slide animation travels. `horizontal`
/// slides left and right; `vertical` slides up and down.
pub const WorkspaceTransitionAxis = enum {
    horizontal,
    vertical,

    pub const SlideVector = struct { x: i32, y: i32 };

    pub fn slideVector(axis: WorkspaceTransitionAxis, direction: i32, width: i32, height: i32) SlideVector {
        return switch (axis) {
            .horizontal => .{ .x = direction * width, .y = 0 },
            .vertical => .{ .x = 0, .y = direction * height },
        };
    }
};

/// What directional focus does when no window neighbor exists in the given
/// direction. `workspace` continues horizontal focus into the neighboring
/// workspace (wrapping between the last and the first); `stop` keeps focus
/// put; `cycle` wraps within the workspace in the scrolling layout (columns
/// horizontally, column members vertically) and stops in other layouts;
/// `output` crosses into the physically adjacent output in that direction,
/// staying on its active workspace, and stops at the physical edge.
pub const FocusAtBoundary = enum { stop, cycle, workspace, output };

pub const Text = struct {
    bytes: [256]u8 = undefined,
    len: u16 = 0,

    pub fn set(text: *Text, value: []const u8) bool {
        if (value.len > text.bytes.len) return false;
        @memcpy(text.bytes[0..value.len], value);
        text.len = @intCast(value.len);
        return true;
    }

    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }

    pub fn empty(text: *const Text) bool {
        return text.len == 0;
    }
};

pub const Struts = struct {
    top: i32 = 0,
    bottom: i32 = 0,
    left: i32 = 0,
    right: i32 = 0,

    pub fn apply(struts: Struts, rect: @import("../layout/types.zig").Rect) @import("../layout/types.zig").Rect {
        return .{
            .x = rect.x + struts.left,
            .y = rect.y + struts.top,
            .width = @max(1, rect.width - struts.left - struts.right),
            .height = @max(1, rect.height - struts.top - struts.bottom),
        };
    }
};

pub const Device = struct {
    accel_profile: enum { unset, adaptive, flat } = .unset,
    accel_speed: ?f64 = null,
    natural_scroll: ?bool = null,
    tap: ?bool = null,
    dwt: ?bool = null,
    left_handed: ?bool = null,
    click_method: enum { unset, clickfinger, button_areas } = .unset,
    scroll_method: enum { unset, two_finger, edge, no_scroll } = .unset,
    middle_emulation: ?bool = null,
    rotation_angle: ?f64 = null,

    /// Fill unset fields from `defaults`, keeping explicit user values. The
    /// null/unset "omitted" representation is preserved so sidecar merging
    /// still only overrides keys a file actually declares.
    pub fn withDefaults(device: Device, defaults: Device) Device {
        var result = device;
        if (result.accel_profile == .unset) result.accel_profile = defaults.accel_profile;
        if (result.accel_speed == null) result.accel_speed = defaults.accel_speed;
        if (result.natural_scroll == null) result.natural_scroll = defaults.natural_scroll;
        if (result.tap == null) result.tap = defaults.tap;
        if (result.dwt == null) result.dwt = defaults.dwt;
        if (result.left_handed == null) result.left_handed = defaults.left_handed;
        if (result.click_method == .unset) result.click_method = defaults.click_method;
        if (result.scroll_method == .unset) result.scroll_method = defaults.scroll_method;
        if (result.middle_emulation == null) result.middle_emulation = defaults.middle_emulation;
        if (result.rotation_angle == null) result.rotation_angle = defaults.rotation_angle;
        return result;
    }
};

/// Built-in touchpad policy for fields the user has not configured, so
/// natural scrolling, tap-to-click and two-finger scrolling work out of the
/// box. Kept separate from `Input.touchpad` (which stays all-unset) because
/// the sidecar merge uses null/unset to mean "key absent from this file".
pub const touchpad_defaults: Device = .{
    .natural_scroll = true,
    .tap = true,
    .dwt = true,
    .click_method = .clickfinger,
    .scroll_method = .two_finger,
};

pub const Input = struct {
    tablets: @import("tablet").Policy = .{},
    focus_follows_mouse: bool = false,
    mouse_follows_focus: bool = false,
    mouse_follows_focus_set: bool = false,
    focus_new_windows: bool = true,
    focus_new_windows_set: bool = false,
    focus_at_boundary: FocusAtBoundary = .workspace,
    focus_at_boundary_set: bool = false,
    /// Focus and visual stacking are independent. This defaults to the current
    /// Aqueous click-to-raise behavior but may be disabled for sloppy focus.
    raise_on_focus: bool = true,
    raise_on_focus_set: bool = false,
    raise_on_focus_delay_ms: u31 = 0,
    raise_on_focus_delay_set: bool = false,
    pointer_acceleration: bool = false,
    pointer_acceleration_factor: f64 = 0,
    /// Keyboard repeat rate in characters per second. Zero disables repeat.
    repeat_rate: u31 = 40,
    repeat_rate_set: bool = false,
    /// Delay before keyboard repeat begins, in milliseconds.
    repeat_delay: u31 = 400,
    repeat_delay_set: bool = false,
    mouse: Device = .{},
    touchpad: Device = .{},
    trackpoint: Device = .{},
    xkb_layout: Text = .{},
    xkb_variant: Text = .{},
    xkb_options: Text = .{},
    num_lock_state: bool = true,
    num_lock_state_set: bool = false,
    /// Shake-to-grow cursor (KDE-style "shake to find"). Growth is additionally
    /// capped per output by hardware cursor plane limits in the cursor renderer.
    cursor_shake_grow: bool = true,
    cursor_shake_grow_set: bool = false,
    cursor_shake_max_scale: f64 = 2.5,
    cursor_shake_max_scale_set: bool = false,
    cursor_shake_sensitivity: f64 = 1.0,
    cursor_shake_sensitivity_set: bool = false,
};

pub const OutputLayout = struct {
    name: Text = .{},
    edid: Text = .{},
    make: Text = .{},
    model: Text = .{},
    serial: Text = .{},
    layout_id: layout.LayoutId = .tile,

    pub fn matches(entry: *const OutputLayout, identity: OutputIdentity) bool {
        if (!entry.edid.empty()) return eqlIgnoreCase(entry.edid.slice(), identity.edid orelse "");
        const has_metadata = !entry.make.empty() or !entry.model.empty() or !entry.serial.empty();
        if (has_metadata) {
            if (!entry.make.empty() and !eqlIgnoreCase(entry.make.slice(), identity.make orelse "")) return false;
            if (!entry.model.empty() and !eqlIgnoreCase(entry.model.slice(), identity.model orelse "")) return false;
            if (!entry.serial.empty() and !eqlIgnoreCase(entry.serial.slice(), identity.serial orelse "")) return false;
            return true;
        }
        return !entry.name.empty() and std.mem.eql(u8, entry.name.slice(), identity.name orelse "");
    }
};

pub const OutputIdentity = struct {
    name: ?[]const u8 = null,
    edid: ?[]const u8 = null,
    make: ?[]const u8 = null,
    model: ?[]const u8 = null,
    serial: ?[]const u8 = null,
};

pub const WorkspaceLayout = struct {
    output: Text = .{},
    number: u32 = 0,
    layout_id: layout.LayoutId = .tile,
};

pub const Snapshot = struct {
    bell: @import("bell.zig").Config = .{},
    struts: Struts = .{},
    input: Input = .{},
    outputs: [max_mappings]OutputLayout = undefined,
    output_count: u8 = 0,
    workspaces: [max_mappings]WorkspaceLayout = undefined,
    workspace_count: u8 = 0,
    layout_path: Text = .{},
    rules_path: Text = .{},
    input_path: Text = .{},
    force_ssd: bool = false,
    fullscreen_hides_bar: bool = true,
    maximize_full_output: bool = false,
    corner_radius: u31 = 15,
    decoration_renderer: DecorationRenderer = .compositor,
    blur_enabled: bool = false,
    blur_radius: i32 = 5,
    blur_passes: i32 = 3,
    blur_noise: f64 = 0,
    blur_contrast: f64 = 1,
    blur_brightness: f64 = 1,
    blur_vibrancy: f64 = 0,
    blur_vibrancy_darkness: f64 = 0,
    blur_max_luminance: f64 = 0,
    opacity_enabled: bool = false,
    opacity: f64 = 0.9,
    opacity_focus_sensitive: bool = false,
    opacity_focused: f64 = 1,
    opacity_unfocused: f64 = 0.9,
    buffer_scale_policy: scaling.BufferScalePolicy = .native,
    scale_filter: scaling.ScaleFilter = .auto,
    workspace_transition_enabled: bool = true,
    workspace_transition_rate: f64 = 0,
    workspace_transition_axis: WorkspaceTransitionAxis = .horizontal,
    /// Startup-only DRM overlay-plane optimization. Selecting wlroots'
    /// libliftoff interface must happen before backend creation.
    overlay_planes: bool = false,
    /// Startup-only DRM color-pipeline capability negotiation. `auto` (the
    /// default) and `on` enable the hardware pipeline; see DrmColorPipeline.
    color_pipeline: DrmColorPipeline = .auto,
    /// Colorblind daltonization filter (live-reloadable). `off` disables it.
    /// The matrix is applied in linear light by the output color transform /
    /// DRM plane pipeline; see color_filter.zig.
    color_filter: color_filter.Mode = .off,
    /// Filter strength 0–1; 1 is full correction, 0 is identity.
    color_filter_strength: f64 = 1,
    /// Screen-reader policy. Disabled by default; `auto` follows the session
    /// accessibility state only when explicitly selected.
    screen_reader: ScreenReaderPolicy = .disabled,
    /// Invert the cursor sprite's own RGB colors while preserving alpha.
    /// Live-reloadable; does not affect the desktop or force software cursors.
    cursor_invert: bool = false,
    /// Startup-only diagnostic flip/fence trace (wlroots AQUEOUS_TRACE_FLIP).
    /// Logs slow page-flips plus color-pipeline and image-description changes.
    trace_flip: bool = false,

    pub fn resolveOutput(snapshot: *const Snapshot, identity: OutputIdentity) ?layout.LayoutId {
        // Name matches have precedence even if a metadata selector appeared first.
        if (identity.name) |name| for (snapshot.outputs[0..snapshot.output_count]) |*entry| {
            if (!entry.name.empty() and std.mem.eql(u8, entry.name.slice(), name)) return entry.layout_id;
        };
        for (snapshot.outputs[0..snapshot.output_count]) |*entry| if (entry.matches(identity)) return entry.layout_id;
        return null;
    }

    pub fn resolveWorkspace(snapshot: *const Snapshot, output_name: ?[]const u8, number: u32) ?layout.LayoutId {
        if (number == 0) return null;
        if (output_name) |name| for (snapshot.workspaces[0..snapshot.workspace_count]) |*entry| {
            if (entry.number == number and !entry.output.empty() and std.mem.eql(u8, entry.output.slice(), name)) return entry.layout_id;
        };
        for (snapshot.workspaces[0..snapshot.workspace_count]) |*entry| {
            if (entry.number == number and entry.output.empty()) return entry.layout_id;
        }
        return null;
    }
};

const Section = union(enum) { none, bell, layout, rules, render, struts, state, decoration, blur, opacity, scaling, workspace_transition, accessibility, input, device: enum { mouse, touchpad, trackpoint }, output, workspace };

pub fn apply(snapshot: *Snapshot, layout_snapshot: *layout.Snapshot, source: []const u8) void {
    const tablet_policy = @import("tablet").parse(source);
    snapshot.input.tablets.overlay(&tablet_policy);
    var section: Section = .none;
    var output: ?OutputLayout = null;
    var workspace: ?WorkspaceLayout = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = cleanLine(raw);
        if (line.len == 0) continue;
        if (line[0] == '[') {
            flushOutput(snapshot, &output);
            flushWorkspace(snapshot, &workspace);
            if (std.mem.eql(u8, line, "[[output]]")) {
                section = .output;
                output = .{};
                continue;
            }
            if (std.mem.eql(u8, line, "[[workspace]]")) {
                section = .workspace;
                workspace = .{};
                continue;
            }
            if (line[line.len - 1] != ']') {
                section = .none;
                continue;
            }
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            section = parseSection(name);
            continue;
        }
        const equal = indexUnquoted(line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equal], " \t");
        const raw_value = std.mem.trim(u8, line[equal + 1 ..], " \t");
        const value = unquote(raw_value);
        switch (section) {
            .bell => if (std.mem.eql(u8, key, "sound_file")) {
                snapshot.bell.applyPathToml(std.mem.trim(u8, line[equal + 1 ..], " \t"));
            } else snapshot.bell.apply(key, value),
            .layout => {
                if (std.mem.eql(u8, key, "path")) _ = snapshot.layout_path.set(value);
                if (std.mem.eql(u8, key, "force_ssd")) snapshot.force_ssd = parseBool(value) orelse snapshot.force_ssd;
            },
            .rules => if (std.mem.eql(u8, key, "path")) {
                _ = snapshot.rules_path.set(value);
            },
            .render => if (std.mem.eql(u8, key, "overlay_planes")) {
                snapshot.overlay_planes = parseBool(value) orelse snapshot.overlay_planes;
            } else if (std.mem.eql(u8, key, "color_pipeline")) {
                snapshot.color_pipeline = std.meta.stringToEnum(DrmColorPipeline, value) orelse snapshot.color_pipeline;
            } else if (std.mem.eql(u8, key, "trace_flip")) {
                snapshot.trace_flip = parseBool(value) orelse snapshot.trace_flip;
            },
            .struts => applyStrut(&snapshot.struts, key, value),
            .state => {
                if (std.mem.eql(u8, key, "fullscreen_hides_bar")) snapshot.fullscreen_hides_bar = parseBool(value) orelse snapshot.fullscreen_hides_bar;
                if (std.mem.eql(u8, key, "maximize_full_output")) snapshot.maximize_full_output = parseBool(value) orelse snapshot.maximize_full_output;
            },
            .decoration => {
                if (std.mem.eql(u8, key, "corner_radius")) {
                    // Parse the raw value so quoted strings are not accepted as integers.
                    const radius = parseNonNegative(std.mem.trim(u8, line[equal + 1 ..], " \t")) orelse continue;
                    if (radius <= 128) snapshot.corner_radius = @intCast(radius);
                }
                if (std.mem.eql(u8, key, "renderer")) snapshot.decoration_renderer = std.meta.stringToEnum(DecorationRenderer, value) orelse snapshot.decoration_renderer;
            },
            .blur => {
                if (std.mem.eql(u8, key, "enabled")) snapshot.blur_enabled = parseBool(value) orelse snapshot.blur_enabled;
                if (std.mem.eql(u8, key, "radius")) snapshot.blur_radius = parseNonNegative(value) orelse snapshot.blur_radius;
                if (std.mem.eql(u8, key, "passes")) snapshot.blur_passes = parseNonNegative(value) orelse snapshot.blur_passes;
                if (std.mem.eql(u8, key, "noise")) snapshot.blur_noise = parseUnit(value) orelse snapshot.blur_noise;
                if (std.mem.eql(u8, key, "contrast")) snapshot.blur_contrast = parseRange(value, 0, 2) orelse snapshot.blur_contrast;
                if (std.mem.eql(u8, key, "brightness")) snapshot.blur_brightness = parseRange(value, 0, 2) orelse snapshot.blur_brightness;
                if (std.mem.eql(u8, key, "vibrancy")) snapshot.blur_vibrancy = parseUnit(value) orelse snapshot.blur_vibrancy;
                if (std.mem.eql(u8, key, "vibrancy_darkness")) snapshot.blur_vibrancy_darkness = parseUnit(value) orelse snapshot.blur_vibrancy_darkness;
                if (std.mem.eql(u8, key, "max_luminance")) snapshot.blur_max_luminance = parseRange(value, 0, 10000) orelse snapshot.blur_max_luminance;
            },
            .opacity => applyOpacity(snapshot, key, value),
            .scaling => {
                if (std.mem.eql(u8, key, "buffer_policy")) {
                    snapshot.buffer_scale_policy = scaling.BufferScalePolicy.parse(value) orelse snapshot.buffer_scale_policy;
                } else if (std.mem.eql(u8, key, "scale_filter")) {
                    snapshot.scale_filter = scaling.ScaleFilter.parse(value) orelse snapshot.scale_filter;
                }
            },
            .workspace_transition => {
                if (std.mem.eql(u8, key, "enabled")) snapshot.workspace_transition_enabled = parseBool(value) orelse snapshot.workspace_transition_enabled;
                if (std.mem.eql(u8, key, "rate")) snapshot.workspace_transition_rate = parseNonNegativeFloat(value) orelse snapshot.workspace_transition_rate;
                if (std.mem.eql(u8, key, "axis")) snapshot.workspace_transition_axis = std.meta.stringToEnum(WorkspaceTransitionAxis, value) orelse snapshot.workspace_transition_axis;
            },
            .accessibility => {
                if (std.mem.eql(u8, key, "color_filter")) {
                    snapshot.color_filter = color_filter.Mode.parse(value) orelse snapshot.color_filter;
                } else if (std.mem.eql(u8, key, "color_filter_strength")) {
                    snapshot.color_filter_strength = parseUnit(value) orelse snapshot.color_filter_strength;
                } else if (std.mem.eql(u8, key, "screen_reader")) {
                    snapshot.screen_reader = std.meta.stringToEnum(ScreenReaderPolicy, value) orelse snapshot.screen_reader;
                } else if (std.mem.eql(u8, key, "cursor_invert")) {
                    snapshot.cursor_invert = parseBool(value) orelse snapshot.cursor_invert;
                }
            },
            .input => {
                if (std.mem.eql(u8, key, "path")) _ = snapshot.input_path.set(value) else applyInput(&snapshot.input, key, value);
            },
            .device => |kind| applyDevice(switch (kind) {
                .mouse => &snapshot.input.mouse,
                .touchpad => &snapshot.input.touchpad,
                .trackpoint => &snapshot.input.trackpoint,
            }, key, value, raw_value),
            .output => if (output) |*entry| applyOutput(entry, key, value),
            .workspace => if (workspace) |*entry| applyWorkspace(entry, key, value),
            .none => {},
        }
    }
    flushOutput(snapshot, &output);
    flushWorkspace(snapshot, &workspace);
    // The layout parser owns common and per-layout options.
    layout.apply(layout_snapshot, source);
}

fn parseSection(name: []const u8) Section {
    if (std.mem.eql(u8, name, "bell")) return .bell;
    if (std.mem.eql(u8, name, "layout")) return .layout;
    if (std.mem.eql(u8, name, "rules")) return .rules;
    if (std.mem.eql(u8, name, "render")) return .render;
    if (std.mem.eql(u8, name, "struts")) return .struts;
    if (std.mem.eql(u8, name, "state")) return .state;
    if (std.mem.eql(u8, name, "decoration")) return .decoration;
    if (std.mem.eql(u8, name, "blur")) return .blur;
    if (std.mem.eql(u8, name, "opacity")) return .opacity;
    if (std.mem.eql(u8, name, "scaling")) return .scaling;
    if (std.mem.eql(u8, name, "workspace_transition")) return .workspace_transition;
    if (std.mem.eql(u8, name, "accessibility")) return .accessibility;
    if (std.mem.eql(u8, name, "input")) return .input;
    if (std.mem.eql(u8, name, "input.mouse")) return .{ .device = .mouse };
    if (std.mem.eql(u8, name, "input.touchpad")) return .{ .device = .touchpad };
    if (std.mem.eql(u8, name, "input.trackpoint")) return .{ .device = .trackpoint };
    return .none;
}

fn applyStrut(struts: *Struts, key: []const u8, value: []const u8) void {
    const parsed = parseNonNegative(value) orelse return;
    if (std.mem.eql(u8, key, "top")) struts.top = parsed;
    if (std.mem.eql(u8, key, "bottom")) struts.bottom = parsed;
    if (std.mem.eql(u8, key, "left")) struts.left = parsed;
    if (std.mem.eql(u8, key, "right")) struts.right = parsed;
}

fn applyOpacity(snapshot: *Snapshot, key: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, key, "enabled")) snapshot.opacity_enabled = parseBool(value) orelse snapshot.opacity_enabled;
    if (std.mem.eql(u8, key, "focus_sensitive")) snapshot.opacity_focus_sensitive = parseBool(value) orelse snapshot.opacity_focus_sensitive;
    if (std.mem.eql(u8, key, "value")) snapshot.opacity = parseUnit(value) orelse snapshot.opacity;
    if (std.mem.eql(u8, key, "focused")) snapshot.opacity_focused = parseUnit(value) orelse snapshot.opacity_focused;
    if (std.mem.eql(u8, key, "unfocused")) snapshot.opacity_unfocused = parseUnit(value) orelse snapshot.opacity_unfocused;
}

fn applyInput(input: *Input, key: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, key, "focus_follows_mouse")) input.focus_follows_mouse = parseBool(value) orelse input.focus_follows_mouse;
    if (std.mem.eql(u8, key, "mouse_follows_focus")) if (parseBool(value)) |parsed| {
        input.mouse_follows_focus = parsed;
        input.mouse_follows_focus_set = true;
    };
    if (std.mem.eql(u8, key, "focus_new_windows")) if (parseBool(value)) |parsed| {
        input.focus_new_windows = parsed;
        input.focus_new_windows_set = true;
    };
    if (std.mem.eql(u8, key, "focus_at_boundary")) if (std.meta.stringToEnum(FocusAtBoundary, value)) |parsed| {
        input.focus_at_boundary = parsed;
        input.focus_at_boundary_set = true;
    };
    if (std.mem.eql(u8, key, "focus_crosses_workspaces")) std.log.scoped(.aqueous).warn(
        "ignoring removed input key focus_crosses_workspaces; use focus_at_boundary = \"stop\", \"cycle\", \"workspace\" or \"output\"",
        .{},
    );
    if (std.mem.eql(u8, key, "raise_on_focus")) if (parseBool(value)) |parsed| {
        input.raise_on_focus = parsed;
        input.raise_on_focus_set = true;
    };
    if (std.mem.eql(u8, key, "raise_on_focus_delay_ms")) if (parseU31(value)) |parsed| {
        input.raise_on_focus_delay_ms = parsed;
        input.raise_on_focus_delay_set = true;
    };
    if (std.mem.eql(u8, key, "pointer_acceleration")) input.pointer_acceleration = parseBool(value) orelse input.pointer_acceleration;
    if (std.mem.eql(u8, key, "pointer_acceleration_factor")) input.pointer_acceleration_factor = parseSpeed(value) orelse input.pointer_acceleration_factor;
    if (std.mem.eql(u8, key, "repeat_rate") or std.mem.eql(u8, key, "repeat-rate")) if (parseU31(value)) |parsed| {
        input.repeat_rate = parsed;
        input.repeat_rate_set = true;
    };
    if (std.mem.eql(u8, key, "repeat_delay") or std.mem.eql(u8, key, "repeat-delay")) if (parseU31(value)) |parsed| {
        input.repeat_delay = parsed;
        input.repeat_delay_set = true;
    };
    if (std.mem.eql(u8, key, "num_lock_state")) if (parseBool(value)) |parsed| {
        input.num_lock_state = parsed;
        input.num_lock_state_set = true;
    };
    if (std.mem.eql(u8, key, "cursor_shake_grow")) if (parseBool(value)) |parsed| {
        input.cursor_shake_grow = parsed;
        input.cursor_shake_grow_set = true;
    };
    if (std.mem.eql(u8, key, "cursor_shake_max_scale")) if (parseRange(value, 1, 5)) |parsed| {
        input.cursor_shake_max_scale = parsed;
        input.cursor_shake_max_scale_set = true;
    };
    if (std.mem.eql(u8, key, "cursor_shake_sensitivity")) if (parseRange(value, 0.25, 4)) |parsed| {
        input.cursor_shake_sensitivity = parsed;
        input.cursor_shake_sensitivity_set = true;
    };
    if (std.mem.eql(u8, key, "xkb_layout")) _ = input.xkb_layout.set(value);
    if (std.mem.eql(u8, key, "xkb_variant")) _ = input.xkb_variant.set(value);
    if (std.mem.eql(u8, key, "xkb_options")) _ = input.xkb_options.set(value);
}

fn applyDevice(device: *Device, raw_key: []const u8, value: []const u8, raw_value: []const u8) void {
    var key_buf: [64]u8 = undefined;
    if (raw_key.len > key_buf.len) return;
    for (raw_key, 0..) |char, i| key_buf[i] = if (char == '-') '_' else char;
    const key = key_buf[0..raw_key.len];
    if (std.mem.eql(u8, key, "accel_profile")) {
        if (std.mem.eql(u8, value, "flat")) device.accel_profile = .flat;
        if (std.mem.eql(u8, value, "adaptive")) device.accel_profile = .adaptive;
    }
    if (std.mem.eql(u8, key, "accel_speed")) device.accel_speed = parseSpeed(value) orelse device.accel_speed;
    if (std.mem.eql(u8, key, "rotation_angle")) device.rotation_angle = parseRotationAngle(raw_value) orelse device.rotation_angle;
    if (std.mem.eql(u8, key, "natural_scroll")) device.natural_scroll = parseBool(value) orelse device.natural_scroll;
    if (std.mem.eql(u8, key, "tap")) device.tap = parseBool(value) orelse device.tap;
    if (std.mem.eql(u8, key, "dwt")) device.dwt = parseBool(value) orelse device.dwt;
    if (std.mem.eql(u8, key, "left_handed")) device.left_handed = parseBool(value) orelse device.left_handed;
    if (std.mem.eql(u8, key, "middle_emulation")) device.middle_emulation = parseBool(value) orelse device.middle_emulation;
    if (std.mem.eql(u8, key, "click_method")) {
        if (std.mem.eql(u8, value, "clickfinger")) device.click_method = .clickfinger;
        if (std.mem.eql(u8, value, "button-areas") or std.mem.eql(u8, value, "button_areas")) device.click_method = .button_areas;
    }
    if (std.mem.eql(u8, key, "scroll_method")) {
        if (std.mem.eql(u8, value, "two-finger") or std.mem.eql(u8, value, "two_finger")) device.scroll_method = .two_finger;
        if (std.mem.eql(u8, value, "edge")) device.scroll_method = .edge;
        if (std.mem.eql(u8, value, "no-scroll") or std.mem.eql(u8, value, "no_scroll")) device.scroll_method = .no_scroll;
    }
}

fn applyOutput(output: *OutputLayout, key: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, key, "name")) _ = output.name.set(value);
    if (std.mem.eql(u8, key, "edid")) _ = output.edid.set(value);
    if (std.mem.eql(u8, key, "make")) _ = output.make.set(value);
    if (std.mem.eql(u8, key, "model")) _ = output.model.set(value);
    if (std.mem.eql(u8, key, "serial")) _ = output.serial.set(value);
    if (std.mem.eql(u8, key, "layout")) output.layout_id = parseLayout(value) orelse output.layout_id;
}

fn applyWorkspace(workspace: *WorkspaceLayout, key: []const u8, value: []const u8) void {
    if (std.mem.eql(u8, key, "output")) _ = workspace.output.set(value);
    if (std.mem.eql(u8, key, "workspace")) workspace.number = std.fmt.parseInt(u32, value, 10) catch workspace.number;
    if (std.mem.eql(u8, key, "layout")) workspace.layout_id = parseLayout(value) orelse workspace.layout_id;
}

fn flushOutput(snapshot: *Snapshot, pending: *?OutputLayout) void {
    const entry = pending.* orelse return;
    pending.* = null;
    if (snapshot.output_count == max_mappings) return;
    if (entry.name.empty() and entry.edid.empty() and entry.make.empty() and entry.model.empty() and entry.serial.empty()) return;
    snapshot.outputs[snapshot.output_count] = entry;
    snapshot.output_count += 1;
}

fn flushWorkspace(snapshot: *Snapshot, pending: *?WorkspaceLayout) void {
    const entry = pending.* orelse return;
    pending.* = null;
    if (snapshot.workspace_count == max_mappings or entry.number == 0) return;
    snapshot.workspaces[snapshot.workspace_count] = entry;
    snapshot.workspace_count += 1;
}

pub fn cleanLine(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    const comment = indexUnquoted(trimmed, '#') orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..comment], " \t\r");
}

pub fn indexUnquoted(value: []const u8, needle: u8) ?usize {
    var quote: ?u8 = null;
    var escaped = false;
    for (value, 0..) |char, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (char == '\\' and quote == '"') {
            escaped = true;
            continue;
        }
        if (quote) |q| {
            if (char == q) quote = null;
            continue;
        }
        if (char == '"' or char == '\'') {
            quote = char;
            continue;
        }
        if (char == needle) return i;
    }
    return null;
}

pub fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) return value[1 .. value.len - 1];
    return value;
}

fn parseLayout(value: []const u8) ?layout.LayoutId {
    if (std.mem.eql(u8, value, "tile")) return .tile;
    if (std.mem.eql(u8, value, "monocle")) return .monocle;
    if (std.mem.eql(u8, value, "grid")) return .grid;
    if (std.mem.eql(u8, value, "rows")) return .rows;
    if (std.mem.eql(u8, value, "dwindle")) return .dwindle;
    if (std.mem.eql(u8, value, "reverse-dwindle") or std.mem.eql(u8, value, "reverse_dwindle")) return .reverse_dwindle;
    if (std.mem.eql(u8, value, "scrolling")) return .scrolling;
    if (std.mem.eql(u8, value, "float") or std.mem.eql(u8, value, "floating") or std.mem.eql(u8, value, "stack") or std.mem.eql(u8, value, "stacking")) return .floating;
    if (std.mem.eql(u8, value, "game-mode") or std.mem.eql(u8, value, "game_mode")) return .game_mode;
    if (std.mem.eql(u8, value, "composable")) return .composable;
    return null;
}

fn parseBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}
fn parseNonNegative(value: []const u8) ?i32 {
    const result = std.fmt.parseInt(i32, value, 10) catch return null;
    return if (result >= 0) result else null;
}
fn parseNonNegativeFloat(value: []const u8) ?f64 {
    const result = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(result) and result >= 0) result else null;
}
fn parseU31(value: []const u8) ?u31 {
    return std.fmt.parseInt(u31, value, 10) catch null;
}
fn parseUnit(value: []const u8) ?f64 {
    return parseRange(value, 0, 1);
}
fn parseRange(value: []const u8, minimum: f64, maximum: f64) ?f64 {
    const result = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(result) and result >= minimum and result <= maximum) result else null;
}
fn parseSpeed(value: []const u8) ?f64 {
    const result = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(result) and result >= -1 and result <= 1) result else null;
}
fn parseRotationAngle(value: []const u8) ?f64 {
    const angle = std.fmt.parseFloat(f64, value) catch return null;
    if (!std.math.isFinite(angle) or angle < 0 or angle >= 360) return null;
    return angle;
}
fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

test "render config parses overlay planes and defaults off" {
    var snapshot: Snapshot = .{};
    try std.testing.expect(!snapshot.overlay_planes);

    var layout_snapshot: layout.Snapshot = .{};
    apply(&snapshot, &layout_snapshot,
        \\[render]
        \\overlay_planes = true
    );
    try std.testing.expect(snapshot.overlay_planes);

    apply(&snapshot, &layout_snapshot,
        \\[render]
        \\overlay_planes = invalid
    );
    try std.testing.expect(snapshot.overlay_planes);
}

test "render color pipeline defaults auto and ignores invalid overrides" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(DrmColorPipeline.auto, snapshot.color_pipeline);
    apply(&snapshot, &layout_snapshot, "[render]\ncolor_pipeline = \"off\"");
    try std.testing.expectEqual(DrmColorPipeline.off, snapshot.color_pipeline);
    apply(&snapshot, &layout_snapshot, "[render]\ncolor_pipeline = \"invalid\"\noverlay_planes = true");
    try std.testing.expectEqual(DrmColorPipeline.off, snapshot.color_pipeline);
    try std.testing.expect(snapshot.overlay_planes);
    apply(&snapshot, &layout_snapshot, "[render]\ncolor_pipeline = \"auto\"");
    try std.testing.expectEqual(DrmColorPipeline.auto, snapshot.color_pipeline);
    // auto and on both enable the hardware pipeline now that physical
    // acceptance has passed; only off keeps it disabled.
    apply(&snapshot, &layout_snapshot, "[render]\ncolor_pipeline = \"on\"");
    try std.testing.expectEqual(DrmColorPipeline.on, snapshot.color_pipeline);
    apply(&snapshot, &layout_snapshot, "[render]\ncolor_pipeline = \"ON\"");
    try std.testing.expectEqual(DrmColorPipeline.on, snapshot.color_pipeline);
}

test "accessibility color filter parses modes and clamps strength" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(color_filter.Mode.off, snapshot.color_filter);
    try std.testing.expectEqual(@as(f64, 1), snapshot.color_filter_strength);
    apply(&snapshot, &layout_snapshot,
        \\[accessibility]
        \\color_filter = "deuteranopia"
        \\color_filter_strength = 0.5
    );
    try std.testing.expectEqual(color_filter.Mode.deuteranopia, snapshot.color_filter);
    try std.testing.expectEqual(@as(f64, 0.5), snapshot.color_filter_strength);
    // Unknown modes and out-of-range strength preserve the prior values.
    apply(&snapshot, &layout_snapshot,
        \\[accessibility]
        \\color_filter = "achromatopsia"
        \\color_filter_strength = 1.5
    );
    try std.testing.expectEqual(color_filter.Mode.deuteranopia, snapshot.color_filter);
    try std.testing.expectEqual(@as(f64, 0.5), snapshot.color_filter_strength);
    apply(&snapshot, &layout_snapshot, "[accessibility]\ncolor_filter = \"off\"");
    try std.testing.expectEqual(color_filter.Mode.off, snapshot.color_filter);
}

test "accessibility screen reader policy parses and preserves invalid values" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(ScreenReaderPolicy.disabled, snapshot.screen_reader);
    apply(&snapshot, &layout_snapshot, "[accessibility]\nscreen_reader = \"auto\"");
    try std.testing.expectEqual(ScreenReaderPolicy.auto, snapshot.screen_reader);
    apply(&snapshot, &layout_snapshot, "[accessibility]\nscreen_reader = \"enabled\"");
    try std.testing.expectEqual(ScreenReaderPolicy.enabled, snapshot.screen_reader);
    apply(&snapshot, &layout_snapshot, "[accessibility]\nscreen_reader = \"invalid\"");
    try std.testing.expectEqual(ScreenReaderPolicy.enabled, snapshot.screen_reader);
    apply(&snapshot, &layout_snapshot, "[accessibility]\nscreen_reader = \"disabled\"");
    try std.testing.expectEqual(ScreenReaderPolicy.disabled, snapshot.screen_reader);
}

test "accessibility cursor inversion parses and preserves invalid values" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expect(!snapshot.cursor_invert);
    apply(&snapshot, &layout_snapshot, "[accessibility]\ncursor_invert = true");
    try std.testing.expect(snapshot.cursor_invert);
    apply(&snapshot, &layout_snapshot, "[accessibility]\ncursor_invert = false");
    try std.testing.expect(!snapshot.cursor_invert);
    apply(&snapshot, &layout_snapshot, "[accessibility]\ncursor_invert = true");
    apply(&snapshot, &layout_snapshot, "[accessibility]\ncursor_invert = invalid");
    try std.testing.expect(snapshot.cursor_invert);
}

test "render trace_flip defaults off and parses bool overrides" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(false, snapshot.trace_flip);
    apply(&snapshot, &layout_snapshot, "[render]\ntrace_flip = true");
    try std.testing.expectEqual(true, snapshot.trace_flip);
    apply(&snapshot, &layout_snapshot, "[render]\ntrace_flip = false");
    try std.testing.expectEqual(false, snapshot.trace_flip);
    apply(&snapshot, &layout_snapshot, "[render]\ntrace_flip = \"invalid\"");
    try std.testing.expectEqual(false, snapshot.trace_flip);
}

test "Num Lock parsing records only valid explicit values" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    apply(&snapshot, &layout_snapshot, "[input]\nnum_lock_state = invalid");
    try std.testing.expect(snapshot.input.num_lock_state);
    try std.testing.expect(!snapshot.input.num_lock_state_set);
    apply(&snapshot, &layout_snapshot, "[input]\nnum_lock_state = true");
    try std.testing.expect(snapshot.input.num_lock_state);
    try std.testing.expect(snapshot.input.num_lock_state_set);
    apply(&snapshot, &layout_snapshot, "[input]\nnum_lock_state = invalid");
    try std.testing.expect(snapshot.input.num_lock_state);
    apply(&snapshot, &layout_snapshot, "[input]\nnum_lock_state = false");
    try std.testing.expect(!snapshot.input.num_lock_state);
    try std.testing.expect(snapshot.input.num_lock_state_set);
}

test "touchpad defaults fill unset policy without overriding explicit values" {
    const effective = (Device{}).withDefaults(touchpad_defaults);
    try std.testing.expectEqual(@as(?bool, true), effective.natural_scroll);
    try std.testing.expectEqual(@as(?bool, true), effective.tap);
    try std.testing.expectEqual(@as(?bool, true), effective.dwt);
    try std.testing.expectEqual(@as(?bool, null), effective.left_handed);
    try std.testing.expectEqual(@as(?f64, null), effective.accel_speed);
    try std.testing.expectEqual(@as(?f64, null), effective.rotation_angle);
    try std.testing.expect(effective.click_method == .clickfinger);
    try std.testing.expect(effective.scroll_method == .two_finger);

    const explicit: Device = .{
        .rotation_angle = 45.5,
        .natural_scroll = false,
        .tap = false,
        .dwt = false,
        .click_method = .button_areas,
        .scroll_method = .edge,
    };
    const kept = explicit.withDefaults(touchpad_defaults);
    try std.testing.expectEqual(@as(?f64, 45.5), kept.rotation_angle);
    try std.testing.expectEqual(@as(?bool, false), kept.natural_scroll);
    try std.testing.expectEqual(@as(?bool, false), kept.tap);
    try std.testing.expectEqual(@as(?bool, false), kept.dwt);
    try std.testing.expect(kept.click_method == .button_areas);
    try std.testing.expect(kept.scroll_method == .edge);
}

test "device rotation angles accept finite fractional values and reject invalid overrides" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    apply(&snapshot, &layout_snapshot,
        \\[input.mouse]
        \\rotation_angle = 90.9
        \\[input.touchpad]
        \\rotation-angle = 180.0
    );
    try std.testing.expectEqual(@as(?f64, 90.9), snapshot.input.mouse.rotation_angle);
    try std.testing.expectEqual(@as(?f64, 180.0), snapshot.input.touchpad.rotation_angle);

    const invalid_sources = [_][]const u8{
        "[input.mouse]\nrotation_angle = -1",
        "[input.mouse]\nrotation_angle = -0.5",
        "[input.mouse]\nrotation_angle = 360",
        "[input.mouse]\nrotation_angle = 360.0",
        "[input.mouse]\nrotation_angle = 360.5",
        "[input.mouse]\nrotation_angle = nan",
        "[input.mouse]\nrotation_angle = inf",
        "[input.mouse]\nrotation_angle = -inf",
        "[input.mouse]\nrotation_angle = invalid",
        "[input.mouse]\nrotation_angle = \"90\"",
        "[input.mouse]\nrotation_angle = '90'",
    };
    for (invalid_sources) |source| {
        apply(&snapshot, &layout_snapshot, source);
        try std.testing.expectEqual(@as(?f64, 90.9), snapshot.input.mouse.rotation_angle);
    }

    apply(&snapshot, &layout_snapshot, "[input.mouse]\nrotation_angle = 0");
    try std.testing.expectEqual(@as(?f64, 0), snapshot.input.mouse.rotation_angle);
    apply(&snapshot, &layout_snapshot, "[input.mouse]\nrotation_angle = 0.999");
    try std.testing.expectEqual(@as(?f64, 0.999), snapshot.input.mouse.rotation_angle);
    apply(&snapshot, &layout_snapshot, "[input.mouse]\nrotation_angle = 359.99999999999994");
    try std.testing.expectEqual(@as(?f64, 359.99999999999994), snapshot.input.mouse.rotation_angle);
}

test "wm and input config validates mappings, struts, and device settings" {
    var wm_snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    apply(&wm_snapshot, &layout_snapshot,
        \\[struts]
        \\top = 32
        \\left = -2
        \\[input]
        \\focus_follows_mouse = true
        \\focus_new_windows = true
        \\raise_on_focus = false
        \\raise_on_focus_delay_ms = 175
        \\repeat_rate = 30
        \\repeat_delay = 275
        \\xkb_layout = "us,de"
        \\[input.touchpad]
        \\accel-speed = 0.5
        \\natural_scroll = true
        \\[[output]]
        \\name = "DP-1"
        \\layout = "grid"
        \\[[workspace]]
        \\output = "DP-1"
        \\workspace = 2
        \\layout = "monocle"
        \\[[workspace]]
        \\workspace = 3
        \\layout = "composable"
        \\[[workspace]]
        \\workspace = 4
        \\layout = "reverse-dwindle"
        \\[[workspace]]
        \\workspace = 5
        \\layout = "reverse_dwindle"
    );
    try std.testing.expectEqual(@as(i32, 32), wm_snapshot.struts.top);
    try std.testing.expectEqual(@as(i32, 0), wm_snapshot.struts.left);
    try std.testing.expect(wm_snapshot.input.focus_follows_mouse);
    try std.testing.expect(wm_snapshot.input.focus_new_windows);
    try std.testing.expect(wm_snapshot.input.focus_new_windows_set);
    try std.testing.expect(!wm_snapshot.input.raise_on_focus);
    try std.testing.expect(wm_snapshot.input.raise_on_focus_set);
    try std.testing.expectEqual(@as(u31, 175), wm_snapshot.input.raise_on_focus_delay_ms);
    try std.testing.expect(wm_snapshot.input.raise_on_focus_delay_set);
    try std.testing.expectEqual(@as(u31, 30), wm_snapshot.input.repeat_rate);
    try std.testing.expectEqual(@as(u31, 275), wm_snapshot.input.repeat_delay);
    try std.testing.expectEqualStrings("us,de", wm_snapshot.input.xkb_layout.slice());
    try std.testing.expectEqual(@as(?f64, 0.5), wm_snapshot.input.touchpad.accel_speed);
    try std.testing.expectEqual(layout.LayoutId.grid, wm_snapshot.resolveOutput(.{ .name = "DP-1" }).?);
    try std.testing.expectEqual(layout.LayoutId.monocle, wm_snapshot.resolveWorkspace("DP-1", 2).?);
    try std.testing.expectEqual(layout.LayoutId.composable, wm_snapshot.resolveWorkspace(null, 3).?);
    try std.testing.expectEqual(layout.LayoutId.reverse_dwindle, wm_snapshot.resolveWorkspace(null, 4).?);
    try std.testing.expectEqual(layout.LayoutId.reverse_dwindle, wm_snapshot.resolveWorkspace(null, 5).?);
}

test "new windows receive focus by default" {
    const snapshot: Snapshot = .{};
    try std.testing.expect(snapshot.input.focus_new_windows);
    try std.testing.expect(!snapshot.input.focus_new_windows_set);
    try std.testing.expectEqual(scaling.BufferScalePolicy.native, snapshot.buffer_scale_policy);
}

test "focus at boundary defaults to workspace and parses enum overrides" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(FocusAtBoundary.workspace, snapshot.input.focus_at_boundary);
    try std.testing.expect(!snapshot.input.focus_at_boundary_set);
    apply(&snapshot, &layout_snapshot, "[input]\nfocus_at_boundary = \"cycle\"");
    try std.testing.expectEqual(FocusAtBoundary.cycle, snapshot.input.focus_at_boundary);
    try std.testing.expect(snapshot.input.focus_at_boundary_set);
    apply(&snapshot, &layout_snapshot, "[input]\nfocus_at_boundary = \"invalid\"");
    try std.testing.expectEqual(FocusAtBoundary.cycle, snapshot.input.focus_at_boundary);
    apply(&snapshot, &layout_snapshot, "[input]\nfocus_at_boundary = \"stop\"");
    try std.testing.expectEqual(FocusAtBoundary.stop, snapshot.input.focus_at_boundary);
    apply(&snapshot, &layout_snapshot, "[input]\nfocus_at_boundary = \"output\"");
    try std.testing.expectEqual(FocusAtBoundary.output, snapshot.input.focus_at_boundary);
    // The removed boolean is ignored and must not disturb the enum.
    apply(&snapshot, &layout_snapshot, "[input]\nfocus_crosses_workspaces = true");
    try std.testing.expectEqual(FocusAtBoundary.output, snapshot.input.focus_at_boundary);
}

test "scaling buffer policy is opt-in and rejects unknown values" {
    var wm_snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    apply(&wm_snapshot, &layout_snapshot,
        \\[scaling]
        \\buffer_policy = "integer-ceil"
    );
    try std.testing.expectEqual(scaling.BufferScalePolicy.integer_ceil, wm_snapshot.buffer_scale_policy);

    apply(&wm_snapshot, &layout_snapshot,
        \\[scaling]
        \\buffer_policy = "unsupported"
    );
    try std.testing.expectEqual(scaling.BufferScalePolicy.integer_ceil, wm_snapshot.buffer_scale_policy);
}

test "scaling scale filter defaults to auto and parses aliases" {
    var wm_snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(scaling.ScaleFilter.auto, wm_snapshot.scale_filter);

    apply(&wm_snapshot, &layout_snapshot,
        \\[scaling]
        \\scale_filter = "high-quality"
    );
    try std.testing.expectEqual(scaling.ScaleFilter.high_quality, wm_snapshot.scale_filter);

    apply(&wm_snapshot, &layout_snapshot,
        \\[scaling]
        \\scale_filter = "nearest"
    );
    try std.testing.expectEqual(scaling.ScaleFilter.nearest, wm_snapshot.scale_filter);

    // Unknown values leave the previous setting untouched.
    apply(&wm_snapshot, &layout_snapshot,
        \\[scaling]
        \\scale_filter = "lanczos"
    );
    try std.testing.expectEqual(scaling.ScaleFilter.nearest, wm_snapshot.scale_filter);
}

test "blur appearance validates ranges and preserves neutral defaults" {
    var wm_snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(@as(f64, 0), wm_snapshot.blur_noise);
    try std.testing.expectEqual(@as(f64, 1), wm_snapshot.blur_contrast);
    try std.testing.expectEqual(@as(f64, 1), wm_snapshot.blur_brightness);
    try std.testing.expectEqual(@as(f64, 0), wm_snapshot.blur_vibrancy);
    try std.testing.expectEqual(@as(f64, 0), wm_snapshot.blur_vibrancy_darkness);
    try std.testing.expectEqual(@as(f64, 0), wm_snapshot.blur_max_luminance);

    apply(&wm_snapshot, &layout_snapshot,
        \\[blur]
        \\noise = 0.125
        \\contrast = 1.5
        \\brightness = 0.75
        \\vibrancy = 0.4
        \\vibrancy_darkness = 0.6
        \\max_luminance = 40
    );
    try std.testing.expectEqual(@as(f64, 0.125), wm_snapshot.blur_noise);
    try std.testing.expectEqual(@as(f64, 1.5), wm_snapshot.blur_contrast);
    try std.testing.expectEqual(@as(f64, 0.75), wm_snapshot.blur_brightness);
    try std.testing.expectEqual(@as(f64, 0.4), wm_snapshot.blur_vibrancy);
    try std.testing.expectEqual(@as(f64, 0.6), wm_snapshot.blur_vibrancy_darkness);
    try std.testing.expectEqual(@as(f64, 40), wm_snapshot.blur_max_luminance);

    apply(&wm_snapshot, &layout_snapshot,
        \\[blur]
        \\noise = -0.1
        \\contrast = 2.1
        \\brightness = nan
        \\vibrancy = 1.1
        \\vibrancy_darkness = -1
        \\max_luminance = -5
    );
    try std.testing.expectEqual(@as(f64, 0.125), wm_snapshot.blur_noise);
    try std.testing.expectEqual(@as(f64, 1.5), wm_snapshot.blur_contrast);
    try std.testing.expectEqual(@as(f64, 0.75), wm_snapshot.blur_brightness);
    try std.testing.expectEqual(@as(f64, 0.4), wm_snapshot.blur_vibrancy);
    try std.testing.expectEqual(@as(f64, 0.6), wm_snapshot.blur_vibrancy_darkness);
    try std.testing.expectEqual(@as(f64, 40), wm_snapshot.blur_max_luminance);
}

test "window corner radius defaults, bounds and replacement snapshots" {
    var wm_snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(@as(u31, 15), wm_snapshot.corner_radius);
    for ([_]u31{ 0, 8, 15, 128 }) |radius| {
        var buffer: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buffer, "[decoration]\ncorner_radius = {d} # logical pixels\n", .{radius});
        apply(&wm_snapshot, &layout_snapshot, source);
        try std.testing.expectEqual(radius, wm_snapshot.corner_radius);
    }
    for ([_][]const u8{ "-1", "129", "2147483648", "8.5", "nan", "true", "\"8\"", "'8'", "invalid" }) |value| {
        var buffer: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buffer, "[decoration]\ncorner_radius = {s}\n", .{value});
        apply(&wm_snapshot, &layout_snapshot, source);
        try std.testing.expectEqual(@as(u31, 128), wm_snapshot.corner_radius);
        // Reload starts from defaults, including when a setting is invalid.
        var replacement: Snapshot = .{};
        apply(&replacement, &layout_snapshot, source);
        try std.testing.expectEqual(@as(u31, 15), replacement.corner_radius);
    }
    var replacement: Snapshot = .{};
    apply(&replacement, &layout_snapshot, "[blur]\nradius = 8\n");
    try std.testing.expectEqual(@as(u31, 15), replacement.corner_radius);
}

test "comments inside quoted values are preserved" {
    try std.testing.expectEqualStrings("key = \"a#b\"", cleanLine(" key = \"a#b\" # comment"));
}

test "workspace transition axis defaults horizontal and parses vertical" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(WorkspaceTransitionAxis.horizontal, snapshot.workspace_transition_axis);
    apply(&snapshot, &layout_snapshot, "[workspace_transition]\naxis = \"vertical\"");
    try std.testing.expectEqual(WorkspaceTransitionAxis.vertical, snapshot.workspace_transition_axis);
    apply(&snapshot, &layout_snapshot, "[workspace_transition]\naxis = \"diagonal\"");
    try std.testing.expectEqual(WorkspaceTransitionAxis.vertical, snapshot.workspace_transition_axis);
    apply(&snapshot, &layout_snapshot, "[workspace_transition]\naxis = \"horizontal\"");
    try std.testing.expectEqual(WorkspaceTransitionAxis.horizontal, snapshot.workspace_transition_axis);

    var replacement: Snapshot = .{};
    apply(&replacement, &layout_snapshot, "[workspace_transition]\nrate = 3.0");
    try std.testing.expectEqual(WorkspaceTransitionAxis.horizontal, replacement.workspace_transition_axis);

    try std.testing.expectEqualDeep(WorkspaceTransitionAxis.SlideVector{ .x = 1920, .y = 0 }, WorkspaceTransitionAxis.horizontal.slideVector(1, 1920, 1080));
    try std.testing.expectEqualDeep(WorkspaceTransitionAxis.SlideVector{ .x = -1920, .y = 0 }, WorkspaceTransitionAxis.horizontal.slideVector(-1, 1920, 1080));
    try std.testing.expectEqualDeep(WorkspaceTransitionAxis.SlideVector{ .x = 0, .y = 1080 }, WorkspaceTransitionAxis.vertical.slideVector(1, 1920, 1080));
    try std.testing.expectEqualDeep(WorkspaceTransitionAxis.SlideVector{ .x = 0, .y = -1080 }, WorkspaceTransitionAxis.vertical.slideVector(-1, 1920, 1080));
}

test "decoration renderer defaults to compositor and parses shell selection" {
    var snapshot: Snapshot = .{};
    var layout_snapshot: layout.Snapshot = .{};
    try std.testing.expectEqual(DecorationRenderer.compositor, snapshot.decoration_renderer);
    apply(&snapshot, &layout_snapshot, "[decoration]\nrenderer = \"shell\"");
    try std.testing.expectEqual(DecorationRenderer.shell, snapshot.decoration_renderer);
    apply(&snapshot, &layout_snapshot, "[decoration]\nrenderer = \"invalid\"");
    try std.testing.expectEqual(DecorationRenderer.shell, snapshot.decoration_renderer);
    apply(&snapshot, &layout_snapshot, "[decoration]\nrenderer = \"compositor\"");
    try std.testing.expectEqual(DecorationRenderer.compositor, snapshot.decoration_renderer);
    // Reload starts from defaults.
    var replacement: Snapshot = .{};
    apply(&replacement, &layout_snapshot, "[decoration]\ncorner_radius = 8\n");
    try std.testing.expectEqual(DecorationRenderer.compositor, replacement.decoration_renderer);
}
