// Port of the default/scope subset of
// `src/vs/workbench/api/common/configurationExtensionPoint.ts`.
//
// Extension contributions are applied before the extension host starts or
// accepts a live description delta so `workspace.getConfiguration()` sees
// contributed defaults on first activation.
// Schema validation, NLS translations, policy metadata and the Settings editor
// projection are not ported; a value keeps its literal manifest default.
const std = @import("std");
const Allocator = std.mem.Allocator;
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const configurationRegistry = @import("../../../platform/configuration/common/configurationRegistry.zig");

const ConfigurationRegistry = configurationRegistry.ConfigurationRegistry;
const ConfigurationScope = configuration.ConfigurationScope;
const PropertySchema = configurationRegistry.PropertySchema;
const DefaultOverride = configurationRegistry.DefaultOverride;
const extension_points = @import("../../services/extensions/common/extensionsRegistry.zig");

/// The terminal also receives a manifest catalog before the extension host
/// starts. Install its defaults in the same registry as live descriptions.
pub fn registerCatalogDefaults(catalog: *const extension_points.Registry, registry: *ConfigurationRegistry) !void {
    for (catalog.extensions) |extension| {
        if (extension.configuration_defaults) |defaults| try registerExtensionDefaults(registry, defaults, extension.id());
    }
}

pub fn registerInitialDefaults(context: *const anyopaque, registry: *ConfigurationRegistry) !void {
    try registerCatalogDefaults(@ptrCast(@alignCast(context)), registry);
}

/// The two upstream extension points share one configuration registry. Their
/// handlers run in declaration order; the extension service reloads the
/// effective configuration once after the batch.
pub fn registerExtensionPoints(points: *extension_points.ExtensionsRegistry, registry: *ConfigurationRegistry) ![2]@import("../../../base/common/lifecycle.zig").IDisposable {
    const defaults = try points.registerExtensionPoint("configurationDefaults");
    const defaults_handler = try defaults.setHandler(.{ .context = registry, .handle = handleDefaults });
    errdefer defaults_handler.dispose();
    const configurations = try points.registerExtensionPoint("configuration");
    return .{ defaults_handler, try configurations.setHandler(.{ .context = registry, .handle = handleConfigurations }) };
}

fn handleDefaults(context: *anyopaque, _: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
    const registry: *ConfigurationRegistry = @ptrCast(@alignCast(context));
    for (delta.removed) |user| try changeExtensionDefaults(registry, user.value, user.description.identifier, user.description.display_name, .remove);
    for (delta.added) |user| try changeExtensionDefaults(registry, user.value, user.description.identifier, user.description.display_name, .add);
}

fn handleConfigurations(context: *anyopaque, _: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
    const registry: *ConfigurationRegistry = @ptrCast(@alignCast(context));
    for (delta.removed) |user| registry.deregisterConfigurations(user.description.identifier);
    for (delta.added) |user| try registerConfigurationValue(registry, user.value, user.description.identifier);
    try registry.refreshDefaultOverrides();
}

pub fn registerExtensionDefaults(registry: *ConfigurationRegistry, value: std.json.Value, identifier: []const u8) !void {
    try changeExtensionDefaults(registry, value, identifier, null, .add);
}

