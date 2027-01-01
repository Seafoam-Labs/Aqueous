const std = @import("std");
const config = @import("config_document.zig");
const toolkit_sync = @import("toolkit_sync.zig");
const cursor_sync = @import("cursor_sync.zig");
const schema = @import("schema.zig");
const collections = @import("collection_schema.zig");
const collection_tx = @import("collection_transaction.zig");
const display_mutations = @import("display_mutations.zig");
const review = @import("candidate_review.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const max_request_bytes = 4 * 1024 * 1024;

pub const Command = enum { version, snapshot, validate, apply, raw, @"preview-features" };
pub const Shell = toolkit_sync.Shell;
const control = @import("control.zig");
pub fn execute(allocator: Allocator, io: std.Io, command: Command, shell: Shell, request: []const u8, writer: *std.Io.Writer) !void {
    try control.check();
    switch (command) {
        .version => try writeVersion(writer),
        .@"preview-features" => {
            var client = try @import("display_config").ipc.Client.open(allocator);
            defer client.close();
            if (!client.preview_feature_policy) return error.UnsupportedPreviewFeaturePolicy;
            const bytes = if (request.len == 0) try client.call(allocator, "display.preview.features", .{}) else try client.call(allocator, "display.preview.evidence", .{ .token = request });
            defer allocator.free(bytes);
            const value = try std.json.parseFromSlice(Json, allocator, bytes, .{});
            defer value.deinit();
            var json: std.json.Stringify = .{ .writer = writer };
            try json.beginObject();
            try field(&json, "ok", true);
            try field(&json, "protocol", schema.protocol_version);
            try field(&json, if (request.len == 0) "preview_features" else "preview_evidence", value.value);
            try json.endObject();
        },
        .snapshot, .raw => {
            var files = try config.ConfigFiles.init(allocator);
            defer files.deinit();
            if (command == .raw) try writeRaw(writer, &files, schema.FileId.fromName(request) orelse return error.UnknownFile) else try writeSnapshot(io, writer, &files, null, null, shell, null, null, null);
        },
        .validate, .apply => try handleRequest(allocator, io, writer, request, command == .apply, shell),
    }
}
pub fn writeFailure(writer: *std.Io.Writer, err: anyerror) !void {
    try writeError(writer, errorCode(err), @errorName(err));
}

fn writeVersion(writer: *std.Io.Writer) !void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try field(&json, "ok", true);
    try field(&json, "protocol", schema.protocol_version);
    try field(&json, "version", schema.helper_version);
    try field(&json, "capabilities", schema.capabilities);
    try json.endObject();
}

