// Port of the editor model and diff editor configuration schema fields in
// `src/vs/editor/common/config/editorConfigurationSchema.ts`.
const std = @import("std");
const registry = @import("../../../platform/configuration/common/configurationRegistry.zig");
const defaults = @import("../core/misc/textModelDefaults.zig").EDITOR_MODEL_DEFAULTS;

// These are the public configuration defaults, not a snapshot of the current
// model's detected indentation. Language overrides are resolved by the
// configuration service before exposing them to an extension.
pub const editor_model_properties = [_]registry.PropertySchema{
    .{ .key = "editor.tabSize", .markdown_description = "The number of spaces a tab is equal to. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "number", .default = .{ .integer = @intCast(defaults.tabSize) }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.indentSize", .markdown_description = "The number of spaces used for indentation or `\"tabSize\"` to use the value from `#editor.tabSize#`. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "string", .value_types = &.{ "string", "number" }, .default = .{ .string = "tabSize" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.insertSpaces", .markdown_description = "Insert spaces when pressing `Tab`. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "boolean", .default = .{ .bool = defaults.insertSpaces }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.detectIndentation", .markdown_description = "Controls whether `#editor.tabSize#` and `#editor.insertSpaces#` will be automatically detected when a file is opened based on the file contents.", .value_type = "boolean", .default = .{ .bool = defaults.detectIndentation }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.trimAutoWhitespace", .description = "Remove trailing auto inserted whitespace.", .value_type = "boolean", .default = .{ .bool = defaults.trimAutoWhitespace }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.largeFileOptimizations", .description = "Special handling for large files to disable certain memory intensive features.", .value_type = "boolean", .default = .{ .bool = defaults.largeFileOptimizations }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.semanticHighlighting.enabled", .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .enum_values = &.{ .{ .bool = true }, .{ .bool = false }, .{ .string = "configuredByTheme" } }, .enum_descriptions = &.{ "Semantic highlighting enabled for all color themes.", "Semantic highlighting disabled for all color themes.", "Semantic highlighting is configured by the current color theme's semanticHighlighting setting." }, .description = "Controls whether semantic highlighting is shown for languages that support it.", .default = .{ .string = "configuredByTheme" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.maxTokenizationLineLength", .value_type = "integer", .description = "Lines above this length will not be tokenized for performance reasons.", .default = .{ .integer = 20_000 }, .scope = .LANGUAGE_OVERRIDABLE },
};

pub const diff_editor_properties = [_]registry.PropertySchema{
    .{
        .key = "diffEditor.hideOriginalLineNumbers",
        .description = "Controls whether original line numbers are hidden in inline diffs. When set to null, uses the editor's default: hidden in compact multi diff editors and visible in other diff editors.",
        .value_type = "boolean",
        .value_types = &.{ "boolean", "null" },
        .default = .null,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
};

/// Upstream editorConfigurationSchema.ts assembles the editor's contribution
/// from model properties and every public EditorOption schema.
pub fn registerEditorConfiguration(configuration: *registry.ConfigurationRegistry) !void {
    const options = @import("editorOptions.zig").editorOptionsRegistry;
    var properties: std.ArrayList(registry.PropertySchema) = .empty;
    defer properties.deinit(configuration.allocator);
    try properties.appendSlice(configuration.allocator, &editor_model_properties);
    for (options) |schemas| try properties.appendSlice(configuration.allocator, schemas);
    try configuration.registerConfigurationNode(.{ .id = "editor", .title = "Text Editor", .order = 1, .properties = properties.items });
}

test "editor configuration schema exposes the model defaults" {
    const a = std.testing.allocator;
    const configuration = try registry.ConfigurationRegistry.init(a);
    defer configuration.deinit();
    try registerEditorConfiguration(configuration);
    var model = try configuration.buildDefaultModel(a);
    defer model.deinit();
    try std.testing.expectEqual(@as(i64, 4), model.getValue("editor.tabSize").?.integer);
    try std.testing.expectEqualStrings("tabSize", model.getValue("editor.indentSize").?.string);
    try std.testing.expect(model.getValue("editor.insertSpaces").?.bool);
    try std.testing.expect(model.getValue("editor.detectIndentation").?.bool);
    try std.testing.expectEqual(registry.ConfigurationScope.LANGUAGE_OVERRIDABLE, configuration.getConfigurationProperties().get("editor.tabSize").?.scope);
}

test "editor option registry contributes every public schema once" {
    const a = std.testing.allocator;
    const configuration = try registry.ConfigurationRegistry.init(a);
    defer configuration.deinit();
    try registerEditorConfiguration(configuration);
    const options = @import("editorOptions.zig").editorOptionsRegistry;
    var names = std.StringHashMap(void).init(a);
    defer names.deinit();
    for (editor_model_properties) |property| try names.putNoClobber(property.key, {});
    for (options) |schemas| {
        for (schemas) |schema| {
            try names.putNoClobber(schema.key, {});
            const property = configuration.getConfigurationProperties().get(schema.key).?;
            try std.testing.expect(property.description != null or property.markdown_description != null);
            try std.testing.expectEqual(registry.ConfigurationScope.LANGUAGE_OVERRIDABLE, property.scope);
        }
    }
    try std.testing.expectEqual(names.count(), configuration.getConfigurationProperties().count());
    const guides = configuration.getConfigurationProperties().get("editor.guides.bracketPairs").?;
    try std.testing.expect(!guides.default.bool);
    try std.testing.expect(guides.enum_values.?[0].bool);
    try std.testing.expectEqualStrings("active", guides.enum_values.?[1].string);
    try std.testing.expect(!guides.enum_values.?[2].bool);
    // Internal options and unsupported terminal effects are not advertised.
    try std.testing.expect(configuration.getConfigurationProperties().get("editor.guides.bracketPairsHorizontal") == null);
    try std.testing.expect(configuration.getConfigurationProperties().get("editor.layoutInfo") == null);
    var model = try configuration.buildDefaultModel(a);
    defer model.deinit();
    try std.testing.expectEqualStrings("on", model.getValue("editor.wordWrap").?.string);
    try std.testing.expectEqualStrings("replace", model.getValue("editor.suggest.insertMode").?.string);
    try std.testing.expectEqualStrings("offWhenInlineCompletions", model.getValue("editor.quickSuggestions").?.object.get("other").?.string);
}