test "Configuration extension points: add, replace and remove sourced defaults and schemas" {
    const a = std.testing.allocator;
    var points = extension_points.ExtensionsRegistry.init(a);
    defer points.deinit();
    const registry = try ConfigurationRegistry.init(a);
    defer registry.deinit();
    try registry.registerConfiguration("builtin", &.{.{ .key = "builtin.shared", .value_type = "boolean", .default = .{ .bool = true } }});
    const handlers = try registerExtensionPoints(&points, registry);
    defer for (handlers) |handler| handler.dispose();
    const defaults = points.getExtensionPoint("configurationDefaults").?;
    const configs = points.getExtensionPoint("configuration").?;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const properties = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"properties\":{\"fixture.enabled\":{\"type\":\"boolean\",\"default\":false},\"builtin.shared\":{\"type\":\"boolean\",\"default\":false}}}", .{});
    const overrides = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"fixture.enabled\":true,\"builtin.shared\":false}", .{});
    var config_user: extension_points.ExtensionPointUser = .{ .description = .{ .identifier = "pub.fixture", .location = "/fixture", .version = "1" }, .value = properties };
    var defaults_user = config_user;
    defaults_user.value = overrides;
    try defaults.acceptUsers(&.{defaults_user});
    try configs.acceptUsers(&.{config_user});
    try std.testing.expect(registry.getConfigurationProperties().get("fixture.enabled").?.default.bool);
    try std.testing.expectEqualStrings("boolean", registry.getConfigurationProperties().get("fixture.enabled").?.value_type);
    try std.testing.expect(!registry.getConfigurationProperties().get("builtin.shared").?.default.bool);

    config_user.description.version = "2";
    defaults_user.description.version = "2";
    defaults_user.value = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"fixture.enabled\":false}", .{});
    try defaults.acceptUsers(&.{defaults_user});
    try configs.acceptUsers(&.{config_user});
    try std.testing.expect(!registry.getConfigurationProperties().get("fixture.enabled").?.default.bool);
    try std.testing.expect(registry.getConfigurationProperties().get("builtin.shared").?.default.bool);

    try defaults.acceptUsers(&.{});
    try configs.acceptUsers(&.{});
    try std.testing.expect(registry.getConfigurationProperties().get("fixture.enabled") == null);
    try std.testing.expect(registry.getConfigurationProperties().get("builtin.shared").?.default.bool);
}