fn writeSnapshot(
    io: std.Io,
    writer: *std.Io.Writer,
    files: *const config.ConfigFiles,
    applied_report: ?*const toolkit_sync.Report,
    applied_cursor_report: ?*const cursor_sync.Report,
    shell: toolkit_sync.Shell,
    candidate_review: ?*const review.Report,
    candidate_impact: ?[]const u8,
    collection_transaction: ?collection_tx.Report,
) !void {
    var generation_buffer: [16]u8 = undefined;
    const generation = generationText(files, &generation_buffer);
    var observation: std.Io.Writer.Allocating = .init(files.allocator);
    defer observation.deinit();
    var observation_json: std.json.Stringify = .{ .writer = &observation.writer };
    try writeDisplayObservation(files.allocator, &observation_json);
    const parsed_observation = try std.json.parseFromSlice(Json, files.allocator, observation.written(), .{});
    defer parsed_observation.deinit();
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try field(&json, "ok", true);
    try field(&json, "protocol", schema.protocol_version);
    try field(&json, "helper_version", schema.helper_version);
    try field(&json, "capabilities", schema.capabilities);
    try field(&json, "generation", generation);
    if (candidate_review) |report| try field(&json, "candidate_review", report.*);
    if (candidate_impact) |bytes| {
        const parsed_impact = try std.json.parseFromSlice(Json, files.allocator, bytes, .{});
        defer parsed_impact.deinit();
        try field(&json, "candidate_impact", parsed_impact.value);
    }
    if (collection_transaction) |report| try field(&json, "collection_transaction", report);
    try json.objectField("display_model");
    try json.beginObject();
    try field(&json, "version", 2);
    try field(&json, "generation", generation);
    try field(&json, "candidate", candidate_review != null);
    try json.objectField("declarations");
    try writeDisplayDeclarations(&json, files);
    try json.objectField("configured");
    try @import("display_config").write(&json, files.items[0].document.source, files.items[3].document.source);
    try json.objectField("live");
    try json.write(parsed_observation.value);
    try json.endObject();
    try json.objectField("display_observation");
    try json.write(parsed_observation.value);
    try json.objectField("display_configuration");
    try @import("display_config").write(&json, files.items[@backingInt(schema.FileId.wm)].document.source, files.items[@backingInt(schema.FileId.outputs)].document.source);
    try json.objectField("display_declarations");
    try writeDisplayDeclarations(&json, files);
    try field(&json, "display_declaration_mutations", .{ .version = 1, .request = "display_declaration_changes", .identity_scope = "generation_source_occurrence", .protected_apply_required = true, .operations = .{ "add", "update", "delete", "move" }, .sources = .{ "wm", "outputs" }, .schema = "aqueous-config-additions-v1.schema.json#/$defs/display_declaration_changes" });
    try json.objectField("display_source_ids");
    try json.beginObject();
    for ([_]schema.FileId{ .wm, .outputs }) |id| {
        const source_id = try display_mutations.identity(files.allocator, files, id, 0);
        defer files.allocator.free(source_id);
        try field(&json, id.name(), source_id);
    }
    try json.endObject();
    try field(&json, "collection_identity", .{
        .version = 1,
        .scope = "generation",
        .generation = generation,
        .precondition = "expected_generation",
        .stale_edit = "external_change",
        .raw_and_structured_same_collection = "conflicting_edits",
        .rebase = "unsupported",
    });
    try json.objectField("collection_preconditions");
    try json.beginObject();
    for ([_]schema.FileId{ .wm, .rules, .layout }) |id| {
        const digest = try collectionDigest(files.allocator, &files.items[@backingInt(id)]);
        try field(&json, id.name(), digest);
    }
    try json.endObject();
    try json.objectField("collection_preconditions_v2");
    try collection_tx.writePreconditions(&json, files);
    try json.objectField("collection_schema");
    try writeCollectionSchema(&json);
    const stacking_schema = schema.find("layout.options.float.placement").?;
    try field(
        &json,
        "stacking_alias_count",
        files.items[@backingInt(schema.FileId.layout)].document.countSections(stacking_schema.section, stacking_schema.section_aliases),
    );

    try json.objectField("files");
    try json.beginObject();
    for (files.items, 0..) |file_item, index| {
        const file_id: schema.FileId = @fromBackingInt(@intCast(index));
        try json.objectField(file_id.name());
        try json.beginObject();
        try field(&json, "path", file_item.path);
        try field(&json, "writable", !std.mem.startsWith(u8, file_item.path, "/etc/xdg/"));
        try field(&json, "exists", pathExists(file_item.path));
        try field(&json, "size", file_item.document.source.len);
        try json.endObject();
    }
    try json.endObject();

    try json.objectField("categories");
    try json.beginArray();
    inline for (@typeInfo(schema.Category).@"enum".field_names) |category| try json.write(category);
    try json.endArray();

    try json.objectField("fields");
    try json.beginArray();
    for (&schema.fields) |*schema_field| try writeSchemaField(&json, files, schema_field);
    try json.endArray();

    try json.objectField("monitors");
    try writeConfiguredMonitors(
        &json,
        &files.items[@backingInt(schema.FileId.outputs)].document,
        &files.items[@backingInt(schema.FileId.wm)].document,
    );

    try json.objectField("live_outputs");
    try writeLiveOutputs(io, &json, files.allocator);

    try json.objectField("custom_keybinds");
    try writeCustomKeybinds(&json, &files.items[@backingInt(schema.FileId.wm)].document);

    try json.objectField("snap_zones");
    try writeSnapZones(&json, &files.items[@backingInt(schema.FileId.layout)].document);

    try json.objectField("snap_layouts");
    try writeSnapLayouts(&json, &files.items[@backingInt(schema.FileId.layout)].document);
    try field(&json, "default_snap_layout", unquoteToml(
        files.items[@backingInt(schema.FileId.layout)].document.getRaw("layout", "snap_layout") orelse "",
    ));

    try json.objectField("window_rules");
    try writeWindowRules(&json, &files.items[@backingInt(schema.FileId.rules)].document);

    try json.objectField("raw_files");
    try json.beginObject();
    for (files.items, 0..) |file_item, index| {
        const file_id: schema.FileId = @fromBackingInt(@intCast(index));
        try field(&json, file_id.name(), file_item.document.source);
    }
    try json.endObject();

    try json.objectField("warnings");
    try json.beginArray();
    for (files.items) |file_item| {
        if (std.mem.startsWith(u8, file_item.path, "/etc/xdg/")) try json.write(try std.fmt.allocPrint(
            files.allocator,
            "{s} currently resolves to the system default at {s}; saving from a user session creates a personal copy in the user configuration directory.",
            .{ file_item.name, file_item.path },
        ));
    }
    if (hasLegacyDisplayPolicy(&files.items[@backingInt(schema.FileId.wm)].document)) {
        try json.write("Display policy inherited from wm.toml remains active until the corresponding setting is written to outputs.toml.");
    }
    const layout_document = &files.items[@backingInt(schema.FileId.layout)].document;
    const stacking_field = schema.find("layout.options.float.placement").?;
    if (layout_document.countSections(stacking_field.section, stacking_field.section_aliases) > 1) {
        try json.write("Multiple stacking option aliases are configured; the last assignment for each key is effective and typed edits update that section.");
    }
    try json.endArray();

    const typography = desktopTypography(files);
    const families = try toolkit_sync.installedFamilies(files.allocator, io, typography.family);
    const faces = try toolkit_sync.installedFaces(files.allocator, io);
    const inspected = if (applied_report == null)
        toolkit_sync.inspectForShell(files.allocator, io, &typography, shell)
    else
        undefined;
    const report = applied_report orelse &inspected;
    try json.objectField("desktop_typography");
    try json.beginObject();
    try field(&json, "applied", applied_report != null);
    try field(&json, "family", typography.family);
    try field(&json, "families", families);
    try field(&json, "style", typography.style);
    try field(&json, "weight", typography.weight);
    try field(&json, "slant", typography.slant);
    try field(&json, "width", typography.width);
    try field(&json, "size_pt", typography.size_pt);
    try json.objectField("faces");
    try json.beginArray();
    for (faces) |face| {
        try json.beginObject();
        try field(&json, "family", face.family);
        try field(&json, "style", face.style);
        try field(&json, "weight", face.weight);
        try field(&json, "slant", face.slant);
        try field(&json, "width", face.width);
        try json.endObject();
    }
    try json.endArray();
    try field(&json, "baseline_size_pt", toolkit_sync.baseline_size_pt);
    try field(&json, "failed_count", report.failedCount());
    try json.objectField("targets");
    try json.beginArray();
    for (report.targets) |target| {
        try json.beginObject();
        try field(&json, "id", target.id);
        try field(&json, "available", target.available);
        try field(&json, "active", target.active);
        try field(&json, "synced", target.synced);
        try field(&json, "state", target.state);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeDesktopCursor(io, &json, files, applied_cursor_report);
    try json.endObject();
}

const DesktopTypography = toolkit_sync.FontSpec;

fn desktopTypography(files: *const config.ConfigFiles) DesktopTypography {
    return desktopTypographyFromDocument(&files.items[@backingInt(schema.FileId.appearance)].document);
}

fn desktopTypographyFromSource(allocator: Allocator, source: []const u8) !DesktopTypography {
    var document = try config.Document.init(allocator, source);
    defer document.deinit();
    const spec = desktopTypographyFromDocument(&document);
    return .{
        .family = try allocator.dupe(u8, spec.family),
        .style = try allocator.dupe(u8, spec.style),
        .weight = spec.weight,
        .slant = try allocator.dupe(u8, spec.slant),
        .width = try allocator.dupe(u8, spec.width),
        .size_pt = spec.size_pt,
    };
}

fn desktopTypographyFromDocument(document: *const config.Document) DesktopTypography {
    const family_field = schema.find("desktop.font.family").?;
    const style_field = schema.find("desktop.font.style").?;
    const weight_field = schema.find("desktop.font.weight").?;
    const slant_field = schema.find("desktop.font.slant").?;
    const width_field = schema.find("desktop.font.width").?;
    const size_field = schema.find("desktop.font.size_pt").?;
    const family = unquoteToml(document.getRaw(family_field.section, family_field.key) orelse family_field.default_raw);
    const style = unquoteToml(document.getRaw(style_field.section, style_field.key) orelse style_field.default_raw);
    const weight_raw = document.getRaw(weight_field.section, weight_field.key) orelse weight_field.default_raw;
    const slant = unquoteToml(document.getRaw(slant_field.section, slant_field.key) orelse slant_field.default_raw);
    const width = unquoteToml(document.getRaw(width_field.section, width_field.key) orelse width_field.default_raw);
    const size_raw = document.getRaw(size_field.section, size_field.key) orelse size_field.default_raw;
    return .{
        .family = family,
        .style = style,
        .weight = std.fmt.parseInt(i64, std.mem.trim(u8, weight_raw, " \t\r"), 10) catch 400,
        .slant = slant,
        .width = width,
        .size_pt = std.fmt.parseInt(i64, std.mem.trim(u8, size_raw, " \t\r"), 10) catch 12,
    };
}

fn typographySpecsEqual(a: *const DesktopTypography, b: *const DesktopTypography) bool {
    return std.mem.eql(u8, a.family, b.family) and std.mem.eql(u8, a.style, b.style) and
        a.weight == b.weight and std.mem.eql(u8, a.slant, b.slant) and
        std.mem.eql(u8, a.width, b.width) and a.size_pt == b.size_pt;
}

fn desktopCursor(files: *const config.ConfigFiles) cursor_sync.CursorSpec {
    return desktopCursorFromDocument(&files.items[@backingInt(schema.FileId.appearance)].document);
}

fn desktopCursorFromSource(allocator: Allocator, source: []const u8) !cursor_sync.CursorSpec {
    var document = try config.Document.init(allocator, source);
    defer document.deinit();
    const spec = desktopCursorFromDocument(&document);
    return .{
        .managed = spec.managed,
        .theme = try allocator.dupe(u8, spec.theme),
        .size = spec.size,
    };
}

fn desktopCursorFromDocument(document: *const config.Document) cursor_sync.CursorSpec {
    const managed_field = schema.find("desktop.cursor.managed").?;
    const theme_field = schema.find("desktop.cursor.theme").?;
    const size_field = schema.find("desktop.cursor.size").?;
    const managed_raw = document.getRaw(managed_field.section, managed_field.key) orelse managed_field.default_raw;
    const theme_raw = document.getRaw(theme_field.section, theme_field.key) orelse theme_field.default_raw;
    const size_raw = document.getRaw(size_field.section, size_field.key) orelse size_field.default_raw;
    return .{
        .managed = std.mem.eql(u8, std.mem.trim(u8, managed_raw, " \t\r"), "true"),
        .theme = unquoteToml(theme_raw),
        .size = std.fmt.parseInt(u32, std.mem.trim(u8, size_raw, " \t\r"), 10) catch 24,
    };
}

fn cursorSpecsEqual(a: *const cursor_sync.CursorSpec, b: *const cursor_sync.CursorSpec) bool {
    return a.managed == b.managed and a.size == b.size and std.mem.eql(u8, a.theme, b.theme);
}

fn writeDesktopCursor(
    io: std.Io,
    json: *std.json.Stringify,
    files: *const config.ConfigFiles,
    applied_report: ?*const cursor_sync.Report,
) !void {
    const spec = desktopCursor(files);
    const themes = try cursor_sync.installedThemes(files.allocator, io, spec.theme);
    const live = cursor_sync.queryLive(files.allocator, io);
    const inspected = if (applied_report == null) cursor_sync.inspect(files.allocator, io, &spec) else undefined;
    const report = applied_report orelse &inspected;

    try json.objectField("desktop_cursor");
    try json.beginObject();
    try field(json, "applied", applied_report != null);
    try field(json, "managed", spec.managed);
    try field(json, "theme", spec.theme);
    try field(json, "theme_available", cursor_sync.themeExists(files.allocator, spec.theme));
    try field(json, "size", spec.size);
    try field(json, "effective_available", live.available);
    try field(json, "effective_theme", live.theme);
    try field(json, "effective_size", live.size);
    try field(json, "failed_count", report.failedCount());
    try json.objectField("themes");
    try json.beginArray();
    for (themes) |theme| try json.write(theme);
    try json.endArray();
    try json.objectField("targets");
    try json.beginArray();
    for (report.targets) |target| {
        try json.beginObject();
        try field(json, "id", target.id);
        try field(json, "available", target.available);
        try field(json, "active", target.active);
        try field(json, "synced", target.synced);
        try field(json, "state", target.state);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn writeRaw(writer: *std.Io.Writer, files: *const config.ConfigFiles, file_id: schema.FileId) !void {
    const file_item = files.items[@backingInt(file_id)];
    var generation_buffer: [16]u8 = undefined;
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try field(&json, "ok", true);
    try field(&json, "protocol", schema.protocol_version);
    try field(&json, "generation", generationText(files, &generation_buffer));
    try field(&json, "file", file_id.name());
    try field(&json, "path", file_item.path);
    try field(&json, "source", file_item.document.source);
    try json.endObject();
}

fn writeSchemaField(json: *std.json.Stringify, files: *const config.ConfigFiles, schema_field: *const schema.Field) !void {
    const file_item = files.items[@backingInt(schema_field.file)];
    var resolved = resolveFieldRaw(&file_item.document, schema_field);
    var configured_raw = if (resolved) |item| item.value else null;
    var inherited = false;
    if (isSingleWindowField(schema_field) or (schema_field.file == .layout and std.mem.eql(u8, schema_field.section, "layout"))) {
        // Match the compositor's ordered wm.toml -> layout.toml overlays,
        // including globals encountered after a per-layout assignment. The
        // global [layout] table is honored from both sources per key, so a
        // default or force_ssd written in wm.toml is reported truthfully.
        resolved = null;
        for ([_]schema.FileId{ .wm, .layout }) |file_id| {
            const document = &files.items[@backingInt(file_id)].document;
            const aliases: []const []const u8 = if (std.mem.eql(u8, schema_field.section, "layout.options.reverse-dwindle"))
                &.{ "layout", "layout.options.reverse_dwindle" }
            else
                &.{"layout"};
            if (document.getRawAliases(schema_field.section, aliases, schema_field.key)) |item| {
                resolved = .{ .section = item.section, .value = item.value };
                inherited = file_id == .wm or (std.mem.eql(u8, item.section, "layout") and !std.mem.eql(u8, schema_field.section, "layout"));
            }
        }
        configured_raw = if (resolved) |item| item.value else null;
    }
    if (configured_raw == null and schema_field.file == .outputs) {
        resolved = resolveFieldRaw(&files.items[@backingInt(schema.FileId.wm)].document, schema_field);
        configured_raw = if (resolved) |item| item.value else null;
        inherited = configured_raw != null;
    }
    if (schema.isRotationField(schema_field)) {
        // Match the compositor's wm.toml -> layout.toml -> input.toml load
        // order. Invalid assignments are ignored, so a bad sidecar cannot hide
        // a valid inherited value or project NaN/infinity as a JSON string.
        resolved = null;
        configured_raw = null;
        inherited = false;
        for ([_]schema.FileId{ .wm, .layout, .input }) |file_id| {
            const document = &files.items[@backingInt(file_id)].document;
            if (resolveValidRotationFieldRaw(document, schema_field)) |item| {
                resolved = .{ .section = item.section, .value = item.value };
                configured_raw = item.value;
                inherited = file_id != .input;
            }
        }
    } else if (schema_field.removable and schema_field.file == .input) {
        // The compositor overlays the input sidecar on wm.toml. Resolve both
        // sources so removing the sidecar value cannot expose a stale base value.
        resolved = null;
        configured_raw = null;
        inherited = false;
        for ([_]schema.FileId{ .wm, .input }) |file_id| {
            const document = &files.items[@backingInt(file_id)].document;
            if (resolveFieldRaw(document, schema_field)) |item| {
                resolved = .{ .section = item.section, .value = item.value };
                configured_raw = item.value;
                inherited = file_id == .wm;
            }
        }
    }
    const raw: ?[]const u8 = if (configured_raw) |value|
        value
    else if (schema_field.removable)
        null
    else
        schema_field.default_raw;
    try json.beginObject();
    try field(json, "id", schema_field.id);
    try field(json, "category", schema_field.category.name());
    try field(json, "label", schema_field.label);
    try field(json, "description", schema_field.description);
    try field(json, "file", schema_field.file.name());
    try field(json, "section", schema_field.section);
    if (resolved) |item| try field(json, "configured_section", item.section);
    try field(json, "key", schema_field.key);
    try field(json, "type", schema_field.kind.name());
    try field(json, "configured", configured_raw != null);
    try field(json, "inherited", inherited);
    try field(json, "advanced", schema_field.advanced);
    try json.objectField("value");
    if (raw) |value| {
        try writeTomlValue(json, schema_field, value);
    } else {
        try json.write(@as(?f64, null));
    }
    try json.objectField("default");
    if (schema_field.removable) {
        try json.write(@as(?f64, null));
    } else {
        try writeTomlValue(json, schema_field, schema_field.default_raw);
    }
    try json.objectField("raw");
    if (raw) |value| {
        try json.write(value);
    } else {
        try json.write(@as(?[]const u8, null));
    }
    if (schema_field.min) |value| try field(json, "min", value);
    if (schema_field.max) |value| try field(json, "max", value);
    if (schema_field.removable) try field(json, "removable", true);
    if (schema_field.max_exclusive) |value| try field(json, "max_exclusive", value);
    if (schema_field.options.len > 0) {
        try json.objectField("options");
        try json.beginArray();
        for (schema_field.options) |value| try json.write(value);
        try json.endArray();
    }
    try json.endObject();
}

fn writeTomlValue(json: *std.json.Stringify, schema_field: *const schema.Field, raw: []const u8) !void {
    switch (schema_field.kind) {
        .boolean => try json.write(std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), "true")),
        .integer => try json.write(std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t\r"), 10) catch 0),
        .double => {
            const value = std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t\r")) catch {
                if (schema_field.removable) return json.write(@as(?f64, null));
                return json.write(0);
            };
            if (schema_field.removable) {
                validateRange(schema_field, value) catch return json.write(@as(?f64, null));
            }
            try json.write(value);
        },
        .string => {
            var buffer: [8192]u8 = undefined;
            const text = if (std.mem.eql(u8, schema_field.id, "bell.sound_file")) try decodeBellPath(raw, &buffer) else unquoteToml(raw);
            try json.write(text);
        },
        .select => try json.write(schema.normalizeLayout(unquoteToml(raw))),
        .string_list => try writeStringList(json, raw),
        .color => try json.write(std.mem.trim(u8, raw, " \t\r")),
    }
}

fn writeStringList(json: *std.json.Stringify, raw_value: []const u8) !void {
    const raw = std.mem.trim(u8, raw_value, " \t\r");
    try json.beginArray();
    if (raw.len == 0 or std.mem.eql(u8, raw, "[]")) {
        try json.endArray();
        return;
    }
    if (raw[0] != '[') {
        try json.write(unquoteToml(raw));
        try json.endArray();
        return;
    }
    if (raw.len < 2 or raw[raw.len - 1] != ']') return error.InvalidStringList;
    var parts = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
    while (parts.next()) |part| {
        const item = std.mem.trim(u8, part, " \t\r");
        if (item.len == 0) continue;
        try json.write(unquoteToml(item));
    }
    try json.endArray();
}

fn handleRequest(allocator: Allocator, io: std.Io, writer: *std.Io.Writer, source: []const u8, do_apply: bool, shell: toolkit_sync.Shell) !void {
    if (source.len > max_request_bytes) return error.RequestTooLarge;
    try control.check();
    try validateJsonDepth(source);
    var parsed = try std.json.parseFromSlice(Json, allocator, source, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;
    const request = parsed.value.object;
    const protocol = jsonInteger(request.get("protocol")) orelse return error.MissingProtocol;
    if (protocol != schema.protocol_version) return error.UnsupportedProtocol;
    var expected = jsonString(request.get("expected_generation")) orelse return error.MissingGeneration;
    const requested_generation = expected;
    const display_contract = try display_mutations.preflight(request);
    const collection_contract = try collection_tx.parse(request);
    const typography_sync_requested = if (request.get("sync_typography")) |value|
        jsonBool(value) orelse return error.InvalidTypographySyncRequest
    else
        false;
    const cursor_sync_requested = if (request.get("sync_cursor")) |value|
        jsonBool(value) orelse return error.InvalidCursorSyncRequest
    else
        false;

    var files = try config.ConfigFiles.init(allocator);
    defer files.deinit();
    var generation_buffer: [16]u8 = undefined;
    var rebased: ?[]u8 = null;
    defer if (rebased) |bytes| allocator.free(bytes);
    // The stronger source contract also checks existence and source selection
    // when the protocol-1 generation happens to match (absent != empty).
    if (collection_contract) |contract| try contract.check(allocator, &files);
    if (!std.mem.eql(u8, expected, generationText(&files, &generation_buffer))) {
        if (display_contract != null) return error.ExternalChange;
        if (collection_contract == null) try checkCollectionPreconditions(allocator, request, &files);
        rebased = try allocator.dupe(u8, generationText(&files, &generation_buffer));
        expected = rebased.?;
    }
    var original_existence: [schema.file_count]bool = undefined;
    for (files.items, 0..) |file, index| original_existence[index] = try collection_tx.exists(file.path);

    var originals: [schema.file_count][]u8 = undefined;
    for (files.items, 0..) |file_item, index| originals[index] = try allocator.dupe(u8, file_item.document.source);
    defer for (originals) |original| allocator.free(original);
    var original_paths: [schema.file_count][]u8 = undefined;
    for (files.items, 0..) |file, index| original_paths[index] = try allocator.dupe(u8, file.path);
    defer for (original_paths) |path| allocator.free(path);

    var dirty = @as([schema.file_count]bool, @splat(false));
    if (display_contract) |touched| {
        try display_mutations.apply(allocator, &files, request, touched);
        for (touched, 0..) |value, i| if (value) {
            dirty[i] = true;
        };
    }
    if (request.get("raw_files")) |raw_files| {
        if (raw_files != .object) return error.InvalidRawFiles;
        var iterator = raw_files.object.iterator();
        while (iterator.next()) |entry| {
            const file_id = schema.FileId.fromName(entry.key_ptr.*) orelse return error.UnknownFile;
            if (entry.value_ptr.* != .string) return error.InvalidRawFile;
            const file_index = @backingInt(file_id);
            try validateBasicToml(entry.value_ptr.string);
            try replaceDocumentSource(&files.items[file_index].document, entry.value_ptr.string);
            dirty[file_index] = true;
        }
    }

    if (request.get("normalize_stacking")) |normalize| {
        if (jsonBool(normalize) != true) return error.InvalidNormalizeRequest;
        if (request.get("raw_files")) |raw_files| {
            if (raw_files == .object and raw_files.object.get("layout") != null) return error.ConflictingEdits;
        }
        try normalizeStackingSections(
            allocator,
            &files.items[@backingInt(schema.FileId.layout)].document,
        );
        dirty[@backingInt(schema.FileId.layout)] = true;
    }

    // Custom binding IDs are document entry indices. Apply them before ordinary
    // keybind edits, which may insert a new key into [keybinds] and shift every
    // later [keybinds.custom] entry.
    if (request.get("custom_keybind_changes")) |custom_changes| {
        // Noctalia's Luau JSON bridge represents an empty table as `{}`.
        // Accept only that empty-object form as the equivalent of an empty
        // array; populated objects remain malformed requests.
        if (custom_changes == .object and custom_changes.object.count() == 0) {
            // Nothing to apply.
        } else if (custom_changes != .array) {
            return error.InvalidCustomKeybindChanges;
        } else if (custom_changes.array.items.len > 0) {
            if (request.get("raw_files")) |raw_files| {
                if (raw_files == .object and raw_files.object.get("wm") != null) return error.ConflictingEdits;
            }
            try applyCustomKeybindChanges(
                allocator,
                &files.items[@backingInt(schema.FileId.wm)].document,
                custom_changes.array.items,
            );
            dirty[@backingInt(schema.FileId.wm)] = true;
        }
    }

    if (request.get("snap_zone_changes")) |zone_changes| {
        if (zone_changes == .object and zone_changes.object.count() == 0) {
            // Nothing to apply.
        } else if (zone_changes != .array) {
            return error.InvalidSnapZoneChanges;
        } else if (zone_changes.array.items.len > 0) {
            if (request.get("raw_files")) |raw_files| {
                if (raw_files == .object and raw_files.object.get("layout") != null) return error.ConflictingEdits;
            }
            try applySnapZoneChanges(
                allocator,
                &files.items[@backingInt(schema.FileId.layout)].document,
                zone_changes.array.items,
            );
            dirty[@backingInt(schema.FileId.layout)] = true;
        }
    }

    if (request.get("snap_layouts")) |snap_layouts| {
        if (snap_layouts != .array) return error.InvalidSnapLayouts;
        if (request.get("raw_files")) |raw_files| {
            if (raw_files == .object and raw_files.object.get("layout") != null) return error.ConflictingEdits;
        }
        const default_id = jsonString(request.get("default_snap_layout")) orelse "";
        try replaceSnapLayouts(
            allocator,
            &files.items[@backingInt(schema.FileId.layout)].document,
            snap_layouts.array.items,
            default_id,
        );
        dirty[@backingInt(schema.FileId.layout)] = true;
    }

    if (request.get("window_rule_changes")) |rule_changes| {
        if (rule_changes == .object and rule_changes.object.count() == 0) {
            // Nothing to apply.
        } else if (rule_changes != .array) {
            return error.InvalidWindowRuleChanges;
        } else if (rule_changes.array.items.len > 0) {
            if (request.get("raw_files")) |raw_files| {
                if (raw_files == .object and raw_files.object.get("rules") != null) return error.ConflictingEdits;
            }
            try applyWindowRuleChanges(
                allocator,
                &files.items[@backingInt(schema.FileId.rules)].document,
                rule_changes.array.items,
            );
            dirty[@backingInt(schema.FileId.rules)] = true;
        }
    }

    if (request.get("changes")) |changes| {
        if (changes == .object and changes.object.count() == 0) {
            // Nothing to apply.
        } else if (changes != .array) {
            return error.InvalidChanges;
        } else {
            for (changes.array.items) |change| try applyFieldChange(allocator, &files, change, &dirty);
        }
    }

    if (request.get("monitor_changes")) |monitor_changes| {
        if (monitor_changes == .object and monitor_changes.object.count() == 0) {
            // Nothing to apply.
        } else if (monitor_changes != .array) {
            return error.InvalidMonitorChanges;
        } else if (monitor_changes.array.items.len > 0) {
            if (request.get("raw_files")) |raw_files| {
                if (raw_files == .object and raw_files.object.get("outputs") != null) return error.ConflictingEdits;
            }
            try applyMonitorChanges(
                allocator,
                &files.items[@backingInt(schema.FileId.outputs)].document,
                &files.items[@backingInt(schema.FileId.wm)].document,
                monitor_changes.array.items,
            );
            dirty[@backingInt(schema.FileId.outputs)] = true;
        }
    }

    var changed_count: usize = 0;
    for (dirty, 0..) |is_dirty, index| {
        if (!is_dirty) continue;
        changed_count += 1;
        if (std.mem.startsWith(u8, files.items[index].path, "/etc/xdg/")) {
            const create_override = request.get("create_user_override") orelse return error.SystemConfigReadOnly;
            if (jsonBool(create_override) != true) return error.SystemConfigReadOnly;
            try retargetUserOverride(allocator, &files.items[index], @fromBackingInt(@intCast(index)));
        }
        try validateBasicToml(files.items[index].document.source);
    }
    try validateKnownFields(&files);
    try validateConfiguredSnapZones(&files.items[@backingInt(schema.FileId.layout)].document);
    try validateWindowRules(&files.items[@backingInt(schema.FileId.rules)].document);
    const typography = desktopTypography(&files);
    const original_typography = try desktopTypographyFromSource(allocator, originals[@backingInt(schema.FileId.appearance)]);
    const typography_changed = !typographySpecsEqual(&original_typography, &typography);
    const original_cursor = try desktopCursorFromSource(allocator, originals[@backingInt(schema.FileId.appearance)]);
    const cursor = desktopCursor(&files);
    const cursor_changed = !cursorSpecsEqual(&original_cursor, &cursor);
    try toolkit_sync.validateFamily(typography.family);
    try toolkit_sync.validateStyle(typography.style);
    try cursor_sync.validateTheme(cursor.theme);
    if (cursor.managed and (cursor_changed or cursor_sync_requested)) try cursor_sync.validateInstalledTheme(allocator, cursor.theme);
    if (typography_changed or typography_sync_requested) {
        try toolkit_sync.validateInstalledFont(allocator, io, &typography);
    }

    var sync_report: ?toolkit_sync.Report = null;
    var cursor_report: ?cursor_sync.Report = null;
    const candidate_review = try review.prepare(allocator, expected, originals, &files);
    defer candidate_review.deinit(allocator);
    const candidate_impact = try @import("impact.zig").prepare(allocator, &files, originals, expected, candidate_review.candidate_digest);
    defer allocator.free(candidate_impact);
    if (control.current) |state| {
        state.before_generation = expected[0..16].*;
        state.after_generation = generationText(&files, &generation_buffer)[0..16].*;
        state.candidate_digest = candidate_review.candidate_digest[0..64].*;
    }
    if (collection_contract != null) @import("display_config").transaction.checkpoint("collection_candidate_validated");
    if (display_contract != null) @import("display_config").transaction.checkpoint("display_candidate_validated");

    if (do_apply and jsonBool(request.get("protected_apply") orelse .{ .bool = false }) == true) {
        const classified = try std.json.parseFromSlice(Json, allocator, candidate_impact, .{});
        defer classified.deinit();
        if (!classified.value.object.get("complete").?.bool) return error.UnclassifiedCandidate;
        if (collection_contract != null or display_contract != null) try collection_tx.checkCandidateDigest(request, candidate_review.candidate_digest);
        if (classified.value.object.get("display")) |projection| if (projection == .object and request.get("preview_token") == null) {
            const expected_revision = jsonString(request.get("expected_display_revision")) orelse return error.MissingDisplayRevision;
            const expected_session = jsonString(request.get("expected_session")) orelse return error.MissingDisplayRevision;
            const current_revision = jsonString(projection.object.get("display_revision")) orelse return error.MissingDisplayRevision;
            const current_session = jsonString(projection.object.get("session")) orelse return error.MissingDisplayRevision;
            if (!std.mem.eql(u8, expected_revision, current_revision) or !std.mem.eql(u8, expected_session, current_session)) return error.StaleDisplayRevision;
            // A revision observation alone cannot serialize hotplug/profile activation
            // with persistence. Even deferred effects require the native lease.
            return error.DisplayPreviewRequired;
        };
    }
    try control.check();
    if (collection_contract != null or display_contract != null or (do_apply and (changed_count > 0 or cursor_sync_requested or typography_sync_requested or request.get("preview_token") != null))) {
        // Re-resolve sources under the writer lock, immediately before writes.
        // Include absent vs empty files, which protocol-1 generation omits.
        var current_files = try config.ConfigFiles.init(allocator);
        defer current_files.deinit();
        if (collection_contract) |contract| try contract.check(allocator, &current_files);
        if (!std.mem.eql(u8, expected, generationText(&current_files, &generation_buffer))) return error.ExternalChange;
        for (current_files.items, 0..) |file, index| {
            if (!std.mem.eql(u8, file.path, original_paths[index]) or !std.mem.eql(u8, file.document.source, originals[index])) return error.ExternalChange;
            if (try collection_tx.exists(file.path) != original_existence[index]) return error.ExternalChange;
            if (!std.mem.eql(u8, file.path, files.items[index].path) and pathExists(files.items[index].path)) return error.ExternalChange;
        }
    }
    if (do_apply and (changed_count > 0 or cursor_sync_requested or typography_sync_requested or request.get("preview_token") != null)) {
        if (jsonString(request.get("preview_token"))) |token| {
            const classified = try std.json.parseFromSlice(Json, allocator, candidate_impact, .{});
            defer classified.deinit();
            if (classified.value.object.get("complete").?.bool != true) return error.UnclassifiedCandidate;
            const state = control.current orelse return error.OperationRecordRequired;
            if (state.operation_id == null or token.len != 64) return error.OperationRecordRequired;
            try collection_tx.checkCandidateDigest(request, candidate_review.candidate_digest);
            state.preview_token = token;
            var client = try @import("display_config").ipc.Client.open(allocator);
            defer client.close();
            const response = try client.call(allocator, "display.preview.authorize", .{
                .token = token,
                .operation_id = state.operation_id.?,
                .candidate_digest = candidate_review.candidate_digest,
                .expected_generation = expected,
                .wm_source = files.items[0].document.source,
                .outputs_source = files.items[3].document.source,
            });
            defer allocator.free(response);
            const parsed_response = try std.json.parseFromSlice(Json, allocator, response, .{});
            defer parsed_response.deinit();
            const remaining = jsonInteger(parsed_response.value.object.get("remaining_ms")) orelse return error.InvalidReply;
            if (remaining <= 1000 or remaining > 10000) return error.CommitExpired;
            state.commit_deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + remaining - 1000;
            @import("display_config").transaction.checkpoint("commit_authorized");
        }
        try control.beginCommit();
        if (changed_count > 1) {
            const backup_dir = jsonString(request.get("backup_dir")) orelse return error.BackupDirRequired;
            try backupOriginals(allocator, backup_dir, expected, &files, originals, dirty);
        }
        if (changed_count > 0 or request.get("preview_token") != null) {
            for (&files.items, 0..) |*file_item, index| file_item.dirty = dirty[index];
            if (changed_count > 0) control.markWriting();
            const tx = @import("display_config").transaction;
            var entries: std.ArrayList(tx.Entry) = .empty;
            defer entries.deinit(allocator);
            for (files.items, 0..) |file, index| {
                if (!dirty[index]) continue;
                const before = try tx.readOptional(allocator, io, file.path, tx.max_file_bytes);
                errdefer if (before) |bytes| allocator.free(bytes);
                // The source may be a system file while the authorized target
                // is a newly created user override: absence is the baseline.
                if (std.mem.eql(u8, file.path, original_paths[index])) {
                    if ((before != null) != original_existence[index]) return error.ExternalChange;
                } else if (before != null) return error.ExternalChange;
                if (before) |bytes| {
                    if (!std.mem.eql(u8, bytes, originals[index])) return error.ExternalChange;
                }
                const stat = std.Io.Dir.cwd().statFile(io, file.path, .{}) catch null;
                try entries.append(allocator, .{
                    .path = file.path,
                    .before = before,
                    .after = file.document.source,
                    .before_digest = if (before) |bytes| tx.digest(bytes) else null,
                    .after_digest = tx.digest(file.document.source),
                    .mode = if (stat) |v| @intCast(v.permissions.toMode() & 0o777) else 0o600,
                });
            }
            defer for (entries.items) |entry| if (entry.before) |bytes| allocator.free(bytes);
            const after = generationText(&files, &generation_buffer);
            var random: [32]u8 = undefined;
            std.Io.random(io, &random);
            const transaction_id = std.fmt.bytesToHex(random, .lower);
            var durable = false;
            tx.commit(allocator, io, .{
                .transaction_id = &transaction_id,
                .operation_id = if (control.current) |state| state.operation_id else null,
                .preview_token = if (control.current) |state| state.preview_token else null,
                .candidate_digest = candidate_review.candidate_digest,
                .before_generation = expected,
                .after_generation = after,
                .phase = .prepared,
                .entries = entries.items,
                .commit_deadline_ms = if (control.current) |state| state.commit_deadline_ms else null,
            }, &durable) catch |save_error| {
                if (durable) control.markSaved();
                const recovered = tx.recover(allocator, io) catch return error.RecoveryConflict;
                if (recovered == .committed) control.markSaved();
                return save_error;
            };
        }
        control.markSaved();
        if (control.current) |state| if (state.preview_token) |token| {
            state.display = .failed;
            finalizePreview(allocator, token, state.operation_id.?) catch return error.DisplayFinalizeFailed;
            state.display = .kept;
            @import("display_config").transaction.checkpoint("display_finalized");
        };
        if (typography_changed or typography_sync_requested) {
            sync_report = toolkit_sync.applyForShell(allocator, io, &typography, shell);
        }
        if (cursor_changed or cursor_sync_requested) {
            cursor_report = cursor_sync.apply(allocator, io, &cursor);
        }
    }

    if (do_apply) {
        const state = control.current.?;
        // An unchanged Apply can retry a failed reload.
        if (!state.saved) try control.beginCommit();
        @import("reload.zig").afterSave(allocator, io, state);
    }

    try writeSnapshot(
        io,
        writer,
        &files,
        if (sync_report) |*report| report else null,
        if (cursor_report) |*report| report else null,
        shell,
        &candidate_review,
        candidate_impact,
        if (collection_contract) |contract| .{
            .requested_generation = requested_generation,
            .effective_generation = expected,
            .rebased = rebased != null,
            .candidate_digest = candidate_review.candidate_digest,
            .base_preconditions = contract.preconditions,
        } else null,
    );
}

fn applyFieldChange(allocator: Allocator, files: *config.ConfigFiles, change: Json, dirty: *[schema.file_count]bool) !void {
    if (change != .object) return error.InvalidChange;
    const id = jsonString(change.object.get("id")) orelse return error.MissingFieldId;
    const schema_field = schema.find(id) orelse return error.UnknownField;
    if (change.object.get("operation")) |operation_value| {
        const operation = jsonString(operation_value) orelse return error.InvalidChangeOperation;
        if (std.mem.eql(u8, operation, "unset")) {
            if (!schema_field.removable) return error.InvalidChangeOperation;
            const file_index = @backingInt(schema_field.file);
            if (try unsetFieldRaw(&files.items[file_index].document, schema_field)) dirty[file_index] = true;
            if (schema_field.file == .input) {
                const wm_index = @backingInt(schema.FileId.wm);
                if (try unsetFieldRaw(&files.items[wm_index].document, schema_field)) dirty[wm_index] = true;
                if (schema.isRotationField(schema_field)) {
                    const layout_index = @backingInt(schema.FileId.layout);
                    if (try unsetFieldRaw(&files.items[layout_index].document, schema_field)) dirty[layout_index] = true;
                }
            }
            return;
        }
        if (!std.mem.eql(u8, operation, "set")) return error.InvalidChangeOperation;
    }
    const value = change.object.get("value") orelse return error.MissingValue;
    const encoded = try encodeTomlValue(allocator, schema_field, value);
    try setFieldRaw(&files.items[@backingInt(schema_field.file)].document, schema_field, encoded);
    dirty[@backingInt(schema_field.file)] = true;
}

fn writeDisplayDeclarations(json: *std.json.Stringify, files: *const config.ConfigFiles) !void {
    try json.beginArray();
    for ([_]schema.FileId{ .wm, .outputs }) |id| {
        const file = &files.items[@backingInt(id)];
        const tables = try file.document.tables(files.allocator);
        defer files.allocator.free(tables);
        const entries = try file.document.entries(files.allocator);
        defer files.allocator.free(entries);
        var parent: ?usize = null;
        for (tables) |table| {
            const member = table.repeated and std.mem.eql(u8, table.name, "display.profile.output");
            if (!member) parent = null;
            if (!std.mem.eql(u8, table.name, "output") and !std.mem.eql(u8, table.name, "display") and !std.mem.startsWith(u8, table.name, "display.")) continue;
            try json.beginObject();
            try display_mutations.writeIdentity(json, files, id, table, if (member) parent else null);
            try field(json, "source", id.name());
            try field(json, "path", file.path);
            try field(json, "declaration", table.index);
            try field(json, "section", table.name);
            try field(json, "repeated", table.repeated);
            try json.objectField("entries");
            try json.beginArray();
            for (entries) |entry| if (entry.table_index == table.index) {
                try json.write(.{ .key = entry.key, .raw = entry.value });
            };
            try json.endArray();
            try json.endObject();
            if (table.repeated and std.mem.eql(u8, table.name, "display.profile")) parent = table.index;
        }
    }
    try json.endArray();
}

fn writeConfiguredMonitors(
    json: *std.json.Stringify,
    preferred: *const config.Document,
    fallback: *const config.Document,
) !void {
    const preferred_tables = try preferred.tables(preferred.allocator);
    defer preferred.allocator.free(preferred_tables);
    const preferred_entries = try preferred.entries(preferred.allocator);
    defer preferred.allocator.free(preferred_entries);
    const fallback_tables = try fallback.tables(fallback.allocator);
    defer fallback.allocator.free(fallback_tables);
    const fallback_entries = try fallback.entries(fallback.allocator);
    defer fallback.allocator.free(fallback_entries);

    try json.beginArray();
    for (preferred_tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "output")) continue;
        const raw_name = tableEntryRaw(preferred_entries, table.index, "name") orelse continue;
        const name = unquoteToml(raw_name);
        if (name.len == 0) continue;
        const fallback_table = outputTableByExactName(fallback_tables, fallback_entries, name);
        try writeConfiguredMonitor(json, preferred_entries, table.index, fallback_entries, fallback_table, "output", name);
    }
    for (fallback_tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "output")) continue;
        const raw_name = tableEntryRaw(fallback_entries, table.index, "name") orelse continue;
        const name = unquoteToml(raw_name);
        if (name.len == 0 or outputTableByExactName(preferred_tables, preferred_entries, name) != null) continue;
        try writeConfiguredMonitor(json, fallback_entries, table.index, &.{}, null, "wm-output", name);
    }
    try json.endArray();
}

