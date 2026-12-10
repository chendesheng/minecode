// Port of settings mapping from `vscode/extensions/json-language-features/client/src/jsonClient.ts`
// (`computeSettings`, `expandWorkspaceFolder`, `getSchemaId`, trusted-domain policy).
//
// Reads contributed user settings (`json.validate.enable`, `json.format.enable`,
// `json.format.keepLines`, `json.maxItemsComputed`, `editor.foldingMaximumRegions`,
// `editor.colorDecoratorsLimit`, `json.schemas`, `json.schemaDownload.enable`,
// `json.schemaDownload.trustedDomains`, `http.proxy`, `http.proxyAuthorization`)
// and maps them to `JsonServiceOptions`, `[]JsonSchemaSetting`, and
// `SchemaRequestPolicy`. Internal wire names (`json.resultLimit`,
// `json.jsonFoldingLimit`, `json.jsonColorDecoratorLimit`, `keepLines.enable`)
// are intentionally never read from user configuration.

const std = @import("std");
const workspace_config = @import("../../configuration/common/configuration.zig");
const Allocator = std.mem.Allocator;
const config_mod = @import("../../../../platform/configuration/common/configuration.zig");
const IConfigurationService = config_mod.IConfigurationService;
const json_language = @import("jsonLanguageClient.zig");
const schema_req = @import("jsonSchemaRequestService.zig");
const uri_util = @import("jsonLanguageService/vscode-json-languageservice/src/uri.zig");
const configuration_registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");

pub const MappedSettings = struct {
    options: json_language.JsonServiceOptions,
    schemas: []const json_language.JsonSchemaSetting,
    policy: schema_req.SchemaRequestPolicy,
};