fn changeExtensionDefaults(registry: *ConfigurationRegistry, value: std.json.Value, identifier: []const u8, display_name: ?[]const u8, operation: enum { add, remove }) !void {
    if (value != .object or value.object.count() == 0) return;
    var arena = std.heap.ArenaAllocator.init(registry.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overrides = try a.alloc(DefaultOverride, value.object.count());
    for (value.object.keys(), value.object.values(), overrides) |key, item, *entry| entry.* = .{ .key = key, .value = item };
    const source: configurationRegistry.ConfigurationDefaultSource = .{ .extension = .{ .id = try std.ascii.allocLowerString(a, identifier), .display_name = display_name } };
    switch (operation) {
        .add => if (!registry.hasDefaultConfigurations(overrides, source)) try registry.registerDefaultConfigurationsWithSource(overrides, source),
        .remove => try registry.deregisterDefaultConfigurations(overrides, source),
    }
}

/// Registers `contributes.configuration` and `contributes.configurationDefaults`
/// from one extension manifest. Invalid nodes are skipped, like upstream's
/// collector (a bad contribution must not invalidate the extension).
pub fn registerManifest(
    registry: *ConfigurationRegistry,
    manifest: std.json.Value,
    extension_id: []const u8,
) !void {
    if (manifest != .object) return;
    const contributes = manifest.object.get("contributes") orelse return;
    if (contributes != .object) return;
    if (contributes.object.get("configuration")) |value| {
        try registerConfigurationValue(registry, value, extension_id);
    }
    if (contributes.object.get("configurationDefaults")) |value| {
        try registerConfigurationDefaults(registry, value);
    }
}

pub fn registerConfigurationValue(
    registry: *ConfigurationRegistry,
    value: std.json.Value,
    extension_id: []const u8,
) !void {
    switch (value) {
        .object => try registerNode(registry, value.object, extension_id),
        .array => |array| {
            for (array.items) |item| {
                if (item != .object) continue;
                try registerNode(registry, item.object, extension_id);
            }
        },
        else => {},
    }
}

fn registerNode(
    registry: *ConfigurationRegistry,
    node: std.json.ObjectMap,
    extension_id: []const u8,
) !void {
    const properties_value = node.get("properties") orelse return;
    if (properties_value != .object) return;

    var arena = std.heap.ArenaAllocator.init(registry.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var properties = std.array_list.Managed(PropertySchema).init(scratch);

    var iterator = properties_value.object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (key.len == 0) continue;
        if (entry.value_ptr.* != .object) continue;
        const property = entry.value_ptr.object;
        const value_types = try schemaTypes(scratch, property.get("type"));
        const default_value = property.get("default");
        const scope = if (property.get("scope")) |scope_value|
            if (scope_value == .string) parseScope(scope_value.string) else .WINDOW
        else
            .WINDOW;
        const included = if (property.get("included")) |included_value|
            included_value != .bool or included_value.bool
        else
            true;
        try properties.append(.{
            .key = try scratch.dupe(u8, key),
            .value_type = if (value_types.len > 0) value_types[0] else "object",
            .value_types = if (value_types.len > 0) value_types else null,
            .minimum = floatField(property, "minimum"),
            .maximum = floatField(property, "maximum"),
            .any_of = try jsonField(scratch, property, "anyOf"),
            .enum_values = if (property.get("enum")) |value| if (value == .array) value.array.items else null else null,
            .enum_descriptions = try stringArrayField(scratch, property, "enumDescriptions"),
            .enum_item_labels = try stringArrayField(scratch, property, "enumItemLabels"),
            .markdown_enum_descriptions = try stringArrayField(scratch, property, "markdownEnumDescriptions"),
            .tags = try stringArrayField(scratch, property, "tags"),
            .keywords = try stringArrayField(scratch, property, "keywords"),
            .default = if (default_value) |item| try configuration.cloneValue(scratch, item) else null,
            .scope = scope,
            .included = included,
            .restricted = boolField(property, "restricted"),
            .disallow_configuration_default = boolField(property, "disallowConfigurationDefault"),
            .ignore_sync = boolField(property, "ignoreSync"),
            .disallow_sync_ignore = boolField(property, "disallowSyncIgnore"),
            .title = try stringField(scratch, property, "title"),
            .description = try stringField(scratch, property, "description"),
            .markdown_description = try stringField(scratch, property, "markdownDescription"),
            .deprecation_message = try stringField(scratch, property, "deprecationMessage"),
            .markdown_deprecation_message = try stringField(scratch, property, "markdownDeprecationMessage"),
            .deprecation_message_severity = try stringField(scratch, property, "deprecationMessageSeverity"),
            .deprecation_message_show_in_settings = boolField(property, "deprecationMessageShowInSettings"),
            .order = numberField(property, "order"),
            .edit_presentation = try stringField(scratch, property, "editPresentation"),
            .unique_items = boolFieldOpt(property, "uniqueItems"),
            .items = try jsonField(scratch, property, "items"),
            .object_properties = try jsonField(scratch, property, "properties"),
            .pattern_properties = try jsonField(scratch, property, "patternProperties"),
            .additional_properties = try jsonField(scratch, property, "additionalProperties"),
            .property_names = try jsonField(scratch, property, "propertyNames"),
        });
    }

    if (properties.items.len > 0) {
        try registry.registerConfigurationNode(.{
            .id = extension_id,
            .title = try stringField(scratch, node, "title"),
            .order = numberField(node, "order"),
            .extension_info = .{ .id = extension_id },
            .properties = properties.items,
        });
    }
}

fn schemaTypes(scratch: Allocator, value: ?std.json.Value) ![]const []const u8 {
    const item = value orelse return &.{};
    switch (item) {
        .string => |name| {
            const types = try scratch.alloc([]const u8, 1);
            types[0] = try scratch.dupe(u8, name);
            return types;
        },
        .array => |array| {
            var types: std.ArrayList([]const u8) = .empty;
            for (array.items) |candidate| {
                if (candidate == .string) try types.append(scratch, try scratch.dupe(u8, candidate.string));
            }
            return types.toOwnedSlice(scratch);
        },
        else => return &.{},
    }
}

fn stringField(scratch: Allocator, object: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return try scratch.dupe(u8, value.string);
}

fn stringArrayField(scratch: Allocator, object: std.json.ObjectMap, name: []const u8) !?[]const []const u8 {
    const value = object.get(name) orelse return null;
    if (value != .array) return null;
    var result: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        switch (item) {
            .string => |text| try result.append(scratch, try scratch.dupe(u8, text)),
            .integer => |number| try result.append(scratch, try std.fmt.allocPrint(scratch, "{d}", .{number})),
            .float => |number| try result.append(scratch, try std.fmt.allocPrint(scratch, "{d}", .{number})),
            else => {},
        }
    }
    return try result.toOwnedSlice(scratch);
}

fn jsonField(scratch: Allocator, object: std.json.ObjectMap, name: []const u8) !?std.json.Value {
    const value = object.get(name) orelse return null;
    return try configuration.cloneValue(scratch, value);
}