fn writeConfiguredMonitor(
    json: *std.json.Stringify,
    entries: []const config.Document.Entry,
    table_index: usize,
    fallback_entries: []const config.Document.Entry,
    fallback_table: ?usize,
    id_prefix: []const u8,
    name: []const u8,
) !void {
    const raw_position = tableEntryRaw(entries, table_index, "position") orelse if (fallback_table) |index| tableEntryRaw(fallback_entries, index, "position") else null;
    const position = if (raw_position) |raw| parsePosition(raw) else null;
    const raw_transform = tableEntryRaw(entries, table_index, "transform") orelse if (fallback_table) |index| tableEntryRaw(fallback_entries, index, "transform") else null;
    const transform = if (raw_transform) |raw| unquoteToml(raw) else "normal";
    const raw_mode = tableEntryRaw(entries, table_index, "mode") orelse if (fallback_table) |index| tableEntryRaw(fallback_entries, index, "mode") else null;
    const raw_mirror = tableEntryRaw(entries, table_index, "mirror_of") orelse if (fallback_table) |index| tableEntryRaw(fallback_entries, index, "mirror_of") else null;
    const dimensions = if (raw_mode) |raw| parseModeDimensions(unquoteToml(raw)) else null;
    const raw_scale = tableEntryRaw(entries, table_index, "scale") orelse if (fallback_table) |index| tableEntryRaw(fallback_entries, index, "scale") else null;
    const scale = if (raw_scale) |raw| std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t\r")) catch 1.0 else 1.0;
    var id_buffer: [40]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buffer, "{s}:{d}", .{ id_prefix, table_index });

    try json.beginObject();
    try field(json, "id", id);
    try field(json, "name", name);
    try field(json, "configured", true);
    try field(json, "inherited", std.mem.eql(u8, id_prefix, "wm-output"));
    try field(json, "positioned", position != null);
    if (position) |point| {
        try field(json, "x", point[0]);
        try field(json, "y", point[1]);
    }
    try field(json, "transform", transform);
    try field(json, "scale", scale);
    try field(json, "mirror_of", if (raw_mirror) |raw| unquoteToml(raw) else "");
    try field(json, "mirror_configured", raw_mirror != null);
    try field(json, "scale_configured", raw_scale != null);
    try field(json, "mode", if (raw_mode) |raw| unquoteToml(raw) else "");
    try field(json, "mode_inherited", tableEntryRaw(entries, table_index, "mode") == null and raw_mode != null or (std.mem.eql(u8, id_prefix, "wm-output") and raw_mode != null));
    if (dimensions) |size| {
        try field(json, "width", size[0]);
        try field(json, "height", size[1]);
    }
    try json.endObject();
}

fn outputTableByExactName(
    tables: []const config.Document.Table,
    entries: []const config.Document.Entry,
    name: []const u8,
) ?usize {
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "output")) continue;
        const raw_name = tableEntryRaw(entries, table.index, "name") orelse continue;
        if (std.mem.eql(u8, unquoteToml(raw_name), name)) return table.index;
    }
    return null;
}

fn hasLegacyDisplayPolicy(document: *const config.Document) bool {
    inline for (.{ "apply_on_start", "apply_on_reload", "fallback_profile", "identify_by", "rollback_seconds" }) |key| {
        if (document.getRaw("display", key) != null) return true;
    }
    const tables = document.tables(document.allocator) catch return false;
    defer document.allocator.free(tables);
    const entries = document.entries(document.allocator) catch return false;
    defer document.allocator.free(entries);
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "output")) continue;
        inline for (.{ "enabled", "mode", "scale", "transform", "position", "adaptive_sync", "fullscreen_only_adaptive_sync", "hdr", "hdr_level", "sdr_white_level", "auto_hdr", "auto_hdr_boost", "primary" }) |key| {
            if (tableEntryRaw(entries, table.index, key) != null) return true;
        }
    }
    return false;
}

fn writeCustomKeybinds(json: *std.json.Stringify, document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    try json.beginArray();
    for (entries) |entry| {
        if (entry.table_index >= tables.len or
            !std.mem.eql(u8, tables[entry.table_index].name, "keybinds.custom")) continue;
        var id_buffer: [40]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "custom:{d}", .{entry.index});
        try json.beginObject();
        try field(json, "id", id);
        try field(json, "chord", entry.key);
        try field(json, "command", unquoteToml(entry.value));
        try json.endObject();
    }
    try json.endArray();
}

fn writeSnapZones(json: *std.json.Stringify, document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    try json.beginArray();
    for (0..4) |index| {
        const name = [_]u8{@as(u8, 'a') + @as(u8, @intCast(index))};
        var canonical_buffer: [32]u8 = undefined;
        var legacy_buffer: [32]u8 = undefined;
        const canonical = try std.fmt.bufPrint(&canonical_buffer, "layout.snap-zone.{s}", .{&name});
        const legacy = try std.fmt.bufPrint(&legacy_buffer, "layout.snap_zone.{s}", .{&name});
        var table_index: ?usize = null;
        for (tables) |table| {
            if (!table.repeated and (std.mem.eql(u8, table.name, canonical) or std.mem.eql(u8, table.name, legacy))) table_index = table.index;
        }
        const x = if (table_index) |table| parseFinite(tableEntryRaw(entries, table, "x")) else null;
        const y = if (table_index) |table| parseFinite(tableEntryRaw(entries, table, "y")) else null;
        const width = if (table_index) |table| parseFinite(tableEntryRaw(entries, table, "width")) else null;
        const height = if (table_index) |table| parseFinite(tableEntryRaw(entries, table, "height")) else null;
        const complete = validSnapZone(x, y, width, height);
        try json.beginObject();
        try field(json, "id", &name);
        try field(json, "configured", table_index != null);
        try field(json, "complete", complete);
        try field(json, "x", x orelse 0);
        try field(json, "y", y orelse 0);
        try field(json, "width", width orelse 0);
        try field(json, "height", height orelse 0);
        try json.endObject();
    }
    try json.endArray();
}

const parseSnapTablePath = collections.parseSnapTablePath;