pub fn mapFromConfiguration(
    arena: Allocator,
    config: IConfigurationService,
    workspace_folder_uris: []const []const u8,
    workspace_trusted: bool,
    registry: ?*configuration_registry.ConfigurationRegistry,
    extra_schemas: []const json_language.JsonSchemaSetting,
) !MappedSettings {
    const default_folder_uri: ?[]const u8 = if (workspace_folder_uris.len == 1) workspace_folder_uris[0] else null;

    var options = json_language.JsonServiceOptions{};
    options.validate_enable = config.getBool("json.validate.enable", true);
    options.format_enable = config.getBool("json.format.enable", true);
    options.format_keep_lines = config.getBool("json.format.keepLines", false);

    // Upstream `jsonClient.ts` passes `limit + 1` so overflow is detectable.
    const result_limit = normalizeLimit(config.getValue("json.maxItemsComputed"));
    options.result_limit = result_limit +| 1;

    const json_folding = normalizeLimit(getScopedValue(config, "editor.foldingMaximumRegions", "json"));
    const jsonc_folding = normalizeLimit(getScopedValue(config, "editor.foldingMaximumRegions", "jsonc"));
    options.json_folding_limit = json_folding +| 1;
    options.jsonc_folding_limit = jsonc_folding +| 1;

    const json_colors = normalizeLimit(getScopedValue(config, "editor.colorDecoratorsLimit", "json"));
    const jsonc_colors = normalizeLimit(getScopedValue(config, "editor.colorDecoratorsLimit", "jsonc"));
    options.json_color_decorator_limit = json_colors +| 1;
    options.jsonc_color_decorator_limit = jsonc_colors +| 1;

    var schemas: std.ArrayListUnmanaged(json_language.JsonSchemaSetting) = .empty;
    var configured_urls: std.ArrayListUnmanaged([]const u8) = .empty;

    // The JSON language service gets a settings schema generated from the
    // registry, matching upstream's `vscode://schemas/settings/*` content
    // without a schema server. User `json.schemas` entries are appended after
    // it and can narrow a pattern further.
    if (registry) |configuration_registry_ptr| {
        if (try buildSettingsSchema(arena, configuration_registry_ptr)) |schema| {
            try schemas.append(arena, .{
                .url = null,
                .file_match = &.{
                    "**/User/settings.json",
                    "**/" ++ workspace_config.folder_config_folder_name ++ "/" ++ workspace_config.settings_file_name,
                },
                .schema = schema,
            });
        }
    }

    for (extra_schemas) |schema| try schemas.append(arena, schema);

    if (config.getValue("json.schemas")) |schemas_val| {
        if (schemas_val.* == .array) {
            for (schemas_val.array.items) |entry| {
                if (entry != .object) continue;
                const obj = entry.object;

                const explicit_folder_uri: ?[]const u8 = if (obj.get("folderUri")) |fv|
                    (if (fv == .string and fv.string.len > 0) fv.string else null)
                else
                    null;
                const settings_location = explicit_folder_uri orelse default_folder_uri;
                const ws_folder = explicit_folder_uri orelse default_folder_uri;

                const inline_schema: ?json_language.JsonValue = if (obj.get("schema")) |sv|
                    try json_language.jsonValueFromStdJson(arena, sv)
                else
                    null;

                const raw_url: ?[]const u8 = if (obj.get("url")) |uv|
                    (if (uv == .string and uv.string.len > 0) uv.string else null)
                else
                    null;

                const resolved_url = try resolveSchemaId(arena, raw_url, inline_schema, settings_location);
                if (resolved_url == null) continue;

                var file_match: ?[]const []const u8 = null;
                if (obj.get("fileMatch")) |fmv| {
                    if (fmv == .array) {
                        var patterns: std.ArrayListUnmanaged([]const u8) = .empty;
                        for (fmv.array.items) |item| {
                            if (item != .string) continue;
                            const expanded = try expandWorkspaceFolder(arena, item.string, ws_folder);
                            try patterns.append(arena, expanded);
                        }
                        file_match = patterns.items;
                    }
                }

                try schemas.append(arena, .{
                    .url = resolved_url,
                    .file_match = file_match,
                    .folder_uri = explicit_folder_uri,
                    .schema = inline_schema,
                });

                if (resolved_url) |u| {
                    if (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://")) {
                        try configured_urls.append(arena, u);
                    }
                }
            }
        }
    }

    var policy = schema_req.SchemaRequestPolicy{
        .schema_download_enable = config.getBool("json.schemaDownload.enable", true),
        .workspace_trusted = workspace_trusted,
        .configured_schema_urls = configured_urls.items,
        .proxy_url = nonEmptyTrimmedString(config.getString("http.proxy")),
        .proxy_authorization = nonEmptyTrimmedString(config.getString("http.proxyAuthorization")),
    };

    if (config.getValue("json.schemaDownload.trustedDomains")) |td_val| {
        if (td_val.* == .object) {
            var rules: std.ArrayListUnmanaged(schema_req.TrustedDomainRule) = .empty;
            // User entries first so explicit `false` overrides take precedence
            // over `default_trusted_domains`.
            var it = td_val.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .bool) {
                    try rules.append(arena, .{
                        .pattern = try arena.dupe(u8, kv.key_ptr.*),
                        .trusted = kv.value_ptr.bool,
                    });
                }
            }
            for (schema_req.default_trusted_domains) |def_rule| {
                try rules.append(arena, def_rule);
            }
            policy.trusted_domains = rules.items;
        }
    }

    return .{
        .options = options,
        .schemas = schemas.items,
        .policy = policy,
    };
}

fn getScopedValue(config: IConfigurationService, key: []const u8, language_id: []const u8) ?*const std.json.Value {
    if (config.getValueWithOverrides(key, .{ .override_identifier = language_id })) |val| {
        return val;
    }
    return config.getValue(key);
}

/// Port of upstream `normalizeLimit`:
/// `Math.trunc(Math.max(0, Number(settingValue))) || 5000`
fn normalizeLimit(value: ?*const std.json.Value) usize {
    const v = value orelse return 5000;
    const raw: i64 = switch (v.*) {
        .integer => |i| i,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or f <= 0) break :blk 0;
            if (f >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) break :blk std.math.maxInt(i64);
            break :blk @intFromFloat(@trunc(f));
        },
        .number_string => |s| blk: {
            const parsed = std.fmt.parseFloat(f64, s) catch break :blk 0;
            if (!std.math.isFinite(parsed) or parsed <= 0) break :blk 0;
            if (parsed >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) break :blk std.math.maxInt(i64);
            break :blk @intFromFloat(@trunc(parsed));
        },
        else => 0,
    };
    if (raw <= 0) return 5000;
    const clamped: u64 = @intCast(raw);
    return @intCast(@min(clamped, @as(u64, std.math.maxInt(usize) - 1)));
}