fn floatField(object: std.json.ObjectMap, name: []const u8) ?f64 {
    return switch (object.get(name) orelse return null) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => null,
    };
}

fn numberField(object: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |number| number,
        .float => |number| @intFromFloat(number),
        else => null,
    };
}

fn boolFieldOpt(object: std.json.ObjectMap, name: []const u8) ?bool {
    const value = object.get(name) orelse return null;
    return if (value == .bool) value.bool else null;
}

pub fn registerConfigurationDefaults(
    registry: *ConfigurationRegistry,
    value: std.json.Value,
) !void {
    if (value != .object) return;
    var arena = std.heap.ArenaAllocator.init(registry.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var overrides = std.array_list.Managed(DefaultOverride).init(scratch);
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        try overrides.append(.{
            .key = try scratch.dupe(u8, entry.key_ptr.*),
            .value = try configuration.cloneValue(scratch, entry.value_ptr.*),
        });
    }
    if (overrides.items.len > 0) {
        try registry.registerDefaultConfigurations(overrides.items);
    }
}

fn schemaType(value: ?std.json.Value) []const u8 {
    const item = value orelse return "object";
    switch (item) {
        .string => |name| return name,
        .array => |array| {
            for (array.items) |candidate| {
                if (candidate == .string) return candidate.string;
            }
        },
        else => {},
    }
    return "object";
}

fn boolField(object: std.json.ObjectMap, name: []const u8) bool {
    const value = object.get(name) orelse return false;
    return value == .bool and value.bool;
}

fn parseScope(value: []const u8) ConfigurationScope {
    if (std.mem.eql(u8, value, "application")) return .APPLICATION;
    if (std.mem.eql(u8, value, "machine")) return .MACHINE;
    if (std.mem.eql(u8, value, "machine-overridable")) return .MACHINE_OVERRIDABLE;
    if (std.mem.eql(u8, value, "resource")) return .RESOURCE;
    if (std.mem.eql(u8, value, "language-overridable")) return .LANGUAGE_OVERRIDABLE;
    return .WINDOW;
}

test "configuration extension point registers defaults and scopes" {
    const allocator = std.testing.allocator;
    const registry = try ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    const manifest =
        \\{
        \\  "contributes": {
        \\    "configuration": [
        \\      { "properties": {
        \\          "js/ts.format.enabled": { "type": "boolean", "default": true, "scope": "language-overridable" },
        \\          "js/ts.validate.enabled": { "type": "boolean", "default": true }
        \\      } }
        \\    ],
        \\    "configurationDefaults": {
        \\      "files.eol": "\n"
        \\    }
        \\  }
        \\}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();
    try registerManifest(registry, parsed.value, "vscode.typescript-language-features");

    var model = try registry.buildDefaultModel(allocator);
    defer model.deinit();
    try std.testing.expect(model.getValue("js/ts.format.enabled").?.bool);
    try std.testing.expect(model.getValue("js/ts.validate.enabled").?.bool);
    try std.testing.expectEqualStrings("\n", model.getValue("files.eol").?.string);
    try std.testing.expectEqual(
        ConfigurationScope.LANGUAGE_OVERRIDABLE,
        registry.getConfigurationProperties().get("js/ts.format.enabled").?.scope,
    );
}