fn writeSnapLayouts(json: *std.json.Stringify, document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    var ids = std.ArrayList([]const u8).empty;
    defer ids.deinit(document.allocator);
    for (tables) |table| {
        if (table.repeated) continue;
        const path = parseSnapTablePath(table.name) orelse continue;
        var seen = false;
        for (ids.items) |id| if (std.mem.eql(u8, id, path.layout_id)) {
            seen = true;
            break;
        };
        if (!seen) try ids.append(document.allocator, path.layout_id);
    }

    try json.beginArray();
    for (ids.items) |layout_id| {
        var base_table: ?usize = null;
        for (tables) |table| {
            const path = parseSnapTablePath(table.name) orelse continue;
            if (path.zone_id == null and std.mem.eql(u8, path.layout_id, layout_id)) base_table = table.index;
        }
        const raw_name = if (base_table) |index| tableEntryRaw(entries, index, "name") else null;
        const padding = if (base_table) |index| std.fmt.parseInt(i64, std.mem.trim(u8, tableEntryRaw(entries, index, "padding") orelse "0", " \t\r"), 10) catch 0 else 0;
        try json.beginObject();
        try field(json, "id", layout_id);
        try field(json, "name", if (raw_name) |name| unquoteToml(name) else layout_id);
        try field(json, "padding", padding);
        try json.objectField("zones");
        try json.beginArray();
        for (tables) |table| {
            const path = parseSnapTablePath(table.name) orelse continue;
            const zone_id = path.zone_id orelse continue;
            if (!std.mem.eql(u8, path.layout_id, layout_id)) continue;
            const x = parseFinite(tableEntryRaw(entries, table.index, "x"));
            const y = parseFinite(tableEntryRaw(entries, table.index, "y"));
            const width = parseFinite(tableEntryRaw(entries, table.index, "width"));
            const height = parseFinite(tableEntryRaw(entries, table.index, "height"));
            try json.beginObject();
            try field(json, "id", zone_id);
            try field(json, "name", if (tableEntryRaw(entries, table.index, "name")) |name| unquoteToml(name) else zone_id);
            try field(json, "complete", validSnapZone(x, y, width, height));
            try field(json, "x", x orelse 0);
            try field(json, "y", y orelse 0);
            try field(json, "width", width orelse 0);
            try field(json, "height", height orelse 0);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
}

fn replaceSnapLayouts(
    allocator: Allocator,
    document: *config.Document,
    requested: []const Json,
    requested_default: []const u8,
) !void {
    if (requested.len > 8) return error.TooManySnapLayouts;
    for (requested, 0..) |raw_layout, layout_index| {
        if (raw_layout != .object) return error.InvalidSnapLayout;
        const id = jsonString(raw_layout.object.get("id")) orelse return error.InvalidSnapLayoutId;
        if (!validSnapId(id)) return error.InvalidSnapLayoutId;
        for (requested[0..layout_index]) |prior| {
            if (prior == .object and std.mem.eql(u8, jsonString(prior.object.get("id")) orelse "", id)) return error.DuplicateSnapLayoutId;
        }
        const zones = raw_layout.object.get("zones") orelse return error.InvalidSnapZones;
        if (zones != .array or zones.array.items.len > 16) return error.InvalidSnapZones;
        for (zones.array.items, 0..) |raw_zone, zone_index| {
            if (raw_zone != .object) return error.InvalidSnapZoneChange;
            const zone_id = jsonString(raw_zone.object.get("id")) orelse return error.InvalidSnapZoneId;
            if (!validSnapId(zone_id)) return error.InvalidSnapZoneId;
            for (zones.array.items[0..zone_index]) |prior| {
                if (prior == .object and std.mem.eql(u8, jsonString(prior.object.get("id")) orelse "", zone_id)) return error.DuplicateSnapZoneId;
            }
            if (!validSnapZone(
                jsonNumber(raw_zone.object.get("x") orelse return error.InvalidSnapZoneValue),
                jsonNumber(raw_zone.object.get("y") orelse return error.InvalidSnapZoneValue),
                jsonNumber(raw_zone.object.get("width") orelse return error.InvalidSnapZoneValue),
                jsonNumber(raw_zone.object.get("height") orelse return error.InvalidSnapZoneValue),
            )) return error.InvalidSnapZoneValue;
        }
    }
    if (requested.len != 0) {
        if (!validSnapId(requested_default)) return error.InvalidDefaultSnapLayout;
        var found_default = false;
        for (requested) |raw_layout| if (std.mem.eql(u8, jsonString(raw_layout.object.get("id")) orelse "", requested_default)) {
            found_default = true;
            break;
        };
        if (!found_default) return error.InvalidDefaultSnapLayout;
    }

    const old_tables = try document.tables(allocator);
    defer allocator.free(old_tables);
    var delete_indices = std.ArrayList(usize).empty;
    defer delete_indices.deinit(allocator);
    for (old_tables) |table| if (!table.repeated and parseSnapTablePath(table.name) != null) try delete_indices.append(allocator, table.index);
    var delete_index = delete_indices.items.len;
    while (delete_index > 0) {
        delete_index -= 1;
        try document.deleteTable(delete_indices.items[delete_index]);
    }

    if (requested.len == 0) {
        const tables = try document.tables(allocator);
        defer allocator.free(tables);
        for (tables) |table| {
            if (!table.repeated and std.mem.eql(u8, table.name, "layout")) {
                _ = try document.deleteTableEntry(table.index, "snap_layout");
                break;
            }
        }
        return;
    }
    const encoded_default = try jsonStringLiteral(allocator, requested_default);
    try document.setRaw("layout", "snap_layout", encoded_default);
    for (requested) |raw_layout| {
        const id = jsonString(raw_layout.object.get("id")).?;
        const name = jsonString(raw_layout.object.get("name")) orelse id;
        const padding = jsonInteger(raw_layout.object.get("padding") orelse .{ .integer = 0 }) orelse return error.InvalidSnapLayoutPadding;
        if (padding < 0 or padding > 512) return error.InvalidSnapLayoutPadding;
        const section = try std.fmt.allocPrint(allocator, "layout.snap-layout.{s}", .{id});
        const encoded_name = try jsonStringLiteral(allocator, name);
        try document.setRaw(section, "name", encoded_name);
        const encoded_padding = try std.fmt.allocPrint(allocator, "{d}", .{padding});
        try document.setRaw(section, "padding", encoded_padding);
        for (raw_layout.object.get("zones").?.array.items) |raw_zone| {
            const zone_id = jsonString(raw_zone.object.get("id")).?;
            const zone_name = jsonString(raw_zone.object.get("name")) orelse zone_id;
            const zone_section = try std.fmt.allocPrint(allocator, "layout.snap-layout.{s}.zone.{s}", .{ id, zone_id });
            const encoded_zone_name = try jsonStringLiteral(allocator, zone_name);
            try document.setRaw(zone_section, "name", encoded_zone_name);
            inline for (.{ "x", "y", "width", "height" }) |key| {
                const value = jsonNumber(raw_zone.object.get(key).?).?;
                const encoded = try std.fmt.allocPrint(allocator, "{d}", .{value});
                try document.setRaw(zone_section, key, encoded);
            }
        }
    }
}

const validSnapId = collections.validSnapId;

fn applySnapZoneChanges(allocator: Allocator, document: *config.Document, requested: []const Json) !void {
    for (requested) |raw_change| {
        if (raw_change != .object) return error.InvalidSnapZoneChange;
        const id = jsonString(raw_change.object.get("id")) orelse return error.InvalidSnapZoneId;
        if (id.len != 1 or id[0] < 'a' or id[0] > 'd') return error.InvalidSnapZoneId;
        const operation = jsonString(raw_change.object.get("op")) orelse "update";
        var canonical_buffer: [32]u8 = undefined;
        var legacy_buffer: [32]u8 = undefined;
        const canonical = try std.fmt.bufPrint(&canonical_buffer, "layout.snap-zone.{s}", .{id});
        const legacy = try std.fmt.bufPrint(&legacy_buffer, "layout.snap_zone.{s}", .{id});
        const aliases = &.{legacy};
        if (std.mem.eql(u8, operation, "delete")) {
            try deleteNamedSections(document, canonical, aliases);
            continue;
        }
        if (!std.mem.eql(u8, operation, "update")) return error.InvalidSnapZoneOperation;
        const x = jsonNumber(raw_change.object.get("x") orelse return error.InvalidSnapZoneValue) orelse return error.InvalidSnapZoneValue;
        const y = jsonNumber(raw_change.object.get("y") orelse return error.InvalidSnapZoneValue) orelse return error.InvalidSnapZoneValue;
        const width = jsonNumber(raw_change.object.get("width") orelse return error.InvalidSnapZoneValue) orelse return error.InvalidSnapZoneValue;
        const height = jsonNumber(raw_change.object.get("height") orelse return error.InvalidSnapZoneValue) orelse return error.InvalidSnapZoneValue;
        if (!validSnapZone(x, y, width, height)) return error.InvalidSnapZoneValue;
        inline for (.{ .{ "x", x }, .{ "y", y }, .{ "width", width }, .{ "height", height } }) |item| {
            const encoded = try std.fmt.allocPrint(allocator, "{d}", .{item[1]});
            try document.setRawAliases(canonical, aliases, item[0], encoded);
        }
    }
}

const parseFinite = collections.parseFinite;

const validSnapZone = collections.validSnapZone;

fn validateConfiguredSnapZones(document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    for (tables) |table| {
        if (table.repeated) continue;
        const legacy = std.mem.startsWith(u8, table.name, "layout.snap-zone.") or std.mem.startsWith(u8, table.name, "layout.snap_zone.");
        const named_zone = if (parseSnapTablePath(table.name)) |path| path.zone_id != null else false;
        if (!legacy and !named_zone) continue;
        if (!validSnapZone(
            parseFinite(tableEntryRaw(entries, table.index, "x")),
            parseFinite(tableEntryRaw(entries, table.index, "y")),
            parseFinite(tableEntryRaw(entries, table.index, "width")),
            parseFinite(tableEntryRaw(entries, table.index, "height")),
        )) return error.InvalidSnapZoneValue;
    }
}

fn deleteNamedSections(document: *config.Document, canonical: []const u8, aliases: []const []const u8) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var indices = std.ArrayList(usize).empty;
    defer indices.deinit(document.allocator);
    for (tables) |table| {
        if (table.index == 0 or table.repeated) continue;
        var matches = std.mem.eql(u8, table.name, canonical);
        for (aliases) |alias| if (std.mem.eql(u8, table.name, alias)) {
            matches = true;
            break;
        };
        if (matches) try indices.append(document.allocator, table.index);
    }
    var index = indices.items.len;
    while (index > 0) {
        index -= 1;
        try document.deleteTable(indices.items[index]);
    }
}

fn normalizeStackingSections(allocator: Allocator, document: *config.Document) !void {
    const stacking_field = schema.find("layout.options.float.placement").?;
    const tables = try document.tables(allocator);
    defer allocator.free(tables);
    const entries = try document.entries(allocator);
    defer allocator.free(entries);
    const Item = struct { key: []const u8, value: []const u8 };
    var effective = std.ArrayList(Item).empty;
    defer effective.deinit(allocator);
    for (tables) |table| {
        if (table.repeated) continue;
        var matches = std.mem.eql(u8, table.name, stacking_field.section);
        for (stacking_field.section_aliases) |alias| if (std.mem.eql(u8, table.name, alias)) {
            matches = true;
            break;
        };
        if (!matches) continue;
        for (entries) |entry| {
            if (entry.table_index != table.index) continue;
            var found = false;
            for (effective.items) |*item| if (std.mem.eql(u8, item.key, entry.key)) {
                item.value = try allocator.dupe(u8, entry.value);
                found = true;
                break;
            };
            if (!found) try effective.append(allocator, .{
                .key = try allocator.dupe(u8, entry.key),
                .value = try allocator.dupe(u8, entry.value),
            });
        }
    }
    if (effective.items.len == 0) return;
    try deleteNamedSections(document, stacking_field.section, stacking_field.section_aliases);
    const first = effective.items[0];
    const header = try std.fmt.allocPrint(allocator, "[{s}]", .{stacking_field.section});
    try document.appendTable(header, first.key, first.value);
    for (effective.items[1..]) |item| try document.setRaw(stacking_field.section, item.key, item.value);
}

const rule_keys = collections.rule_keys;

fn writeWindowRules(json: *std.json.Stringify, document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    try json.beginArray();
    var position: usize = 0;
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "window")) continue;
        var id_buffer: [40]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "rule:{d}", .{table.index});
        try json.beginObject();
        try field(json, "id", id);
        try field(json, "position", position);
        try json.objectField("values");
        try json.beginObject();
        for (entries) |entry| {
            if (entry.table_index != table.index) continue;
            try json.objectField(entry.key);
            try writeRuleJsonValue(json, entry.key, entry.value);
        }
        try json.endObject();
        try json.objectField("diagnostics");
        try json.beginArray();
        for (entries) |entry| {
            if (entry.table_index != table.index) continue;
            if (!ruleKnown(entry.key)) {
                try json.write(.{ .field = entry.key, .code = "unknown_field_preserved" });
                continue;
            }
            validateRuleRaw(entry.key, entry.value) catch {
                try json.write(.{ .field = entry.key, .code = "invalid_value" });
            };
        }
        try json.endArray();
        try json.endObject();
        position += 1;
    }
    try json.endArray();
}

fn writeRuleJsonValue(json: *std.json.Stringify, key: []const u8, raw: []const u8) !void {
    if (std.mem.eql(u8, key, "tag")) {
        var buffer: [128 * 1024]u8 = undefined;
        return json.write(try decodeRuleTag(raw, &buffer));
    }
    if (ruleBoolean(key)) {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), "true")) return json.write(true);
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), "false")) return json.write(false);
    }
    if (ruleInteger(key)) {
        if (std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t\r"), 10)) |value| return json.write(value) else |_| {}
    }
    if (ruleDouble(key)) {
        if (std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t\r"))) |value| {
            // Malformed source values still need a valid snapshot carrying
            // their diagnostics. JSON cannot represent NaN or infinity.
            if (std.math.isFinite(value)) return json.write(value);
        } else |_| {}
    }
    const text = if (std.mem.eql(u8, key, "layout")) schema.normalizeLayout(unquoteToml(raw)) else if (ruleKnown(key)) unquoteToml(raw) else raw;
    try json.write(if (std.mem.eql(u8, key, "matching")) collections.normalizeMatching(text) else text);
}

fn applyWindowRuleChanges(allocator: Allocator, document: *config.Document, requested: []const Json) !void {
    var move_change: ?Json = null;
    var non_move_count: usize = 0;
    for (requested) |change| {
        if (change != .object) return error.InvalidWindowRuleChange;
        const operation = jsonString(change.object.get("op")) orelse "update";
        if (std.mem.eql(u8, operation, "move")) move_change = change else non_move_count += 1;
    }
    if (move_change != null and (non_move_count > 0 or requested.len > 1)) return error.ConflictingRuleOperations;
    if (move_change) |change| {
        const table_index = try ruleTableFromId(document, jsonString(change.object.get("id")) orelse return error.InvalidWindowRuleId);
        const index_value = change.object.get("index");
        if (index_value != null and change.object.get("direction") != null) return error.InvalidWindowRuleMove;
        if (index_value) |value| {
            const index = jsonInteger(value) orelse return error.InvalidWindowRuleMove;
            if (index < 0) return error.InvalidWindowRuleMove;
            const move = try windowRuleIndexMove(document, table_index, std.math.cast(usize, index) orelse return error.InvalidWindowRuleMove);
            if (move) |m| try document.moveTable(table_index, m.target, m.after);
            return;
        }
        const direction = jsonInteger(change.object.get("direction")) orelse return error.InvalidWindowRuleMove;
        if (direction != -1 and direction != 1) return error.InvalidWindowRuleMove;
        const peer = try adjacentWindowRuleTable(document, table_index, direction);
        if (peer) |target| try document.moveTable(table_index, target, direction > 0);
        return;
    }

    // Updates do not alter table indices, so apply them before descending
    // deletes. Adds are appended last and receive IDs in the returned snapshot.
    for (requested) |change| {
        const operation = jsonString(change.object.get("op")) orelse "update";
        if (!std.mem.eql(u8, operation, "update")) continue;
        const table_index = try ruleTableFromId(document, jsonString(change.object.get("id")) orelse return error.InvalidWindowRuleId);
        const values = change.object.get("values") orelse return error.InvalidWindowRuleValues;
        if (values != .object) return error.InvalidWindowRuleValues;
        try applyRuleValues(allocator, document, table_index, values.object);
    }

    var deletes = std.ArrayList(usize).empty;
    defer deletes.deinit(allocator);
    for (requested) |change| {
        const operation = jsonString(change.object.get("op")) orelse "update";
        if (std.mem.eql(u8, operation, "delete")) {
            try deletes.append(allocator, try ruleTableFromId(document, jsonString(change.object.get("id")) orelse return error.InvalidWindowRuleId));
        } else if (!std.mem.eql(u8, operation, "update") and !std.mem.eql(u8, operation, "add")) {
            return error.InvalidWindowRuleOperation;
        }
    }
    std.mem.sort(usize, deletes.items, {}, std.sort.desc(usize));
    for (deletes.items) |table_index| try document.deleteTable(table_index);

    for (requested) |change| {
        const operation = jsonString(change.object.get("op")) orelse "update";
        if (!std.mem.eql(u8, operation, "add")) continue;
        const values = change.object.get("values") orelse return error.InvalidWindowRuleValues;
        if (values != .object or values.object.count() == 0) return error.InvalidWindowRuleValues;
        var iterator = values.object.iterator();
        var first_key: ?[]const u8 = null;
        var first_value: ?Json = null;
        while (iterator.next()) |entry| {
            if (!ruleKnown(entry.key_ptr.*)) return error.InvalidWindowRuleKey;
            if (entry.value_ptr.* == .null or (jsonEmptyString(entry.value_ptr.*) and !std.mem.eql(u8, entry.key_ptr.*, "tag"))) continue;
            first_key = entry.key_ptr.*;
            first_value = entry.value_ptr.*;
            break;
        }
        const key = first_key orelse return error.InvalidWindowRuleValues;
        const first_encoded = try encodeRuleValue(allocator, key, first_value.?);
        const header = "[[window]]";
        try document.appendTable(header, key, first_encoded);
        const table_index = try lastWindowRuleTable(document);
        iterator = values.object.iterator();
        while (iterator.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) continue;
            if (!ruleKnown(entry.key_ptr.*) or entry.value_ptr.* == .null or (jsonEmptyString(entry.value_ptr.*) and !std.mem.eql(u8, entry.key_ptr.*, "tag"))) continue;
            const encoded = try encodeRuleValue(allocator, entry.key_ptr.*, entry.value_ptr.*);
            try setTableRaw(document, table_index, entry.key_ptr.*, encoded);
        }
    }
    try validateWindowRules(document);
}

fn applyRuleValues(allocator: Allocator, document: *config.Document, table_index: usize, values: std.json.ObjectMap) !void {
    var iterator = values.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!ruleKnown(key)) return error.InvalidWindowRuleKey;
        if (entry.value_ptr.* == .null or (jsonEmptyString(entry.value_ptr.*) and !std.mem.eql(u8, entry.key_ptr.*, "tag"))) {
            _ = try document.deleteTableEntry(table_index, key);
        } else {
            const encoded = try encodeRuleValue(allocator, key, entry.value_ptr.*);
            try setTableRaw(document, table_index, key, encoded);
        }
    }
}

fn jsonEmptyString(value: Json) bool {
    return value == .string and value.string.len == 0;
}

fn encodeRuleValue(allocator: Allocator, key: []const u8, value: Json) ![]const u8 {
    if (ruleBoolean(key)) {
        const actual = jsonBool(value) orelse return error.InvalidWindowRuleValue;
        return if (actual) "true" else "false";
    }
    if (ruleInteger(key)) {
        const actual = jsonInteger(value) orelse return error.InvalidWindowRuleValue;
        if ((std.mem.eql(u8, key, "workspace") and (actual < 1 or actual > std.math.maxInt(u32))) or
            (std.mem.eql(u8, key, "scrolling_index") and (actual < 1 or actual > std.math.maxInt(u32))) or
            ((std.mem.eql(u8, key, "width") or std.mem.eql(u8, key, "height")) and (actual < 1 or actual > 100_000)) or
            ((std.mem.eql(u8, key, "x") or std.mem.eql(u8, key, "y")) and (actual < -100_000 or actual > 100_000))) return error.InvalidWindowRuleValue;
        return std.fmt.allocPrint(allocator, "{d}", .{actual});
    }
    if (ruleDouble(key)) {
        const actual = jsonNumber(value) orelse return error.InvalidWindowRuleValue;
        if (!std.math.isFinite(actual) or
            (std.mem.eql(u8, key, "scale") and (actual <= 0 or actual > 16)) or
            (std.mem.eql(u8, key, "scrolling_width") and (actual <= 0 or actual > 1)) or
            (std.mem.eql(u8, key, "opacity") and (actual < 0 or actual > 1))) return error.InvalidWindowRuleValue;
        return std.fmt.allocPrint(allocator, "{d}", .{actual});
    }
    var text = jsonString(value) orelse return error.InvalidWindowRuleValue;
    if (text.len > 1024) return error.InvalidWindowRuleValue;
    if (std.mem.eql(u8, key, "layout")) text = schema.normalizeLayout(text);
    if (std.mem.eql(u8, key, "matching")) text = collections.normalizeMatching(text);
    if (!validRuleText(key, text)) return error.InvalidWindowRuleValue;
    return jsonStringLiteral(allocator, text);
}

fn validateWindowRules(document: *const config.Document) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "window")) continue;
        try collections.validateRuleScope(entries, table.index);
        var matcher = false;
        for (entries) |entry| {
            if (entry.table_index != table.index) continue;
            if (ruleKnown(entry.key)) try validateRuleRaw(entry.key, entry.value);
            if ((std.mem.eql(u8, entry.key, "app_id") or std.mem.eql(u8, entry.key, "class") or std.mem.eql(u8, entry.key, "title") or std.mem.eql(u8, entry.key, "content_type") or std.mem.eql(u8, entry.key, "window_type") or std.mem.eql(u8, entry.key, "tag")) and (unquoteToml(entry.value).len > 0 or std.mem.eql(u8, entry.key, "tag"))) matcher = true;
        }
        if (!matcher) return error.WindowRuleMissingMatcher;
    }
}