fn nonEmptyTrimmedString(raw: ?[]const u8) ?[]const u8 {
    const s = raw orelse return null;
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

fn resolveSchemaId(
    arena: Allocator,
    raw_url: ?[]const u8,
    inline_schema: ?json_language.JsonValue,
    settings_location: ?[]const u8,
) !?[]const u8 {
    if (raw_url) |url| {
        if (settings_location) |loc| {
            if (url.len > 0 and (url[0] == '.' or url[0] == '/')) {
                // Ensure `settings_location` acts as a folder base when joining relative URLs.
                const base_with_slash = if (std.mem.endsWith(u8, loc, "/"))
                    loc
                else
                    try std.fmt.allocPrint(arena, "{s}/", .{loc});
                return try uri_util.resolveRelativePath(arena, url, base_with_slash);
            }
        }
        return try arena.dupe(u8, url);
    }
    if (inline_schema) |schema| {
        if (schema == .object) {
            if (schema.object.get("id")) |id_val| {
                if (id_val == .string and id_val.string.len > 0) return try arena.dupe(u8, id_val.string);
            }
            if (schema.object.get("$id")) |id_val| {
                if (id_val == .string and id_val.string.len > 0) return try arena.dupe(u8, id_val.string);
            }
        }
        var hasher = std.hash.Wyhash.init(0);
        hashJsonValue(&hasher, schema);
        return try std.fmt.allocPrint(arena, "vscode://schemas/custom/{x}", .{hasher.final()});
    }
    return null;
}

fn hashJsonValue(hasher: *std.hash.Wyhash, val: json_language.JsonValue) void {
    switch (val) {
        .null => hasher.update("N"),
        .bool => |b| hasher.update(if (b) "T" else "F"),
        .number => |n| {
            hasher.update("D");
            const bits: u64 = @bitCast(n);
            hasher.update(std.mem.asBytes(&bits));
        },
        .string => |s| {
            hasher.update("S");
            hasher.update(s);
            hasher.update("\x00");
        },
        .array => |arr| {
            hasher.update("[");
            for (arr) |item| hashJsonValue(hasher, item);
            hasher.update("]");
        },
        .object => |obj| {
            hasher.update("{");
            var it = obj.iterator();
            while (it.next()) |kv| {
                hasher.update(kv.key_ptr.*);
                hasher.update(":");
                hashJsonValue(hasher, kv.value_ptr.*);
                hasher.update(",");
            }
            hasher.update("}");
        },
    }
}

/// Port of upstream `expandWorkspaceFolder` in `jsonClient.ts`.
fn expandWorkspaceFolder(arena: Allocator, pattern_in: []const u8, workspace_folder_uri: ?[]const u8) ![]const u8 {
    const folder_uri = workspace_folder_uri orelse return try arena.dupe(u8, pattern_in);
    const exclusion: []const u8 = if (std.mem.startsWith(u8, pattern_in, "!")) "!" else "";
    const pattern = pattern_in[exclusion.len..];
    const prefix = "${workspaceFolder}/";
    if (!std.mem.startsWith(u8, pattern, prefix)) {
        return try arena.dupe(u8, pattern_in);
    }

    const parsed = std.Uri.parse(folder_uri) catch return try arena.dupe(u8, pattern_in);
    const raw_path = switch (parsed.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const trimmed_path = if (raw_path.len > 1 and raw_path[raw_path.len - 1] == '/')
        raw_path[0 .. raw_path.len - 1]
    else
        raw_path;

    var escaped: std.ArrayListUnmanaged(u8) = .empty;
    try escaped.appendSlice(arena, exclusion);
    for (trimmed_path, 0..) |ch, idx| {
        // Lowercase leading Windows drive letter `/[A-Z]:`
        if (idx == 1 and trimmed_path.len >= 3 and trimmed_path[0] == '/' and trimmed_path[2] == ':' and std.ascii.isUpper(ch)) {
            try escaped.append(arena, std.ascii.toLower(ch));
            continue;
        }
        if (ch == '#') {
            try escaped.appendSlice(arena, "%23");
            continue;
        }
        if (ch == '?') {
            try escaped.appendSlice(arena, "%3F");
            continue;
        }
        // Escape glob special characters in folder path
        if (ch == '[' or ch == ']' or ch == '*' or ch == '{' or ch == '}') {
            try escaped.append(arena, '[');
            try escaped.append(arena, ch);
            try escaped.append(arena, ']');
            continue;
        }
        try escaped.append(arena, ch);
    }
    try escaped.append(arena, '/');
    try escaped.appendSlice(arena, pattern[prefix.len..]);
    return escaped.items;
}

// --- Tests ---

const MapConfigMock = struct {
    allocator: Allocator,
    global: std.StringHashMapUnmanaged(std.json.Value) = .empty,
    json_overrides: std.StringHashMapUnmanaged(std.json.Value) = .empty,
    jsonc_overrides: std.StringHashMapUnmanaged(std.json.Value) = .empty,

    fn deinit(self: *MapConfigMock) void {
        self.global.deinit(self.allocator);
        self.json_overrides.deinit(self.allocator);
        self.jsonc_overrides.deinit(self.allocator);
    }

    fn interface(self: *MapConfigMock) IConfigurationService {
        return .{
            .context = self,
            .get_value = getValueFn,
            .get_value_with_overrides = getValueWithOverridesFn,
        };
    }

    fn getValueFn(ctx: *anyopaque, key: []const u8) ?*const std.json.Value {
        const self: *MapConfigMock = @ptrCast(@alignCast(ctx));
        return self.global.getPtr(key);
    }

    fn getValueWithOverridesFn(ctx: *anyopaque, key: []const u8, overrides: config_mod.Overrides) ?*const std.json.Value {
        const self: *MapConfigMock = @ptrCast(@alignCast(ctx));
        if (overrides.override_identifier) |lang| {
            if (std.mem.eql(u8, lang, "json")) {
                if (self.json_overrides.getPtr(key)) |v| return v;
            } else if (std.mem.eql(u8, lang, "jsonc")) {
                if (self.jsonc_overrides.getPtr(key)) |v| return v;
            }
        }
        return self.global.getPtr(key);
    }
};

fn buildSettingsSchema(arena: Allocator, registry: *configuration_registry.ConfigurationRegistry) !?json_language.JsonValue {
    const properties = try registry.getConfigurationPropertiesInOrder(arena);
    if (properties.len == 0) return null;

    var schema_object: std.json.ObjectMap = .empty;
    try schema_object.put(arena, "type", .{ .string = "object" });
    var property_map: std.json.ObjectMap = .empty;
    for (properties) |entry| {
        const property = entry.property;
        var schema: std.json.ObjectMap = .empty;
        if (property.value_types) |types| {
            var type_values = std.json.Array.init(arena);
            for (types) |value_type| try type_values.append(.{ .string = value_type });
            try schema.put(arena, "type", .{ .array = type_values });
        } else if (property.value_type.len > 0) {
            try schema.put(arena, "type", .{ .string = property.value_type });
        }
        if (property.enum_values) |values| {
            var enum_values = std.json.Array.init(arena);
            for (values) |value| try enum_values.append(value);
            try schema.put(arena, "enum", .{ .array = enum_values });
        }
        if (property.minimum) |value| try schema.put(arena, "minimum", .{ .float = value });
        if (property.maximum) |value| try schema.put(arena, "maximum", .{ .float = value });
        if (property.items) |value| try schema.put(arena, "items", value);
        if (property.any_of) |value| try schema.put(arena, "anyOf", value);
        try schema.put(arena, "default", property.default);
        if (property.markdown_description orelse property.description) |description| {
            try schema.put(arena, "description", .{ .string = description });
        }
        if (property.deprecation_message) |message| {
            try schema.put(arena, "deprecationMessage", .{ .string = message });
        }
        try property_map.put(arena, entry.key, .{ .object = schema });
    }
    try schema_object.put(arena, "properties", .{ .object = property_map });
    try schema_object.put(arena, "additionalProperties", .{ .bool = true });
    return try json_language.jsonValueFromStdJson(arena, .{ .object = schema_object });
}

test "jsonLanguageSettings: exact setting names, +1 limits, language overrides, proxy, trusted domains, and ignored wire names" {
    const allocator = std.testing.allocator;
    var mock = MapConfigMock{ .allocator = allocator };
    defer mock.deinit();

    // User settings
    try mock.global.put(allocator, "json.validate.enable", .{ .bool = false });
    try mock.global.put(allocator, "json.format.enable", .{ .bool = false });
    try mock.global.put(allocator, "json.format.keepLines", .{ .bool = true });
    try mock.global.put(allocator, "json.maxItemsComputed", .{ .integer = 1234 });
    try mock.global.put(allocator, "editor.foldingMaximumRegions", .{ .integer = 200 });
    try mock.jsonc_overrides.put(allocator, "editor.foldingMaximumRegions", .{ .integer = 350 });
    try mock.json_overrides.put(allocator, "editor.colorDecoratorsLimit", .{ .integer = 80 });
    try mock.global.put(allocator, "editor.colorDecoratorsLimit", .{ .integer = 90 });
    try mock.global.put(allocator, "json.schemaDownload.enable", .{ .bool = false });
    try mock.global.put(allocator, "http.proxy", .{ .string = "  http://proxy.internal:3128  " });
    try mock.global.put(allocator, "http.proxyAuthorization", .{ .string = "Basic abc123" });

    // Internal wire names MUST be ignored
    try mock.global.put(allocator, "json.resultLimit", .{ .integer = 99999 });
    try mock.global.put(allocator, "json.jsonFoldingLimit", .{ .integer = 99999 });
    try mock.global.put(allocator, "json.jsonColorDecoratorLimit", .{ .integer = 99999 });
    try mock.global.put(allocator, "keepLines.enable", .{ .bool = false });

    var td_obj: std.json.ObjectMap = .empty;
    defer td_obj.deinit(allocator);
    try td_obj.put(allocator, "https://custom.corp/schemas/", .{ .bool = true });
    try td_obj.put(allocator, "https://json.schemastore.org/", .{ .bool = false });
    try mock.global.put(allocator, "json.schemaDownload.trustedDomains", .{ .object = td_obj });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const mapped = try mapFromConfiguration(arena.allocator(), mock.interface(), &.{"file:///workspace/proj"}, false, null, &.{});

    try std.testing.expect(!mapped.options.validate_enable);
    try std.testing.expect(!mapped.options.format_enable);
    try std.testing.expect(mapped.options.format_keep_lines);
    try std.testing.expectEqual(@as(usize, 1235), mapped.options.result_limit);
    try std.testing.expectEqual(@as(usize, 201), mapped.options.json_folding_limit);
    try std.testing.expectEqual(@as(usize, 351), mapped.options.jsonc_folding_limit);
    try std.testing.expectEqual(@as(usize, 81), mapped.options.json_color_decorator_limit);
    try std.testing.expectEqual(@as(usize, 91), mapped.options.jsonc_color_decorator_limit);

    // Upstream default severities remain unset (null) so JsonService applies
    // its language-specific defaults (jsonc comments ignored, jsonc trailing
    // commas warning, json trailing commas error, schema validation/request warning).
    try std.testing.expect(mapped.options.comments_severity == null);
    try std.testing.expect(mapped.options.trailing_commas_severity == null);
    try std.testing.expect(mapped.options.schema_validation_severity == null);
    try std.testing.expect(mapped.options.schema_request_severity == null);

    // Policy & proxy forwarding
    try std.testing.expect(!mapped.policy.schema_download_enable);
    try std.testing.expect(!mapped.policy.workspace_trusted);
    try std.testing.expectEqualStrings("http://proxy.internal:3128", mapped.policy.proxy_url.?);
    try std.testing.expectEqualStrings("Basic abc123", mapped.policy.proxy_authorization.?);

    // Trusted domains: custom added, schemastore explicitly overridden to false, other defaults still true
    const rules = mapped.policy.trusted_domains.?;
    try std.testing.expect(schema_req.matchesUrlPattern("https://custom.corp/schemas/a.json", rules));
    try std.testing.expect(!schema_req.matchesUrlPattern("https://json.schemastore.org/package.json", rules));
    try std.testing.expect(schema_req.matchesUrlPattern("https://json-schema.org/draft-07/schema", rules));
}

test "jsonLanguageSettings: json.schemas expansion, relative URL resolution, inline schema, and defaults" {
    const allocator = std.testing.allocator;
    var mock = MapConfigMock{ .allocator = allocator };
    defer mock.deinit();

    // Parse a realistic `json.schemas` array
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[
        \\  {
        \\    "fileMatch": ["${workspaceFolder}/config/*.json", "!${workspaceFolder}/config/ignore.json"],
        \\    "url": "./schemas/app.schema.json"
        \\  },
        \\  {
        \\    "fileMatch": ["inline.json"],
        \\    "schema": { "type": "object", "properties": { "a": { "type": "number" } } }
        \\  },
        \\  {
        \\    "fileMatch": ["remote.json"],
        \\    "url": "https://private.internal/schema.json"
        \\  }
        \\]
    , .{});
    defer parsed.deinit();
    try mock.global.put(allocator, "json.schemas", parsed.value);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const mapped = try mapFromConfiguration(arena.allocator(), mock.interface(), &.{"file:///Users/dev/my[proj]"}, true, null, &.{});

    // Default limits when unset -> 5000 + 1
    try std.testing.expect(mapped.options.validate_enable);
    try std.testing.expect(mapped.options.format_enable);
    try std.testing.expect(!mapped.options.format_keep_lines);
    try std.testing.expectEqual(@as(usize, 5001), mapped.options.result_limit);
    try std.testing.expectEqual(@as(usize, 5001), mapped.options.json_folding_limit);
    try std.testing.expectEqual(@as(usize, 5001), mapped.options.jsonc_folding_limit);

    // Schemas
    try std.testing.expectEqual(@as(usize, 3), mapped.schemas.len);
    try std.testing.expectEqualStrings("file:///Users/dev/my[proj]/schemas/app.schema.json", mapped.schemas[0].url.?);
    try std.testing.expectEqualStrings("/Users/dev/my[[]proj[]]/config/*.json", mapped.schemas[0].file_match.?[0]);
    try std.testing.expectEqualStrings("!/Users/dev/my[[]proj[]]/config/ignore.json", mapped.schemas[0].file_match.?[1]);

    try std.testing.expect(std.mem.startsWith(u8, mapped.schemas[1].url.?, "vscode://schemas/custom/"));
    try std.testing.expect(mapped.schemas[1].schema != null);

    // Configured HTTP URL is implicitly trusted
    try std.testing.expectEqual(@as(usize, 1), mapped.policy.configured_schema_urls.len);
    try std.testing.expectEqualStrings("https://private.internal/schema.json", mapped.policy.configured_schema_urls[0]);
    try std.testing.expect(mapped.policy.trusted_domains == null);
    try std.testing.expect(mapped.policy.schema_download_enable);
    try std.testing.expect(mapped.policy.workspace_trusted);
}

test "JSON language settings: registry generates the settings schema" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var config = MapConfigMock{ .allocator = allocator };
    defer config.deinit();

    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    const properties = [_]configuration_registry.PropertySchema{
        .{ .key = "editor.tabSize", .value_type = "number", .description = "The editor tab size.", .default = .{ .integer = 4 } },
        .{ .key = "files.autoSave", .value_type = "string", .enum_values = &.{ .{ .string = "off" }, .{ .string = "afterDelay" } }, .default = .{ .string = "off" } },
        .{ .key = "editor.guides.bracketPairs", .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .enum_values = &.{ .{ .bool = true }, .{ .string = "active" }, .{ .bool = false } }, .default = .{ .bool = false } },
    };
    try registry.registerConfiguration("editor", &properties);

    const mapped = try mapFromConfiguration(arena.allocator(), config.interface(), &.{}, true, registry, &.{});
    try std.testing.expectEqual(@as(usize, 1), mapped.schemas.len);
    try std.testing.expect(mapped.schemas[0].url == null);
    try std.testing.expectEqualStrings("**/.minecode/settings.json", mapped.schemas[0].file_match.?[1]);
    const schema = mapped.schemas[0].schema.?.object;
    const property_map = schema.get("properties").?.object;
    try std.testing.expectEqualStrings("number", property_map.get("editor.tabSize").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("The editor tab size.", property_map.get("editor.tabSize").?.object.get("description").?.string);
    try std.testing.expectEqual(@as(usize, 2), property_map.get("files.autoSave").?.object.get("enum").?.array.len);
    const guides = property_map.get("editor.guides.bracketPairs").?.object;
    const types = guides.get("type").?.array;
    try std.testing.expectEqual(@as(usize, 2), types.len);
    const enum_values = guides.get("enum").?.array;
    try std.testing.expectEqual(@as(usize, 3), enum_values.len);
    try std.testing.expect(enum_values[0].bool);
    try std.testing.expectEqualStrings("active", enum_values[1].string);
    try std.testing.expect(!enum_values[2].bool);
}