test "configuration extension point preserves Settings editor metadata" {
    const allocator = std.testing.allocator;
    const registry = try ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    const manifest =
        \\{
        \\  "contributes": {
        \\    "configuration": {
        \\      "title": "Editor",
        \\      "order": 1,
        \\      "properties": {
        \\        "sample.fontSize": {
        \\          "type": "number",
        \\          "default": 14,
        \\          "description": "Controls the font size.",
        \\          "markdownDescription": "Controls the **font** size.",
        \\          "scope": "language-overridable",
        \\          "tags": ["experimental"],
        \\          "enum": [12, 14, 16],
        \\          "enumDescriptions": ["Small", "Default", "Large"],
        \\          "enumItemLabels": ["S", "M", "L"],
        \\          "order": 5,
        \\          "editPresentation": "singlelineText",
        \\          "uniqueItems": true,
        \\          "deprecationMessage": "Use another setting."
        \\        }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();
    try registerManifest(registry, parsed.value, "sample.extension");

    const property = registry.getConfigurationProperties().get("sample.fontSize").?;
    try std.testing.expectEqualStrings("Controls the font size.", property.description.?);
    try std.testing.expectEqualStrings("Controls the **font** size.", property.markdown_description.?);
    try std.testing.expectEqualStrings("Use another setting.", property.deprecation_message.?);
    try std.testing.expectEqual(@as(?i64, 5), property.order);
    try std.testing.expectEqualStrings("singlelineText", property.edit_presentation.?);
    try std.testing.expectEqual(@as(?bool, true), property.unique_items);
    try std.testing.expectEqualStrings("Editor", property.section_title.?);
    try std.testing.expectEqualStrings("sample.extension", property.extension_id.?);
    try std.testing.expectEqual(@as(usize, 3), property.enum_values.?.len);
    try std.testing.expectEqual(@as(i64, 12), property.enum_values.?[0].integer);
    try std.testing.expectEqual(@as(i64, 14), property.enum_values.?[1].integer);
    try std.testing.expectEqual(@as(i64, 16), property.enum_values.?[2].integer);
    try std.testing.expectEqualStrings("Default", property.enum_descriptions.?[1]);
    try std.testing.expectEqualStrings("L", property.enum_item_labels.?[2]);
    try std.testing.expectEqual(@as(usize, 1), property.tags.?.len);
    try std.testing.expectEqualStrings("experimental", property.tags.?[0]);
}

const extension_features = @import("../../services/extensionManagement/common/extensionFeatures.zig");

fn shouldRenderSettings(manifest: std.json.Value) bool {
    return extension_features.contribution(manifest, "configuration") != .null;
}
fn addSettings(table: *extension_features.Table, node: std.json.Value) !void {
    const properties = extension_features.property(node, "properties");
    if (properties != .object) return;
    var iterator = properties.object.iterator();
    while (iterator.next()) |entry| {
        const schema = entry.value_ptr.*;
        const markdown_description = extension_features.asString(extension_features.property(schema, "markdownDescription"));
        const description = if (markdown_description.len > 0) markdown_description else extension_features.asString(extension_features.property(schema, "description"));
        const default_value = if (schema == .object) schema.object.get("default") orelse configurationRegistry.getDefaultValue(table.allocator, extension_features.asString(extension_features.property(schema, "type"))) else std.json.Value.null;
        try table.append(&.{ entry.key_ptr.*, description, try std.json.Stringify.valueAlloc(table.allocator, default_value, .{}) });
    }
}
fn renderSettings(allocator: Allocator, manifest: std.json.Value) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var table: extension_features.Table = .{ .allocator = arena.allocator(), .headers = &.{ "ID", "Description", "Default" } };
    const value = extension_features.contribution(manifest, "configuration");
    if (value == .array) {
        for (value.array.items) |node| try addSettings(&table, node);
    } else try addSettings(&table, value);
    table.sort();
    return table.markdown(allocator);
}
fn shouldRenderDefaults(manifest: std.json.Value) bool {
    return extension_features.contribution(manifest, "configurationDefaults") != .null;
}
fn renderDefaults(allocator: Allocator, manifest: std.json.Value) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var table: extension_features.Table = .{ .allocator = scratch, .headers = &.{ "Language", "ID", "Default" } };
    const defaults = extension_features.contribution(manifest, "configurationDefaults");
    if (defaults == .object) {
        var iterator = defaults.object.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            if (key.len > 2 and key[0] == '[' and key[key.len - 1] == ']' and value == .object) {
                var overrides = value.object.iterator();
                while (overrides.next()) |override| try table.append(&.{ key, override.key_ptr.*, try std.json.Stringify.valueAlloc(scratch, override.value_ptr.*, .{}) });
            } else try table.append(&.{ "", key, try std.json.Stringify.valueAlloc(scratch, value, .{}) });
        }
    }
    table.sort();
    return table.markdown(allocator);
}
pub const settings_feature: extension_features.Descriptor = .{ .id = "configuration", .label = "Settings", .should_render = shouldRenderSettings, .render = renderSettings };
pub const defaults_feature: extension_features.Descriptor = .{ .id = "configurationDefaults", .label = "Settings Default Overrides", .should_render = shouldRenderDefaults, .render = renderDefaults };