fn ruleTableFromId(document: *const config.Document, id: []const u8) !usize {
    if (!std.mem.startsWith(u8, id, "rule:")) return error.InvalidWindowRuleId;
    const wanted = std.fmt.parseInt(usize, id["rule:".len..], 10) catch return error.InvalidWindowRuleId;
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    for (tables) |table| if (table.index == wanted and table.repeated and std.mem.eql(u8, table.name, "window")) return wanted;
    return error.UnknownWindowRule;
}

fn lastWindowRuleTable(document: *const config.Document) !usize {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var result: ?usize = null;
    for (tables) |table| {
        if (table.repeated and std.mem.eql(u8, table.name, "window")) result = table.index;
    }
    return result orelse error.UnknownWindowRule;
}

fn adjacentWindowRuleTable(document: *const config.Document, wanted: usize, direction: i64) !?usize {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var previous: ?usize = null;
    var seen = false;
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "window")) continue;
        if (direction < 0 and table.index == wanted) return previous;
        if (seen) return table.index;
        if (table.index == wanted) seen = true;
        previous = table.index;
    }
    return null;
}

// Rule-list positions are not table indices; enumerate repeated [[window]]
// tables in document order. Null means the rule already sits at the position.
fn windowRuleIndexMove(document: *const config.Document, wanted: usize, position: usize) !?struct { target: usize, after: bool } {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var source: ?usize = null;
    var target: ?usize = null;
    var count: usize = 0;
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "window")) continue;
        if (table.index == wanted) source = count;
        if (count == position) target = table.index;
        count += 1;
    }
    if (position >= count) return error.InvalidWindowRuleMove;
    const current = source orelse return error.UnknownWindowRule;
    if (position == current) return null;
    return .{ .target = target.?, .after = position > current };
}

const ruleKnown = collections.ruleKnown;

const ruleBoolean = collections.ruleBoolean;

const ruleInteger = collections.ruleInteger;

const ruleDouble = collections.ruleDouble;

const decodeRuleTag = collections.decodeRuleTag;

const validateRuleRaw = collections.validateRuleRaw;

const validRuleText = collections.validRuleText;

const validRuleSize = collections.validRuleSize;

fn valueIn(value: []const u8, options: []const []const u8) bool {
    for (options) |option_value| if (std.mem.eql(u8, value, option_value)) return true;
    return false;
}

const CustomKeybindChange = struct {
    operation: enum { update, delete },
    entry_index: usize,
    table_index: usize,
    old_chord: []const u8 = "",
    chord: []const u8,
    command: []const u8,
};

const NewCustomKeybind = struct { chord: []const u8, command: []const u8 };

fn applyCustomKeybindChanges(
    allocator: Allocator,
    document: *config.Document,
    requested: []const Json,
) !void {
    const tables = try document.tables(allocator);
    defer allocator.free(tables);
    const entries = try document.entries(allocator);
    defer allocator.free(entries);
    var changes = std.ArrayList(CustomKeybindChange).empty;
    defer changes.deinit(allocator);
    var additions = std.ArrayList(NewCustomKeybind).empty;
    defer additions.deinit(allocator);
    var claimed = std.StringHashMap(void).init(allocator);
    defer claimed.deinit();

    for (requested) |raw_change| {
        if (raw_change != .object) return error.InvalidCustomKeybindChange;
        const operation = jsonString(raw_change.object.get("op")) orelse "update";
        if (std.mem.eql(u8, operation, "add")) {
            const chord = jsonString(raw_change.object.get("chord")) orelse return error.InvalidCustomKeybindChord;
            const command = jsonString(raw_change.object.get("command")) orelse return error.InvalidCustomKeybindCommand;
            try validateCustomKeybind(chord, command);
            try additions.append(allocator, .{ .chord = chord, .command = command });
            continue;
        }
        const id = jsonString(raw_change.object.get("id")) orelse return error.InvalidCustomKeybindId;
        if (!std.mem.startsWith(u8, id, "custom:")) return error.InvalidCustomKeybindId;
        const entry_index = std.fmt.parseInt(usize, id["custom:".len..], 10) catch return error.InvalidCustomKeybindId;
        var found: ?config.Document.Entry = null;
        for (entries) |entry| if (entry.index == entry_index) {
            found = entry;
            break;
        };
        const entry = found orelse return error.UnknownCustomKeybind;
        if (entry.table_index >= tables.len or
            !std.mem.eql(u8, tables[entry.table_index].name, "keybinds.custom"))
            return error.UnknownCustomKeybind;
        if (std.mem.eql(u8, operation, "delete")) {
            try changes.append(allocator, .{
                .operation = .delete,
                .entry_index = entry_index,
                .table_index = entry.table_index,
                .chord = "",
                .command = "",
            });
            continue;
        }
        if (!std.mem.eql(u8, operation, "update")) return error.InvalidCustomKeybindChange;
        const chord = jsonString(raw_change.object.get("chord")) orelse return error.InvalidCustomKeybindChord;
        const command = jsonString(raw_change.object.get("command")) orelse return error.InvalidCustomKeybindCommand;
        try validateCustomKeybind(chord, command);
        try changes.append(allocator, .{
            .operation = .update,
            .entry_index = entry_index,
            .table_index = entry.table_index,
            .old_chord = try allocator.dupe(u8, entry.key),
            .chord = chord,
            .command = command,
        });
    }

    // Validate the final custom chord set before changing the document.
    for (entries) |entry| {
        if (entry.table_index >= tables.len or !std.mem.eql(u8, tables[entry.table_index].name, "keybinds.custom")) continue;
        var replacement: ?[]const u8 = null;
        var removed = false;
        for (changes.items) |change| if (change.entry_index == entry.index) {
            removed = change.operation == .delete;
            if (!removed) replacement = change.chord;
        };
        if (!removed) {
            const chord = replacement orelse entry.key;
            if (try chordConfiguredInBuiltins(document, chord)) return error.DuplicateCustomKeybind;
            if (claimed.contains(chord)) return error.DuplicateCustomKeybind;
            try claimed.put(chord, {});
        }
    }
    for (additions.items) |addition| {
        if (try chordConfiguredInBuiltins(document, addition.chord)) return error.DuplicateCustomKeybind;
        if (claimed.contains(addition.chord)) return error.DuplicateCustomKeybind;
        try claimed.put(addition.chord, {});
    }
    std.mem.sort(CustomKeybindChange, changes.items, {}, struct {
        fn lessThan(_: void, left: CustomKeybindChange, right: CustomKeybindChange) bool {
            return left.entry_index > right.entry_index;
        }
    }.lessThan);
    for (changes.items) |change| {
        if (change.operation == .delete) {
            try document.deleteEntry(change.entry_index);
            continue;
        }
        const encoded_command = try jsonStringLiteral(allocator, change.command);
        if (std.mem.eql(u8, change.old_chord, change.chord)) {
            try document.setEntryRaw(change.entry_index, encoded_command);
        } else {
            try document.deleteEntry(change.entry_index);
            const encoded_chord = try jsonStringLiteral(allocator, change.chord);
            try document.addToTable(change.table_index, encoded_chord, encoded_command);
        }
    }
    if (additions.items.len > 0) {
        var table_index = try customKeybindTable(document);
        for (additions.items) |addition| {
            const encoded_chord = try jsonStringLiteral(allocator, addition.chord);
            const encoded_command = try jsonStringLiteral(allocator, addition.command);
            if (table_index) |table| {
                try document.addToTable(table, encoded_chord, encoded_command);
            } else {
                try document.appendTable("[keybinds.custom]", encoded_chord, encoded_command);
                table_index = try customKeybindTable(document);
            }
        }
    }
}

fn validateCustomKeybind(chord: []const u8, command: []const u8) !void {
    if (chord.len == 0 or chord.len > 128) return error.InvalidCustomKeybindChord;
    if (command.len == 0 or command.len > 1024) return error.InvalidCustomKeybindCommand;
}

fn customKeybindTable(document: *const config.Document) !?usize {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var result: ?usize = null;
    for (tables) |table| {
        if (!table.repeated and std.mem.eql(u8, table.name, "keybinds.custom")) result = table.index;
    }
    return result;
}

fn chordConfiguredInBuiltins(document: *const config.Document, chord: []const u8) !bool {
    for (&schema.fields) |*schema_field| {
        if (schema_field.category != .keybinds or !std.mem.eql(u8, schema_field.section, "keybinds")) continue;
        const raw = document.getRaw("keybinds", schema_field.key) orelse schema_field.default_raw;
        if (rawStringListContains(raw, chord)) return true;
    }
    return false;
}

fn rawStringListContains(raw_value: []const u8, wanted: []const u8) bool {
    const raw = std.mem.trim(u8, raw_value, " \t\r");
    if (raw.len == 0) return false;
    if (raw[0] != '[') return std.mem.eql(u8, unquoteToml(raw), wanted);
    if (raw.len < 2 or raw[raw.len - 1] != ']') return false;
    var items = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
    while (items.next()) |item| if (std.mem.eql(u8, unquoteToml(std.mem.trim(u8, item, " \t\r")), wanted)) return true;
    return false;
}

fn applyMonitorChanges(
    allocator: Allocator,
    document: *config.Document,
    legacy: *const config.Document,
    monitor_changes: []const Json,
) !void {
    for (monitor_changes) |change| {
        if (change != .object) return error.InvalidMonitorChange;
        for (change.object.keys()) |key| {
            inline for (.{ "id", "name", "x", "y", "transform", "mirror_of", "mode", "scale", "adaptive_sync", "fullscreen_only_adaptive_sync" }) |allowed| {
                if (std.mem.eql(u8, key, allowed)) break;
            } else return error.InvalidMonitorChange;
        }
        const id = jsonString(change.object.get("id")) orelse return error.MissingMonitorId;
        const name = jsonString(change.object.get("name")) orelse return error.MissingMonitorName;
        if (name.len == 0 or name.len > 128) return error.InvalidMonitorName;
        const x = jsonInteger(change.object.get("x")) orelse return error.InvalidMonitorPosition;
        const y = jsonInteger(change.object.get("y")) orelse return error.InvalidMonitorPosition;
        if (x < -100_000 or x > 100_000 or y < -100_000 or y > 100_000) return error.InvalidMonitorPosition;
        const transform = jsonString(change.object.get("transform")) orelse return error.InvalidMonitorTransform;
        if (!validMonitorTransform(transform)) return error.InvalidMonitorTransform;

        const mirror = if (change.object.get("mirror_of")) |value| jsonString(value) orelse return error.InvalidMonitorChange else null;
        if (mirror) |value| {
            if (value.len > 128 or std.mem.indexOfAny(u8, value, "*?\n\r") != null or std.mem.eql(u8, value, name)) return error.InvalidMonitorChange;
        }
        const mode = if (change.object.get("mode")) |value| jsonString(value) orelse return error.InvalidMonitorMode else null;
        if (mode) |value| if (!validMonitorMode(value)) return error.InvalidMonitorMode;
        const scale = if (change.object.get("scale")) |value| jsonNumber(value) orelse return error.InvalidMonitorScale else null;
        if (scale) |value| if (!std.math.isFinite(value) or value <= 0 or value > 8) return error.InvalidMonitorScale;

        inline for (.{ "adaptive_sync", "fullscreen_only_adaptive_sync" }) |key| {
            if (change.object.get(key)) |value| if (value != .bool) return error.InvalidMonitorChange;
        }
        var table_index: ?usize = null;
        if (std.mem.startsWith(u8, id, "output:")) {
            table_index = std.fmt.parseInt(usize, id["output:".len..], 10) catch return error.InvalidMonitorId;
            if (!isOutputTable(document, table_index.?)) return error.UnknownMonitor;
        } else if (std.mem.startsWith(u8, id, "wm-output:")) {
            const legacy_index = std.fmt.parseInt(usize, id["wm-output:".len..], 10) catch return error.InvalidMonitorId;
            if (!isOutputTable(legacy, legacy_index)) return error.UnknownMonitor;
            table_index = try outputTableByName(document, name);
            if (table_index == null) {
                const encoded_name = try jsonStringLiteral(allocator, name);
                try document.appendTable("[[output]]", "name", encoded_name);
                table_index = try lastOutputTable(document);
            }
        } else if (std.mem.startsWith(u8, id, "live:")) {
            if (!std.mem.eql(u8, id["live:".len..], name)) return error.InvalidMonitorId;
            table_index = try outputTableByName(document, name);
            if (table_index == null) {
                const encoded_name = try jsonStringLiteral(allocator, name);
                try document.appendTable("[[output]]", "name", encoded_name);
                table_index = try lastOutputTable(document);
            }
        } else return error.InvalidMonitorId;

        inline for (.{ "adaptive_sync", "fullscreen_only_adaptive_sync" }) |key| {
            if (change.object.get(key)) |value| try setTableRaw(document, table_index.?, key, if (value.bool) "true" else "false");
        }
        if (mirror) |value| try setTableRaw(document, table_index.?, "mirror_of", try jsonStringLiteral(allocator, value));
        const encoded_position = try std.fmt.allocPrint(allocator, "[{d}, {d}]", .{ x, y });
        const encoded_transform = try jsonStringLiteral(allocator, transform);
        try setTableRaw(document, table_index.?, "position", encoded_position);
        try setTableRaw(document, table_index.?, "transform", encoded_transform);
        if (scale) |value| try setTableRaw(document, table_index.?, "scale", try std.fmt.allocPrint(allocator, "{d}", .{value}));
        if (mode) |value| {
            const encoded_mode = try jsonStringLiteral(allocator, value);
            try setTableRaw(document, table_index.?, "mode", encoded_mode);
        }
    }
}

fn tableEntryRaw(entries: []const config.Document.Entry, table_index: usize, key: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    for (entries) |entry| {
        if (entry.table_index == table_index and std.mem.eql(u8, entry.key, key)) result = entry.value;
    }
    return result;
}

fn isOutputTable(document: *const config.Document, wanted: usize) bool {
    const tables = document.tables(document.allocator) catch return false;
    defer document.allocator.free(tables);
    for (tables) |table| {
        if (table.index == wanted) return table.repeated and std.mem.eql(u8, table.name, "output");
    }
    return false;
}

fn outputTableByName(document: *const config.Document, name: []const u8) !?usize {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    for (tables) |table| {
        if (!table.repeated or !std.mem.eql(u8, table.name, "output")) continue;
        const raw = tableEntryRaw(entries, table.index, "name") orelse continue;
        if (std.mem.eql(u8, unquoteToml(raw), name)) return table.index;
    }
    return null;
}

fn lastOutputTable(document: *const config.Document) !usize {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    var result: ?usize = null;
    for (tables) |table| {
        if (table.repeated and std.mem.eql(u8, table.name, "output")) result = table.index;
    }
    return result orelse error.UnknownMonitor;
}

fn setTableRaw(document: *config.Document, table_index: usize, key: []const u8, encoded: []const u8) !void {
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    var entry_index: ?usize = null;
    for (entries) |entry| {
        if (entry.table_index == table_index and std.mem.eql(u8, entry.key, key)) entry_index = entry.index;
    }
    if (entry_index) |wanted| {
        try document.setEntryRaw(wanted, encoded);
    } else {
        try document.addToTable(table_index, key, encoded);
    }
}

fn parsePosition(raw_value: []const u8) ?[2]i64 {
    const value = std.mem.trim(u8, raw_value, " \t\r");
    if (value.len < 5 or value[0] != '[' or value[value.len - 1] != ']') return null;
    const comma = std.mem.indexOfScalar(u8, value, ',') orelse return null;
    return .{
        std.fmt.parseInt(i64, std.mem.trim(u8, value[1..comma], " \t"), 10) catch return null,
        std.fmt.parseInt(i64, std.mem.trim(u8, value[comma + 1 .. value.len - 1], " \t"), 10) catch return null,
    };
}

// The compositor accepts WxH or WxH@Hz. Bound values before its conversion
// to integer millihertz and reject malformed strings before touching a file.
fn validMonitorMode(value: []const u8) bool {
    const dimensions = parseModeDimensions(value) orelse return false;
    if (dimensions[0] > 100_000 or dimensions[1] > 100_000) return false;
    if (std.mem.indexOfScalar(u8, value, '@')) |at| {
        const hz = std.fmt.parseFloat(f64, value[at + 1 ..]) catch return false;
        return std.math.isFinite(hz) and hz >= 0.001 and hz <= 1000;
    }
    return true;
}

fn writeLiveOutputs(io: std.Io, json: *std.json.Stringify, allocator: Allocator) !void {
    const process_allocator = std.heap.c_allocator;
    const result = @import("commands.zig").run(process_allocator, io, .{
        .argv = &.{ "aqueousctl", "outputs", "--json" },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return json.write([_]Json{});
    defer process_allocator.free(result.stdout);
    defer process_allocator.free(result.stderr);
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!success) return json.write([_]Json{});
    var parsed = std.json.parseFromSlice(Json, allocator, result.stdout, .{}) catch return json.write([_]Json{});
    defer parsed.deinit();
    if (parsed.value != .array) return json.write([_]Json{});
    try json.write(parsed.value);
}

fn parseModeDimensions(value: []const u8) ?[2]i64 {
    const x = std.mem.indexOfScalar(u8, value, 'x') orelse return null;
    const at = std.mem.indexOfScalarPos(u8, value, x + 1, '@') orelse value.len;
    const width = std.fmt.parseInt(i64, value[0..x], 10) catch return null;
    const height = std.fmt.parseInt(i64, value[x + 1 .. at], 10) catch return null;
    if (width <= 0 or height <= 0) return null;
    return .{ width, height };
}

fn validMonitorTransform(value: []const u8) bool {
    const transforms = [_][]const u8{
        "normal", "90", "180", "270", "flipped", "flipped-90", "flipped-180", "flipped-270",
    };
    for (transforms) |transform| if (std.mem.eql(u8, value, transform)) return true;
    return false;
}

fn encodeTomlValue(allocator: Allocator, schema_field: *const schema.Field, value: Json) ![]const u8 {
    switch (schema_field.kind) {
        .boolean => {
            const boolean = jsonBool(value) orelse return error.InvalidBoolean;
            return if (boolean) "true" else "false";
        },
        .integer => {
            const integer = jsonInteger(value) orelse return error.InvalidInteger;
            const number: f64 = @floatFromInt(integer);
            try validateRange(schema_field, number);
            return std.fmt.allocPrint(allocator, "{d}", .{integer});
        },
        .double => {
            const number: ?f64 = if (schema_field.removable) switch (value) {
                .integer => |integer| @as(f64, @floatFromInt(integer)),
                .float => |number| number,
                .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
                else => null,
            } else jsonNumber(value);
            const actual = number orelse return error.InvalidNumber;
            try validateRange(schema_field, actual);
            return std.fmt.allocPrint(allocator, "{d}", .{actual});
        },
        .string => {
            const text = jsonString(value) orelse return error.InvalidString;
            if (std.mem.eql(u8, schema_field.id, "bell.sound_file")) try validateBellPath(text);
            return try jsonStringLiteral(allocator, text);
        },
        .string_list => return try encodeStringList(allocator, value),
        .select => {
            const raw_text = jsonString(value) orelse return error.InvalidSelection;
            const text = schema.normalizeLayout(raw_text);
            var valid = false;
            for (schema_field.options) |option_value| {
                if (std.mem.eql(u8, option_value, text)) {
                    valid = true;
                    break;
                }
            }
            if (!valid) return error.InvalidSelection;
            return try jsonStringLiteral(allocator, text);
        },
        .color => {
            const text = jsonString(value) orelse return error.InvalidColor;
            const color = parseTypedColor(text) orelse return error.InvalidColor;
            return std.fmt.allocPrint(allocator, "0x{X:0>8}", .{color});
        },
    }
}

fn encodeStringList(allocator: Allocator, value: Json) ![]const u8 {
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);
    try result.append(allocator, '[');
    var count: usize = 0;
    switch (value) {
        .array => |items| for (items.items) |item| {
            const text = jsonString(item) orelse return error.InvalidStringList;
            const trimmed = std.mem.trim(u8, text, " \t\r");
            if (trimmed.len == 0) continue;
            if (count > 0) try result.appendSlice(allocator, ", ");
            const encoded = try jsonStringLiteral(allocator, trimmed);
            try result.appendSlice(allocator, encoded);
            count += 1;
        },
        .string => |text| {
            var parts = std.mem.splitScalar(u8, text, ',');
            while (parts.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t\r");
                if (trimmed.len == 0) continue;
                if (count > 0) try result.appendSlice(allocator, ", ");
                const encoded = try jsonStringLiteral(allocator, trimmed);
                try result.appendSlice(allocator, encoded);
                count += 1;
            }
        },
        else => return error.InvalidStringList,
    }
    try result.append(allocator, ']');
    return result.toOwnedSlice(allocator);
}

