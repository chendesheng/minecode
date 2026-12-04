// Port of the editor model and diff editor configuration schema fields in
// `src/vs/editor/common/config/editorConfigurationSchema.ts`.
const std = @import("std");
const registry = @import("../../../platform/configuration/common/configurationRegistry.zig");
const defaults = @import("../core/misc/textModelDefaults.zig").EDITOR_MODEL_DEFAULTS;

// These are the public configuration defaults, not a snapshot of the current
// model's detected indentation. Language overrides are resolved by the
// configuration service before exposing them to an extension.
pub const editor_model_properties = [_]registry.PropertySchema{
    .{ .key = "editor.columnSelection", .value_type = "boolean", .default = .{ .bool = false }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.multiCursorModifier", .value_type = "string", .enum_values = &.{ "ctrlCmd", "alt" }, .default = .{ .string = "alt" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.renderControlCharacters", .value_type = "boolean", .default = .{ .bool = true }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.tabSize", .value_type = "number", .default = .{ .integer = @intCast(defaults.tabSize) }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.indentSize", .value_type = "string", .value_types = &.{ "string", "number" }, .default = .{ .string = "tabSize" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.insertSpaces", .value_type = "boolean", .default = .{ .bool = defaults.insertSpaces }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.detectIndentation", .value_type = "boolean", .default = .{ .bool = defaults.detectIndentation }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.trimAutoWhitespace", .value_type = "boolean", .default = .{ .bool = defaults.trimAutoWhitespace }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.largeFileOptimizations", .value_type = "boolean", .default = .{ .bool = defaults.largeFileOptimizations }, .scope = .LANGUAGE_OVERRIDABLE },
    .{
        .key = "editor.renderWhitespace",
        .value_type = "string",
        .enum_values = &.{ "none", "boundary", "selection", "trailing", "all" },
        .enum_descriptions = &.{
            "",
            "Render whitespace characters except for single spaces between words.",
            "Render whitespace characters only on selected text.",
            "Render only trailing whitespace characters.",
            "",
        },
        .description = "Controls how the editor should render whitespace characters.",
        .default = .{ .string = "selection" },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
};

pub const diff_editor_properties = [_]registry.PropertySchema{
    .{
        .key = "diffEditor.hideOriginalLineNumbers",
        .value_type = "boolean",
        .value_types = &.{ "boolean", "null" },
        .default = .null,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
};

test "editor configuration schema exposes the model defaults" {
    const a = std.testing.allocator;
    const configuration = try registry.ConfigurationRegistry.init(a);
    defer configuration.deinit();
    try configuration.registerConfiguration("editor", &editor_model_properties);
    var model = try configuration.buildDefaultModel(a);
    defer model.deinit();
    try std.testing.expectEqual(@as(i64, 4), model.getValue("editor.tabSize").?.integer);
    try std.testing.expectEqualStrings("tabSize", model.getValue("editor.indentSize").?.string);
    try std.testing.expect(model.getValue("editor.insertSpaces").?.bool);
    try std.testing.expect(model.getValue("editor.detectIndentation").?.bool);
    try std.testing.expectEqual(registry.ConfigurationScope.LANGUAGE_OVERRIDABLE, configuration.getConfigurationProperties().get("editor.tabSize").?.scope);
}