fn decodeBellPath(raw: []const u8, buffer: []u8) ![]const u8 {
    const value = std.mem.trim(u8, raw, " \t\r");
    if (value.len >= 2 and value[0] == '"') {
        var allocator = std.heap.FixedBufferAllocator.init(buffer);
        return std.json.parseFromSliceLeaky([]const u8, allocator.allocator(), value, .{}) catch error.InvalidBellPath;
    }
    return unquoteToml(value);
}

fn validateBellPath(value: []const u8) !void {
    if (value.len >= 4096 or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidBellPath;
}

fn validateRange(schema_field: *const schema.Field, value: f64) !void {
    if (!std.math.isFinite(value)) return error.InvalidNumber;
    if (std.mem.eql(u8, schema_field.key, "single_window_aspect_ratio") and value <= 0) return error.ValueTooSmall;
    if (schema_field.min) |minimum| if (value < minimum) return error.ValueTooSmall;
    if (schema_field.max) |maximum| if (value > maximum) return error.ValueTooLarge;
    if (schema_field.max_exclusive) |maximum| if (value >= maximum) return error.ValueTooLarge;
}

fn validateKnownFields(files: *const config.ConfigFiles) !void {
    for (&schema.fields) |*schema_field| {
        if (schema_field.removable) {
            if (schema_field.file == .input) {
                try validateRemovableFieldInFile(&files.items[@backingInt(schema.FileId.wm)].document, schema_field);
                if (schema.isRotationField(schema_field)) {
                    try validateRemovableFieldInFile(&files.items[@backingInt(schema.FileId.layout)].document, schema_field);
                }
                try validateRemovableFieldInFile(&files.items[@backingInt(schema.FileId.input)].document, schema_field);
            } else {
                try validateRemovableFieldInFile(&files.items[@backingInt(schema_field.file)].document, schema_field);
            }
            continue;
        }
        const raw = (resolveFieldRaw(&files.items[@backingInt(schema_field.file)].document, schema_field) orelse continue).value;
        try validateFieldRaw(schema_field, raw);
    }
}

fn validateRemovableFieldInFile(document: *const config.Document, schema_field: *const schema.Field) !void {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    for (entries) |entry| {
        if (entry.table_index >= tables.len) continue;
        if (!schema.fieldSectionMatches(schema_field, tables[entry.table_index].name)) continue;
        if (!schema.fieldKeyMatches(schema_field, entry.key)) continue;
        try validateFieldRaw(schema_field, entry.value);
    }
}

fn validateFieldRaw(schema_field: *const schema.Field, raw: []const u8) !void {
    switch (schema_field.kind) {
        .boolean => if (!std.mem.eql(u8, raw, "true") and !std.mem.eql(u8, raw, "false")) return error.InvalidBoolean,
        .integer => {
            const value = std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t\r"), 10) catch return error.InvalidInteger;
            try validateRange(schema_field, @floatFromInt(value));
        },
        .double => {
            const value = std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t\r")) catch return error.InvalidNumber;
            try validateRange(schema_field, value);
        },
        .select => {
            const text = schema.normalizeLayout(unquoteToml(raw));
            var valid = false;
            for (schema_field.options) |option_value| if (std.mem.eql(u8, text, option_value)) {
                valid = true;
                break;
            };
            if (!valid) return error.InvalidSelection;
        },
        .color => if (!validColor(std.mem.trim(u8, raw, " \t\r"))) return error.InvalidColor,
        .string => if (std.mem.eql(u8, schema_field.id, "bell.sound_file")) {
            var buffer: [8192]u8 = undefined;
            try validateBellPath(try decodeBellPath(raw, &buffer));
        },
        .string_list => {
            var buffer: [256]u8 = undefined;
            var sink: std.Io.Writer.Discarding = .init(&buffer);
            var json: std.json.Stringify = .{ .writer = &sink.writer };
            try writeStringList(&json, raw);
        },
    }
}

const FieldRaw = struct {
    section: []const u8,
    value: []const u8,
    entry_index: ?usize = null,
};

fn isSingleWindowField(schema_field: *const schema.Field) bool {
    return schema_field.file == .layout and (std.mem.eql(u8, schema_field.key, "center_single_window") or
        std.mem.eql(u8, schema_field.key, "single_window_aspect_ratio"));
}

/// Resolve the last valid rotation assignment in one document. The compositor
/// ignores malformed values instead of letting them erase an earlier valid value.
fn resolveValidRotationFieldRaw(document: *const config.Document, schema_field: *const schema.Field) ?FieldRaw {
    const tables = document.tables(document.allocator) catch return null;
    defer document.allocator.free(tables);
    const entries = document.entries(document.allocator) catch return null;
    defer document.allocator.free(entries);
    var result: ?FieldRaw = null;
    for (entries) |entry| {
        if (entry.table_index >= tables.len) continue;
        if (!schema.fieldSectionMatches(schema_field, tables[entry.table_index].name)) continue;
        if (!schema.fieldKeyMatches(schema_field, entry.key)) continue;
        validateFieldRaw(schema_field, entry.value) catch continue;
        result = .{ .section = tables[entry.table_index].name, .value = entry.value, .entry_index = entry.index };
    }
    return result;
}

fn resolveFieldRaw(document: *const config.Document, schema_field: *const schema.Field) ?FieldRaw {
    if (schema_field.removable) {
        const tables = document.tables(document.allocator) catch return null;
        defer document.allocator.free(tables);
        const entries = document.entries(document.allocator) catch return null;
        defer document.allocator.free(entries);
        var result: ?FieldRaw = null;
        for (entries) |entry| {
            if (entry.table_index >= tables.len) continue;
            if (!schema.fieldSectionMatches(schema_field, tables[entry.table_index].name)) continue;
            if (!schema.fieldKeyMatches(schema_field, entry.key)) continue;
            result = .{ .section = tables[entry.table_index].name, .value = entry.value, .entry_index = entry.index };
        }
        return result;
    }
    if (schema_field.section_aliases.len > 0) {
        const resolved = document.getRawAliases(schema_field.section, schema_field.section_aliases, schema_field.key) orelse return null;
        return .{ .section = resolved.section, .value = resolved.value };
    }
    const value = document.getRaw(schema_field.section, schema_field.key) orelse return null;
    return .{ .section = schema_field.section, .value = value };
}

fn unsetFieldRaw(document: *config.Document, schema_field: *const schema.Field) !bool {
    const tables = try document.tables(document.allocator);
    defer document.allocator.free(tables);
    const entries = try document.entries(document.allocator);
    defer document.allocator.free(entries);
    var matching: std.ArrayList(usize) = .empty;
    defer matching.deinit(document.allocator);
    for (entries) |entry| {
        if (entry.table_index >= tables.len) continue;
        if (!schema.fieldSectionMatches(schema_field, tables[entry.table_index].name)) continue;
        if (!schema.fieldKeyMatches(schema_field, entry.key)) continue;
        try matching.append(document.allocator, entry.index);
    }
    // Entry metadata borrows the document source. Collect indices before the
    // first deletion invalidates those slices, then delete backwards so the
    // remaining indices stay stable.
    var index = matching.items.len;
    while (index > 0) {
        index -= 1;
        try document.deleteEntry(matching.items[index]);
    }
    return matching.items.len != 0;
}

fn setFieldRaw(document: *config.Document, schema_field: *const schema.Field, encoded: []const u8) !void {
    if (schema_field.removable) {
        if (resolveFieldRaw(document, schema_field)) |resolved| {
            if (resolved.entry_index) |entry_index| return document.setEntryRaw(entry_index, encoded);
        }
    }
    if (schema_field.section_aliases.len > 0) {
        return document.setRawAliases(schema_field.section, schema_field.section_aliases, schema_field.key, encoded);
    }
    return document.setRaw(schema_field.section, schema_field.key, encoded);
}

fn validateBasicToml(source: []const u8) !void {
    if (source.len > 1024 * 1024) return error.ConfigTooLarge;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, withoutComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const ordinary = line.len >= 3 and line[line.len - 1] == ']' and line[1] != '[';
            const repeated = line.len >= 5 and std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]");
            if (!ordinary and !repeated) return error.InvalidTableHeader;
            continue;
        }
        const equal = indexUnquoted(line, '=') orelse return error.InvalidAssignment;
        if (std.mem.trim(u8, line[0..equal], " \t").len == 0 or std.mem.trim(u8, line[equal + 1 ..], " \t").len == 0) return error.InvalidAssignment;
    }
}

fn replaceDocumentSource(document: *config.Document, source: []const u8) !void {
    const replacement = try document.allocator.dupe(u8, source);
    document.allocator.free(document.source);
    document.source = replacement;
}

fn retargetUserOverride(allocator: Allocator, file_item: *config.ConfigFiles.File, file_id: schema.FileId) !void {
    const filename = try std.fmt.allocPrint(allocator, "{s}.toml", .{file_id.name()});
    defer allocator.free(filename);
    const replacement = try config.userPath(allocator, filename);
    file_item.document.allocator.free(file_item.path);
    file_item.path = replacement;
}

fn backupOriginals(
    allocator: Allocator,
    backup_dir: []const u8,
    generation: []const u8,
    files: *const config.ConfigFiles,
    originals: [schema.file_count][]u8,
    dirty: [schema.file_count]bool,
) !void {
    for (dirty, 0..) |is_dirty, index| {
        if (!is_dirty) continue;
        const backup_path = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}.toml", .{ backup_dir, generation, @as(schema.FileId, @fromBackingInt(@intCast(index))).name() });
        var document = try config.Document.init(allocator, originals[index]);
        defer document.deinit();
        try document.write(backup_path);
        _ = files;
    }
}

fn generationText(files: *const config.ConfigFiles, buffer: *[16]u8) []const u8 {
    buffer.* = @import("display_config").document.generation(files);
    return buffer;
}

fn jsonStringLiteral(allocator: Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, text, .{});
}

fn unquoteToml(raw_value: []const u8) []const u8 {
    const value = std.mem.trim(u8, raw_value, " \t\r");
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn validColor(raw_value: []const u8) bool {
    return parseConfigColor(raw_value) != null;
}

fn parseConfigColor(raw_value: []const u8) ?u32 {
    var value = unquoteToml(raw_value);
    if (std.mem.startsWith(u8, value, "0x") or std.mem.startsWith(u8, value, "0X")) value = value[2..];
    if (value.len != 8) return null;
    return std.fmt.parseInt(u32, value, 16) catch null;
}

fn parseTypedColor(raw_value: []const u8) ?u32 {
    const value = unquoteToml(raw_value);
    if (std.mem.startsWith(u8, value, "#")) {
        if (value.len != 7) return null;
        const rgb = std.fmt.parseInt(u32, value[1..], 16) catch return null;
        return 0xff000000 | rgb;
    }
    return parseConfigColor(value);
}

fn jsonString(value: ?Json) ?[]const u8 {
    const actual = value orelse return null;
    return if (actual == .string) actual.string else null;
}

fn jsonBool(value: Json) ?bool {
    return switch (value) {
        .bool => |boolean| boolean,
        .string => |text| if (std.mem.eql(u8, text, "true")) true else if (std.mem.eql(u8, text, "false")) false else null,
        else => null,
    };
}

fn jsonInteger(value: ?Json) ?i64 {
    const actual = value orelse return null;
    return switch (actual) {
        .integer => |integer| integer,
        .float => |number| if (std.math.isFinite(number) and @floor(number) == number) @intFromFloat(number) else null,
        .number_string, .string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn jsonNumber(value: Json) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |number| number,
        .number_string, .string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn pathExists(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const value = std.mem.span(raw);
    return if (value.len == 0) null else value;
}

fn withoutComment(line: []const u8) []const u8 {
    return line[0 .. indexUnquoted(line, '#') orelse line.len];
}

fn indexUnquoted(text: []const u8, needle: u8) ?usize {
    var quote: ?u8 = null;
    var escaped = false;
    for (text, 0..) |byte, index| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (quote == '"' and byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            if (quote == byte) quote = null else if (quote == null) quote = byte;
            continue;
        }
        if (quote == null and byte == needle) return index;
    }
    return null;
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

fn writeError(writer: *std.Io.Writer, code: []const u8, message: []const u8) !void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try field(&json, "ok", false);
    try field(&json, "protocol", schema.protocol_version);
    try field(&json, "code", code);
    try field(&json, "message", message);
    try json.endObject();
}

pub fn errorCode(err: anyerror) []const u8 {
    inline for (.{ "mode_not_advertised", "preview_backend_unsupported", "hdr_unsupported", "vrr_unsupported", "hardware_acceptance_pending", "hdr_hardware_acceptance_pending", "vrr_hardware_acceptance_pending", "hdr_vrr_hardware_acceptance_pending", "auto_hdr_hardware_acceptance_pending", "mirroring_hardware_acceptance_pending", "custom_mode_hardware_acceptance_pending", "mirroring_renderer_unsupported", "acceptance_output_not_selected", "acceptance_features_invalid", "hdr_acceptance_not_selected", "vrr_acceptance_not_selected", "hdr_vrr_acceptance_not_selected", "auto_hdr_acceptance_not_selected" }) |code| {
        if (std.mem.eql(u8, @errorName(err), code)) return code;
    }
    return switch (err) {
        error.ExternalChange => "external_change",
        error.ConfigWriterBusy => "config_writer_busy",
        error.RecoveryConflict => "recovery_conflict",
        error.RecoveryRequired => "recovery_required",
        error.InvalidJournal => "invalid_journal",
        error.OperationIdReused => "operation_id_reused",
        error.OperationIdExpired => "operation_id_expired",
        error.InvalidOperationId => "invalid_operation_id",
        error.ReceiptCapacity => "receipt_capacity",
        error.CandidateMismatch => "candidate_mismatch",
        error.CommitExpired => "commit_expired",
        error.DisplayFinalizeFailed => "display_finalize_failed",
        error.OperationRecordRequired => "operation_record_required",
        error.UnclassifiedCandidate => "unclassified_candidate",
        error.MissingDisplayRevision => "missing_display_revision",
        error.StaleDisplayRevision => "stale_display_revision",
        error.DisplayPreviewRequired => "display_preview_required",
        error.InvalidCollectionPreconditions => "invalid_collection_preconditions",
        error.InvalidCollectionContract => "invalid_collection_contract",
        error.InvalidGeneration => "invalid_generation",
        error.ConflictingDisplayEdits => "conflicting_edits",
        error.InvalidDisplayMutation => "invalid_display_mutation",
        error.InvalidDisplayId => "invalid_display_id",
        error.InvalidDisplayField => "invalid_display_field",
        error.InvalidDisplayValue => "invalid_display_value",
        error.InvalidDisplaySource => "invalid_display_source",
        error.InvalidDisplayReference => "invalid_display_reference",
        error.JsonDepthExceeded => "json_depth_exceeded",
        error.SystemConfigReadOnly => "system_config_read_only",
        error.BackupDirRequired => "backup_dir_required",
        error.InvalidBoolean,
        error.InvalidInteger,
        error.InvalidNumber,
        error.InvalidChange,
        error.MissingFieldId,
        error.MissingValue,
        error.InvalidChangeOperation,
        error.InvalidBellPath,
        error.InvalidString,
        error.InvalidStringList,
        error.InvalidSelection,
        error.InvalidColor,
        error.ValueTooSmall,
        error.ValueTooLarge,
        error.InvalidMonitorChanges,
        error.InvalidMonitorChange,
        error.MissingMonitorId,
        error.MissingMonitorName,
        error.InvalidMonitorName,
        error.InvalidMonitorPosition,
        error.InvalidMonitorTransform,
        error.InvalidMonitorMode,
        error.InvalidMonitorScale,
        error.InvalidMonitorId,
        error.UnknownMonitor,
        error.InvalidCustomKeybindChanges,
        error.InvalidCustomKeybindChange,
        error.InvalidCustomKeybindId,
        error.InvalidCustomKeybindChord,
        error.InvalidCustomKeybindCommand,
        error.UnknownCustomKeybind,
        error.DuplicateCustomKeybind,
        error.InvalidSnapZoneChanges,
        error.InvalidSnapZoneChange,
        error.InvalidSnapZoneId,
        error.InvalidSnapZoneValue,
        error.InvalidSnapZoneOperation,
        error.InvalidWindowRuleChanges,
        error.InvalidWindowRuleChange,
        error.InvalidWindowRuleId,
        error.InvalidWindowRuleMove,
        error.InvalidWindowRuleValues,
        error.InvalidWindowRuleValue,
        error.InvalidWindowRuleKey,
        error.InvalidWindowRuleOperation,
        error.UnknownWindowRule,
        error.WindowRuleMissingMatcher,
        error.ConflictingRuleOperations,
        error.InvalidNormalizeRequest,
        error.ConflictingEdits,
        error.InvalidAssignment,
        error.InvalidTableHeader,
        error.ConfigTooLarge,
        error.EmptyFontFamily,
        error.FontFamilyTooLong,
        error.InvalidFontFamily,
        error.FontStyleTooLong,
        error.InvalidFontStyle,
        error.FontLookupFailed,
        error.FontFamilyNotInstalled,
        error.FontFaceNotInstalled,
        error.EmptyCursorTheme,
        error.CursorThemeTooLong,
        error.InvalidCursorTheme,
        error.CursorThemeNotInstalled,
        error.InvalidCursorSyncRequest,
        => "invalid_value",
        error.UnknownField => "unknown_field",
        error.UnknownFile => "unknown_file",
        error.UnsupportedProtocol => "unsupported_protocol",
        error.AccessDenied, error.PermissionDenied => "permission_denied",
        else => "helper_error",
    };
}

test "basic TOML validation respects quoted comments and equals" {
    try validateBasicToml(
        \\# keep
        \\[actions]
        \\screenshot = "grabit --filename \"shot\" --copy" # comment
        \\[[window]]
        \\title = "Dialog #1 = ready"
    );
    try std.testing.expectError(error.InvalidAssignment, validateBasicToml("[blur]\nenabled\n"));
}

test "schema ids are unique and defaults validate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (&schema.fields, 0..) |*left, index| {
        for (schema.fields[index + 1 ..]) |right| {
            try std.testing.expect(!std.mem.eql(u8, left.id, right.id));
        }
        const json_value: Json = switch (left.kind) {
            .boolean => .{ .bool = std.mem.eql(u8, left.default_raw, "true") },
            .integer => .{ .integer = try std.fmt.parseInt(i64, left.default_raw, 10) },
            .double => .{ .float = try std.fmt.parseFloat(f64, left.default_raw) },
            .string, .select, .color => .{ .string = @constCast(left.default_raw) },
            .string_list => .{ .string = @constCast(left.default_raw) },
        };
        _ = try encodeTomlValue(arena.allocator(), left, json_value);
    }
}

test "accessibility cursor inversion boolean round trips and rejects invalid values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = schema.find("accessibility.cursor_invert").?;
    try std.testing.expectEqualStrings("true", try encodeTomlValue(allocator, spec, .{ .bool = true }));
    try std.testing.expectEqualStrings("false", try encodeTomlValue(allocator, spec, .{ .bool = false }));
    try std.testing.expectEqualStrings("true", try encodeTomlValue(allocator, spec, .{ .string = "true" }));
    try validateFieldRaw(spec, "true");
    try validateFieldRaw(spec, "false");
    try std.testing.expectError(error.InvalidBoolean, encodeTomlValue(allocator, spec, .{ .string = "yes" }));
    try std.testing.expectError(error.InvalidBoolean, validateFieldRaw(spec, "yes"));
}

test "accessibility screen reader select round trips and rejects unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = schema.find("accessibility.screen_reader").?;
    for (spec.options) |option| {
        const encoded = try encodeTomlValue(allocator, spec, .{ .string = option });
        const expected = try std.fmt.allocPrint(allocator, "\"{s}\"", .{option});
        try std.testing.expectEqualStrings(expected, encoded);
        try validateFieldRaw(spec, encoded);
    }
    try std.testing.expectError(error.InvalidSelection, encodeTomlValue(allocator, spec, .{ .string = "on" }));
    try std.testing.expectError(error.InvalidSelection, validateFieldRaw(spec, "\"on\""));
}

test "rotation fields project device defaults and validate finite angles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: config.ConfigFiles = .{ .allocator = a, .items = undefined };
    for (&files.items) |*item| item.* = .{ .name = "", .path = try a.dupe(u8, ""), .document = try config.Document.init(a, "") };

    const mouse = schema.find("input.mouse.rotation_angle").?;
    const touchpad = schema.find("input.touchpad.rotation_angle").?;
    for ([_]*const schema.Field{ mouse, touchpad }) |spec| {
        try std.testing.expect(spec.removable);
        try std.testing.expectEqual(@as(f64, 0), spec.min.?);
        try std.testing.expectEqual(@as(f64, 360), spec.max_exclusive.?);
        try std.testing.expect(spec.max == null);
        const projected = try singleWindowTestField(a, &files, spec);
        try std.testing.expect(projected.object.get("value").? == .null);
        try std.testing.expect(projected.object.get("default").? == .null);
        try std.testing.expect(projected.object.get("raw").? == .null);
        try std.testing.expect(!projected.object.get("configured").?.bool);
        try std.testing.expect(projected.object.get("removable").?.bool);
        try std.testing.expectEqual(@as(f64, 360), jsonNumber(projected.object.get("max_exclusive").?).?);
    }

    const ordinary = schema.find("decoration.corner_radius").?;
    const ordinary_projected = try singleWindowTestField(a, &files, ordinary);
    try std.testing.expect(ordinary_projected.object.get("removable") == null);
    try std.testing.expect(ordinary_projected.object.get("max_exclusive") == null);
    try std.testing.expectEqual(@as(f64, 15), jsonNumber(ordinary_projected.object.get("value").?).?);

    for ([_][]const u8{ mouse.id, touchpad.id }) |id| {
        const spec = schema.find(id).?;
        const document = &files.items[@backingInt(spec.file)].document;
        for ([_]Json{ .{ .integer = 0 }, .{ .integer = 90 }, .{ .float = 90.5 }, .{ .float = 359.999 } }) |value| {
            const encoded = try encodeTomlValue(a, spec, value);
            try setFieldRaw(document, spec, encoded);
            try validateKnownFields(&files);
            const projected = try singleWindowTestField(a, &files, spec);
            const expected: f64 = switch (value) {
                .integer => |integer| @floatFromInt(integer),
                .float => |number| number,
                else => unreachable,
            };
            try std.testing.expectEqual(expected, jsonNumber(projected.object.get("value").?).?);
            try std.testing.expectEqualStrings(encoded, projected.object.get("raw").?.string);
            try std.testing.expect(projected.object.get("default").? == .null);
            try std.testing.expect(projected.object.get("configured").?.bool);
        }
    }

    const number_string = try encodeTomlValue(a, mouse, .{ .number_string = @constCast("90.5") });
    try std.testing.expectEqualStrings("90.5", number_string);

    const mouse_document = &files.items[@backingInt(schema.FileId.input)].document;
    try std.testing.expectError(error.ValueTooSmall, encodeTomlValue(a, mouse, .{ .float = -0.01 }));
    try std.testing.expectError(error.ValueTooLarge, encodeTomlValue(a, mouse, .{ .float = 360 }));
    try std.testing.expectError(error.ValueTooLarge, encodeTomlValue(a, mouse, .{ .float = 360.5 }));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |invalid| {
        try std.testing.expectError(error.InvalidNumber, encodeTomlValue(a, mouse, .{ .float = invalid }));
    }
    for ([_]Json{ .{ .string = @constCast("90") }, .{ .bool = true }, .{ .number_string = @constCast("not-a-number") } }) |invalid| {
        try std.testing.expectError(error.InvalidNumber, encodeTomlValue(a, mouse, invalid));
    }
    for ([_][]const u8{ "-1", "360", "nan", "inf", "-inf", "\"90\"", "'90'", "true", "invalid" }) |raw| {
        try setFieldRaw(mouse_document, mouse, raw);
        const malformed = try singleWindowTestField(a, &files, mouse);
        try std.testing.expect(malformed.object.get("value").? == .null);
        try std.testing.expect(malformed.object.get("default").? == .null);
        try std.testing.expect(malformed.object.get("raw").? == .null);
        try std.testing.expect(!malformed.object.get("configured").?.bool);
        if (std.mem.eql(u8, raw, "-1")) {
            try std.testing.expectError(error.ValueTooSmall, validateKnownFields(&files));
        } else if (std.mem.eql(u8, raw, "360")) {
            try std.testing.expectError(error.ValueTooLarge, validateKnownFields(&files));
        } else {
            try std.testing.expectError(error.InvalidNumber, validateKnownFields(&files));
        }
    }

    const radius = schema.find("decoration.corner_radius").?;
    try validateRange(radius, 128);
    try std.testing.expectError(error.ValueTooLarge, validateRange(radius, 129));
    try validateRange(mouse, 359.999);
    try std.testing.expectError(error.ValueTooLarge, validateRange(mouse, 360));
}

test "rotation unset removes effective assignments and preserves document contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: config.ConfigFiles = .{ .allocator = a, .items = undefined };
    for (&files.items) |*item| item.* = .{ .name = "", .path = try a.dupe(u8, ""), .document = try config.Document.init(a, "") };
    const wm = &files.items[@backingInt(schema.FileId.wm)].document;
    const layout = &files.items[@backingInt(schema.FileId.layout)].document;
    const input = &files.items[@backingInt(schema.FileId.input)].document;
    try replaceDocumentSource(wm,
        \\# wm comment
        \\[input.mouse]
        \\# duplicate mouse assignments
        \\rotation_angle = 10
        \\rotation-angle = 20
        \\accel_speed = 0.25 # keep wm inline
        \\[input.touchpad]
        \\rotation_angle = 30
        \\natural_scroll = true
    );
    try replaceDocumentSource(layout,
        \\# layout comment
        \\[input.mouse]
        \\rotation_angle = 25
        \\rotation-angle = 35
        \\[input.touchpad]
        \\rotation_angle = 45
        \\natural_scroll = false # keep layout inline
    );
    try replaceDocumentSource(input,
        \\# input comment
        \\[input.mouse]
        \\rotation_angle = 40
        \\rotation-angle = 50
        \\[input.touchpad]
        \\rotation-angle = 60
        \\tap = false # keep input inline
    );
    const mouse = schema.find("input.mouse.rotation_angle").?;
    const touchpad = schema.find("input.touchpad.rotation_angle").?;

    const initial = try singleWindowTestField(a, &files, mouse);
    try std.testing.expectEqual(@as(f64, 50), jsonNumber(initial.object.get("value").?).?);
    try std.testing.expectEqualStrings("50", initial.object.get("raw").?.string);
    try std.testing.expect(!initial.object.get("inherited").?.bool);

    const unset_mouse = try std.json.parseFromSliceLeaky(Json, a,
        \\{"id":"input.mouse.rotation_angle","operation":"unset"}
    , .{});
    var dirty = @as([schema.file_count]bool, @splat(false));
    try applyFieldChange(a, &files, unset_mouse, &dirty);
    try std.testing.expect(dirty[@backingInt(schema.FileId.wm)]);
    try std.testing.expect(dirty[@backingInt(schema.FileId.layout)]);
    try std.testing.expect(dirty[@backingInt(schema.FileId.input)]);
    try std.testing.expect(resolveFieldRaw(wm, mouse) == null);
    try std.testing.expect(resolveFieldRaw(layout, mouse) == null);
    try std.testing.expect(resolveFieldRaw(input, mouse) == null);
    const cleared_mouse = try singleWindowTestField(a, &files, mouse);
    try std.testing.expect(cleared_mouse.object.get("value").? == .null);
    try std.testing.expect(cleared_mouse.object.get("default").? == .null);
    try std.testing.expect(cleared_mouse.object.get("raw").? == .null);
    try std.testing.expect(!cleared_mouse.object.get("configured").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, wm.source, "# wm comment") != null);
    try std.testing.expect(std.mem.indexOf(u8, wm.source, "# duplicate mouse assignments") != null);
    try std.testing.expect(std.mem.indexOf(u8, wm.source, "accel_speed = 0.25 # keep wm inline") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.source, "# layout comment") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.source, "natural_scroll = false # keep layout inline") != null);
    try std.testing.expect(std.mem.indexOf(u8, input.source, "# input comment") != null);
    try std.testing.expect(std.mem.indexOf(u8, input.source, "tap = false # keep input inline") != null);
    try validateKnownFields(&files);

    // Removing only the input sidecar exposes the layout override.
    try std.testing.expect(try unsetFieldRaw(input, touchpad));
    const inherited = try singleWindowTestField(a, &files, touchpad);
    try std.testing.expectEqual(@as(f64, 45), jsonNumber(inherited.object.get("value").?).?);
    try std.testing.expectEqualStrings("45", inherited.object.get("raw").?.string);
    try std.testing.expect(inherited.object.get("inherited").?.bool);
    const unset_touchpad = try std.json.parseFromSliceLeaky(Json, a,
        \\{"id":"input.touchpad.rotation_angle","operation":"unset"}
    , .{});
    dirty = @as([schema.file_count]bool, @splat(false));
    try applyFieldChange(a, &files, unset_touchpad, &dirty);
    try std.testing.expect(dirty[@backingInt(schema.FileId.wm)]);
    try std.testing.expect(dirty[@backingInt(schema.FileId.layout)]);
    try std.testing.expect(!dirty[@backingInt(schema.FileId.input)]);
    try std.testing.expect(resolveFieldRaw(wm, touchpad) == null);
    try std.testing.expect(resolveFieldRaw(layout, touchpad) == null);
    try std.testing.expect(resolveFieldRaw(input, touchpad) == null);
    try validateKnownFields(&files);

    const wm_after_unset = try a.dupe(u8, wm.source);
    const layout_after_unset = try a.dupe(u8, layout.source);
    const input_after_unset = try a.dupe(u8, input.source);
    dirty = @as([schema.file_count]bool, @splat(false));
    try applyFieldChange(a, &files, unset_mouse, &dirty);
    try applyFieldChange(a, &files, unset_touchpad, &dirty);
    try std.testing.expectEqualStrings(wm_after_unset, wm.source);
    try std.testing.expectEqualStrings(layout_after_unset, layout.source);
    try std.testing.expectEqualStrings(input_after_unset, input.source);
    for (dirty) |is_dirty| try std.testing.expect(!is_dirty);
}

test "rotation change operations enforce authorization and required values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: config.ConfigFiles = .{ .allocator = a, .items = undefined };
    for (&files.items) |*item| item.* = .{ .name = "", .path = try a.dupe(u8, ""), .document = try config.Document.init(a, "") };
    var dirty = @as([schema.file_count]bool, @splat(false));

    for ([_][]const u8{
        \\{"id":"decoration.corner_radius","operation":"unset"}
        ,
        \\{"id":"input.mouse.rotation_angle","operation":"rotate"}
        ,
        \\{"id":"input.mouse.rotation_angle","operation":1}
        ,
        \\{"id":"decoration.corner_radius","operation":"rotate"}
    }) |source| {
        const change = try std.json.parseFromSliceLeaky(Json, a, source, .{});
        try std.testing.expectError(error.InvalidChangeOperation, applyFieldChange(a, &files, change, &dirty));
    }
    for ([_][]const u8{
        \\{"id":"input.mouse.rotation_angle"}
        ,
        \\{"id":"input.mouse.rotation_angle","operation":"set"}
    }) |source| {
        const change = try std.json.parseFromSliceLeaky(Json, a, source, .{});
        try std.testing.expectError(error.MissingValue, applyFieldChange(a, &files, change, &dirty));
    }
    for (dirty) |is_dirty| try std.testing.expect(!is_dirty);
    try std.testing.expectEqualStrings("invalid_value", errorCode(error.InvalidChangeOperation));
    try std.testing.expectEqualStrings("invalid_value", errorCode(error.MissingValue));

    const set_mouse = try std.json.parseFromSliceLeaky(Json, a,
        \\{"id":"input.mouse.rotation_angle","operation":"set","value":45.25}
    , .{});
    try applyFieldChange(a, &files, set_mouse, &dirty);
    try std.testing.expect(dirty[@backingInt(schema.FileId.input)]);
    try validateKnownFields(&files);
    const mouse = schema.find("input.mouse.rotation_angle").?;
    const projected = try singleWindowTestField(a, &files, mouse);
    try std.testing.expectEqual(@as(f64, 45.25), jsonNumber(projected.object.get("value").?).?);
    try std.testing.expectEqualStrings("45.25", projected.object.get("raw").?.string);

    const unset_mouse = try std.json.parseFromSliceLeaky(Json, a,
        \\{"id":"input.mouse.rotation_angle","operation":"unset"}
    , .{});
    dirty = @as([schema.file_count]bool, @splat(false));
    try applyFieldChange(a, &files, unset_mouse, &dirty);
    try std.testing.expect(resolveFieldRaw(&files.items[@backingInt(schema.FileId.input)].document, mouse) == null);
}

test "corner radius schema validates typed and raw values and projects saved values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files: config.ConfigFiles = .{ .allocator = a, .items = undefined };
    for (&files.items) |*item| item.* = .{ .name = "", .path = try a.dupe(u8, ""), .document = try config.Document.init(a, "") };
    const spec = schema.find("decoration.corner_radius").?;
    const document = &files.items[@backingInt(spec.file)].document;
    try std.testing.expectEqual(schema.Category.appearance, spec.category);
    const defaults = try singleWindowTestField(a, &files, spec);
    try std.testing.expectEqual(@as(i64, 15), defaults.object.get("value").?.integer);
    for ([_]i64{ 0, 8, 15, 128 }) |radius| {
        try setFieldRaw(document, spec, try encodeTomlValue(a, spec, .{ .integer = radius }));
        try validateKnownFields(&files);
        const saved = try singleWindowTestField(a, &files, spec);
        try std.testing.expectEqual(radius, saved.object.get("value").?.integer);
    }
    try std.testing.expectError(error.ValueTooSmall, encodeTomlValue(a, spec, .{ .integer = -1 }));
    try std.testing.expectError(error.ValueTooLarge, encodeTomlValue(a, spec, .{ .integer = 129 }));
    try std.testing.expectError(error.InvalidInteger, encodeTomlValue(a, spec, .{ .float = 8.5 }));
    for ([_][]const u8{ "8.5", "nan", "true", "\"8\"", "'8'", "invalid" }) |raw| {
        try setFieldRaw(document, spec, raw);
        try std.testing.expectError(error.InvalidInteger, validateKnownFields(&files));
    }
    try setFieldRaw(document, spec, "-1");
    try std.testing.expectError(error.ValueTooSmall, validateKnownFields(&files));
    try setFieldRaw(document, spec, "129");
    try std.testing.expectError(error.ValueTooLarge, validateKnownFields(&files));
}

test "typed colors serialize as canonical AARRGGBB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const color_field = schema.find("layout.border_focused").?;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "0xFF88C0D0", .expected = "0xFF88C0D0" },
        .{ .input = "0x4088c0d0", .expected = "0x4088C0D0" },
        .{ .input = "00112233", .expected = "0x00112233" },
        .{ .input = "#112233", .expected = "0xFF112233" },
    };
    for (cases) |case| {
        const encoded = try encodeTomlValue(
            arena.allocator(),
            color_field,
            .{ .string = @constCast(case.input) },
        );
        try std.testing.expectEqualStrings(case.expected, encoded);
    }

    for ([_][]const u8{ "#12345", "#80112233", "0xGG112233", "0x112233" }) |invalid| {
        try std.testing.expectError(
            error.InvalidColor,
            encodeTomlValue(arena.allocator(), color_field, .{ .string = @constCast(invalid) }),
        );
    }
}

test "monitor modes retain fractional rates and reject invalid values" {
    for ([_][]const u8{ "1920x1080", "2560x1440@59.94", "3840x2160@143.999", "1920x1080@600" }) |mode| try std.testing.expect(validMonitorMode(mode));
    for ([_][]const u8{ "", "0x1080", "1920x-1", "100001x1080", "1920x1080@0", "1920x1080@nan", "1920x1080@inf", "1920x1080@1001", "1920x1080@60@75", "1920x1080\"\nfoo=1" }) |mode| try std.testing.expect(!validMonitorMode(mode));
}

test "bell settings validate modes, volume and bounded literal filenames" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mode = schema.find("bell.mode").?;
    for ([_][]const u8{ "visual", "sound", "both", "off" }) |value| {
        _ = try encodeTomlValue(a, mode, .{ .string = value });
    }
    try std.testing.expectError(error.InvalidSelection, encodeTomlValue(a, mode, .{ .string = "invalid" }));
    const volume = schema.find("bell.volume").?;
    try std.testing.expectError(error.ValueTooLarge, encodeTomlValue(a, volume, .{ .float = 1.1 }));
    try std.testing.expectError(error.InvalidNumber, encodeTomlValue(a, volume, .{ .float = std.math.nan(f64) }));
    const file = schema.find("bell.sound_file").?;
    try std.testing.expectEqualStrings("\"sounds/a $bell.wav\"", try encodeTomlValue(a, file, .{ .string = "sounds/a $bell.wav" }));
    try std.testing.expectError(error.InvalidBellPath, validateBellPath("a\x00b"));
    try std.testing.expectError(error.InvalidBellPath, validateBellPath(&(@as([4096]u8, @splat('a')))));
}

test "custom bell filenames round trip escaped quotes and backslashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = schema.find("bell.sound_file").?;
    const original = "sounds/a \"quote\" \\ bell.wav";
    const encoded = try encodeTomlValue(arena.allocator(), file, .{ .string = original });
    var buffer: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(original, try decodeBellPath(encoded, &buffer));
}

test "tag-only rules survive backend add, edit and JSON round trips" {
    try std.testing.expectError(error.InvalidWindowRuleValue, validateRuleRaw("tag", "\"bad\\q\""));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var document = try config.Document.init(a, "");
    defer document.deinit();
    const add = try std.json.parseFromSliceLeaky(Json, a,
        \\[{"op":"add","values":{"tag":"settings","floating":true}}]
    , .{});
    try applyWindowRuleChanges(a, &document, add.array.items);
    try validateWindowRules(&document);
    var output: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try writeWindowRules(&json, &document);
    const snapshot = try std.json.parseFromSliceLeaky(Json, a, output.written(), .{});
    const rule = snapshot.array.items[0].object;
    try std.testing.expectEqualStrings("settings", rule.get("values").?.object.get("tag").?.string);
    const id = rule.get("id").?.string;
    const table = try ruleTableFromId(&document, id);
    const escaped = try std.json.parseFromSliceLeaky(Json, a,
        \\{"tag":"literal\\*\\?\\\\purpose\"#\n\t"}
    , .{});
    try applyRuleValues(a, &document, table, escaped.object);
    try validateWindowRules(&document);
    output.clearRetainingCapacity();
    json = .{ .writer = &output.writer };
    try writeWindowRules(&json, &document);
    const updated = try std.json.parseFromSliceLeaky(Json, a, output.written(), .{});
    try std.testing.expectEqualStrings(escaped.object.get("tag").?.string, updated.array.items[0].object.get("values").?.object.get("tag").?.string);
    const empty = try std.json.parseFromSliceLeaky(Json, a, "{\"tag\":\"\"}", .{});
    try applyRuleValues(a, &document, table, empty.object);
    try validateWindowRules(&document);
    const remove = try std.json.parseFromSliceLeaky(Json, a, "{\"tag\":null}", .{});
    try applyRuleValues(a, &document, table, remove.object);
    try std.testing.expectError(error.WindowRuleMissingMatcher, validateWindowRules(&document));
}

test "scrolling placement rules validate, round trip and publish schema options" {
    try std.testing.expectError(error.InvalidWindowRuleValue, validateRuleRaw("scrolling_index", "0"));
    try std.testing.expectError(error.InvalidWindowRuleValue, validateRuleRaw("scrolling_index", "-3"));
    try std.testing.expectError(error.InvalidWindowRuleValue, validateRuleRaw("scrolling_index", "4294967296"));
    try validateRuleRaw("scrolling_index", "1");
    try validateRuleRaw("scrolling_index", "4294967295");
    try std.testing.expectError(error.InvalidWindowRuleValue, validateRuleRaw("scrolling_position", "sideways"));
    try validateRuleRaw("scrolling_position", "\"above\"");
    try std.testing.expect(collections.ruleInteger("scrolling_index"));
    try std.testing.expect(collections.ruleKnown("scrolling_position"));
    try std.testing.expectEqual(@as(usize, 5), collections.ruleOptions("scrolling_position").len);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The published schema drives Pearl's editor: integer slot with a range,
    // position with the five canonical choices.
    var schema_output: std.Io.Writer.Allocating = .init(a);
    var schema_json: std.json.Stringify = .{ .writer = &schema_output.writer };
    try writeCollectionSchema(&schema_json);
    const published = try std.json.parseFromSliceLeaky(Json, a, schema_output.written(), .{});
    var index_spec: ?Json = null;
    var position_spec: ?Json = null;
    for (published.object.get("window_rules").?.object.get("fields").?.array.items) |spec| {
        const key = spec.object.get("key").?.string;
        if (std.mem.eql(u8, key, "scrolling_index")) index_spec = spec;
        if (std.mem.eql(u8, key, "scrolling_position")) position_spec = spec;
    }
    try std.testing.expectEqualStrings("integer", index_spec.?.object.get("type").?.string);
    try std.testing.expectEqual(@as(?f64, 1), jsonNumber(index_spec.?.object.get("range").?.array.items[0]));
    try std.testing.expectEqualStrings("string", position_spec.?.object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 5), position_spec.?.object.get("options").?.array.items.len);

    var document = try config.Document.init(a, "");
    defer document.deinit();
    const add = try std.json.parseFromSliceLeaky(Json, a,
        \\[{"op":"add","values":{"app_id":"terminal","matching":"startup","scrolling_index":2,"scrolling_position":"left"}}]
    , .{});
    try applyWindowRuleChanges(a, &document, add.array.items);
    try validateWindowRules(&document);
    var output: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try writeWindowRules(&json, &document);
    const snapshot = try std.json.parseFromSliceLeaky(Json, a, output.written(), .{});
    const values = snapshot.array.items[0].object.get("values").?.object;
    try std.testing.expectEqual(@as(i64, 2), values.get("scrolling_index").?.integer);
    try std.testing.expectEqualStrings("left", values.get("scrolling_position").?.string);
    // Removing the fields restores inheritance without touching the matcher.
    const id = snapshot.array.items[0].object.get("id").?.string;
    const table = try ruleTableFromId(&document, id);
    const clear = try std.json.parseFromSliceLeaky(Json, a, "{\"scrolling_index\":null,\"scrolling_position\":null}", .{});
    try applyRuleValues(a, &document, table, clear.object);
    try validateWindowRules(&document);
    output.clearRetainingCapacity();
    json = .{ .writer = &output.writer };
    try writeWindowRules(&json, &document);
    const cleared = try std.json.parseFromSliceLeaky(Json, a, output.written(), .{});
    const remaining = cleared.array.items[0].object.get("values").?.object;
    try std.testing.expect(remaining.get("scrolling_index") == null);
    try std.testing.expect(remaining.get("scrolling_position") == null);
    try std.testing.expectEqualStrings("terminal", remaining.get("app_id").?.string);
    // Unmanaged scope rejects the placement fields like the compositor parser.
    try setTableRaw(&document, table, "scope", "\"override_redirect\"");
    try setTableRaw(&document, table, "scrolling_index", "1");
    try std.testing.expectError(error.UnsupportedOverrideRedirectRule, validateWindowRules(&document));
}

fn writeDisplayObservation(a: Allocator, json: *std.json.Stringify) !void {
    var client = @import("display_config").ipc.Client.open(a) catch |err| return json.write(.{ .status = "unavailable", .reason = @errorName(err) });
    defer client.close();
    const bytes = client.call(a, "display.snapshot", .{}) catch |err| return json.write(.{ .status = "unavailable", .reason = @errorName(err) });
    defer a.free(bytes);
    const parsed = std.json.parseFromSlice(Json, a, bytes, .{}) catch return json.write(.{ .status = "unavailable", .reason = "invalid_reply" });
    defer parsed.deinit();
    try json.write(parsed.value);
}

fn finalizePreview(a: Allocator, token: []const u8, id: []const u8) !void {
    var client = try @import("display_config").ipc.Client.open(a);
    defer client.close();
    const response = try client.call(a, "display.preview.finalize", .{ .token = token, .operation_id = id });
    defer a.free(response);
}

fn writeCollectionSchema(json: *std.json.Stringify) !void {
    try json.beginObject();
    try field(json, "version", 1);
    try field(json, "identity", .{ .scope = "generation", .precondition = "expected_generation", .rebase = "requires_new_snapshot", .ordering = "source_order", .duplicate_identity = "distinct_source_indices" });
    try json.objectField("window_rules");
    try json.beginObject();
    try field(json, "operations", .{ "add", "update", "delete", "move" });
    try field(json, "move", .{ .isolation = "sole_change", .direction = .{ -1, 1 }, .index = "final_zero_based_position", .same_position = "no_op", .exclusive = .{ "direction", "index" } });
    try field(json, "missing_field", "inherit");
    try field(json, "matchers", .{ .combination = "all_present", .ordering = "first_match_wins", .glob = .{ .anchored = true, .case_sensitive = true, .star = "zero_or_more_bytes", .question_mark = "one_byte", .missing_value = "empty_string" }, .tag = .{ .backslash_escape = true, .missing_value = "never_matches" } });
    try json.objectField("fields");
    try json.beginArray();
    for (rule_keys) |key| {
        const kind: []const u8 = if (ruleBoolean(key)) "boolean" else if (ruleInteger(key)) "integer" else if (ruleDouble(key)) "number" else "string";
        try json.beginObject();
        try field(json, "key", key);
        try field(json, "type", kind);
        try field(json, "default", @as(?bool, null));
        try field(json, "options", ruleOptions(key));
        try field(json, "matcher", if (std.mem.eql(u8, key, "app_id") or std.mem.eql(u8, key, "class") or std.mem.eql(u8, key, "title")) @as(?[]const u8, "anchored_case_sensitive_glob") else null);
        const bounds: ?[2]f64 = if (std.mem.eql(u8, key, "workspace") or std.mem.eql(u8, key, "scrolling_index")) .{ 1, std.math.maxInt(u32) } else if (std.mem.eql(u8, key, "width") or std.mem.eql(u8, key, "height")) .{ 1, 100000 } else if (std.mem.eql(u8, key, "x") or std.mem.eql(u8, key, "y")) .{ -100000, 100000 } else if (std.mem.eql(u8, key, "scale")) .{ 0, 16 } else if (std.mem.eql(u8, key, "opacity") or std.mem.eql(u8, key, "scrolling_width")) .{ 0, 1 } else null;
        try field(json, "range", bounds);
        try field(json, "exclusive_minimum", std.mem.eql(u8, key, "scale") or std.mem.eql(u8, key, "scrolling_width"));
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try field(json, "custom_bindings", .{ .operations = .{ "add", "update", "delete" }, .chord = .{ .min_bytes = 1, .max_bytes = 128, .semantic_validation = "compositor", .separator = "+", .key_count = 1, .modifiers = .{ "Super", "Mod4", "Logo", "Win", "Meta", "Ctrl", "Control", "Alt", "Mod1", "Shift" }, .modifier_case_sensitive = false, .super = "configured_primary_modifier", .meta = "physical_super", .key = "XKB_keysym_or_wheel_direction" }, .command = .{ .min_bytes = 1, .max_bytes = 1024, .semantic_validation = "compositor", .prefix_separator = ":", .prefixes = .{ "spawn", "launch", "set_layout", "builtin" }, .spawn = "shell_command", .launch = "application_profile", .set_layout = "layout_name", .builtin = "compositor_action" } });
    try field(json, "snap_layouts", .{ .operations = .{"replace"}, .max_layouts = 8, .max_zones_per_layout = 16, .id = .{ .min_bytes = 1, .max_bytes = 32, .pattern = "^[A-Za-z0-9_-]+$", .unique_within = "parent_collection" }, .padding = .{ .min = 0, .max = 512 }, .default = "must_reference_existing_layout", .zone = .{ .unit = "fraction_of_work_area", .x = .{ 0, 1 }, .y = .{ 0, 1 }, .width = .{ 0, 1 }, .height = .{ 0, 1 }, .positive_dimensions = true, .contained = true } });
    try json.endObject();
}
const ruleOptions = collections.ruleOptions;

pub fn validateJsonDepth(bytes: []const u8) !void {
    var quoted = false;
    var escaped = false;
    var depth: usize = 0;
    for (bytes) |ch| {
        if (quoted) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') escaped = true else if (ch == '"') quoted = false;
        } else switch (ch) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > 32) return error.JsonDepthExceeded;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidJson;
                depth -= 1;
            },
            else => {},
        }
    }
}

fn collectionDigest(a: Allocator, file: *const config.ConfigFiles.File) ![64]u8 {
    const bytes = try std.json.Stringify.valueAlloc(a, .{ file.path, file.document.source }, .{});
    defer a.free(bytes);
    return @import("display_config").transaction.digest(bytes);
}
fn checkCollectionPreconditions(a: Allocator, request: std.json.ObjectMap, files: *const config.ConfigFiles) !void {
    const preconditions = request.get("collection_preconditions") orelse return error.ExternalChange;
    if (preconditions != .object) return error.InvalidCollectionPreconditions;
    var touched = false;
    for (request.keys()) |key| {
        if (std.mem.eql(u8, key, "protocol") or std.mem.eql(u8, key, "expected_generation") or std.mem.eql(u8, key, "collection_preconditions") or std.mem.eql(u8, key, "backup_dir") or std.mem.eql(u8, key, "create_user_override") or std.mem.eql(u8, key, "default_snap_layout")) continue;
        const id: schema.FileId = if (std.mem.eql(u8, key, "window_rule_changes")) .rules else if (std.mem.eql(u8, key, "custom_keybind_changes")) .wm else if (std.mem.eql(u8, key, "snap_layouts") or std.mem.eql(u8, key, "snap_zone_changes")) .layout else return error.InvalidCollectionPreconditions;
        touched = true;
        const expected = jsonString(preconditions.object.get(id.name())) orelse return error.InvalidCollectionPreconditions;
        const actual = try collectionDigest(a, &files.items[@backingInt(id)]);
        if (!std.mem.eql(u8, expected, &actual)) return error.ExternalChange;
    }
    if (!touched) return error.InvalidCollectionPreconditions;
}

test "unmanaged window rule edits validate scope and supported effects" {
    var document = try config.Document.init(std.testing.allocator, "[[window]]\nscope = \"override_redirect\"\nwindow_type = \"notification\"\nx = 0\nopacity = 0.8\nfocus = false\n");
    defer document.deinit();
    try validateWindowRules(&document);
    try setTableRaw(&document, 1, "floating", "false");
    try std.testing.expectError(error.UnsupportedOverrideRedirectRule, validateWindowRules(&document));
}

test "single window schema projects inheritance and validates positive aspect ratios" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var files: config.ConfigFiles = .{ .allocator = allocator, .items = undefined };
    for (&files.items) |*item| item.* = .{ .name = "", .path = try allocator.dupe(u8, ""), .document = try config.Document.init(allocator, "") };
    const wm = &files.items[@backingInt(schema.FileId.wm)].document;
    const layout = &files.items[@backingInt(schema.FileId.layout)].document;
    try wm.setRaw("layout", "center_single_window", "true");
    try wm.setRaw("layout", "single_window_aspect_ratio", "2.0");
    try layout.setRaw("layout", "single_window_aspect_ratio", "2.5");
    for ([_][]const u8{ "tile", "grid", "rows", "dwindle", "reverse-dwindle" }) |id| {
        const field_id = try std.fmt.allocPrint(allocator, "layout.options.{s}.center_single_window", .{id});
        const spec = schema.find(field_id).?;
        const inherited = try singleWindowTestField(allocator, &files, spec);
        try std.testing.expect(inherited.object.get("value").?.bool);
        try std.testing.expect(inherited.object.get("inherited").?.bool);
        try layout.setRaw(spec.section, spec.key, "false");
        const overridden = try singleWindowTestField(allocator, &files, spec);
        try std.testing.expect(!overridden.object.get("value").?.bool);
        try std.testing.expect(!overridden.object.get("inherited").?.bool);
    }
    // A later global sidecar value replaces even a wm per-layout value.
    try wm.setRaw("layout.options.tile", "single_window_aspect_ratio", "1.5");
    const ratio = schema.find("layout.options.tile.single_window_aspect_ratio").?;
    const projected = try singleWindowTestField(allocator, &files, ratio);
    try std.testing.expectEqual(@as(f64, 2.5), projected.object.get("value").?.float);
    try std.testing.expect(projected.object.get("inherited").?.bool);
    const encoded = try encodeTomlValue(allocator, ratio, .{ .float = 16.0 / 9.0 });
    try setFieldRaw(layout, ratio, encoded);
    try validateKnownFields(&files);
    const roundtrip = try singleWindowTestField(allocator, &files, ratio);
    try std.testing.expectEqual(@as(f64, 16.0 / 9.0), roundtrip.object.get("value").?.float);
    try std.testing.expect(!roundtrip.object.get("inherited").?.bool);
    for ([_]f64{ 0, -1 }) |invalid| try std.testing.expectError(error.ValueTooSmall, encodeTomlValue(allocator, ratio, .{ .float = invalid }));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64) }) |invalid| try std.testing.expectError(error.InvalidNumber, encodeTomlValue(allocator, ratio, .{ .float = invalid }));
}

fn singleWindowTestField(allocator: Allocator, files: *const config.ConfigFiles, spec: *const schema.Field) !Json {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer };
    try writeSchemaField(&json, files, spec);
    return std.json.parseFromSliceLeaky(Json, allocator, writer.written(), .{});
}
