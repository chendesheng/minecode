// Port of the editor model and diff editor configuration schema fields in
// `src/vs/editor/common/config/editorConfigurationSchema.ts`.
const std = @import("std");
const registry = @import("../../../platform/configuration/common/configurationRegistry.zig");
const defaults = @import("../core/misc/textModelDefaults.zig").EDITOR_MODEL_DEFAULTS;

// These are the public configuration defaults, not a snapshot of the current
// model's detected indentation. Language overrides are resolved by the
// configuration service before exposing them to an extension.
pub const editor_model_properties = [_]registry.PropertySchema{
    .{ .key = "editor.columnSelection", .description = "Enable that the selection with the mouse and keys is doing column selection.", .value_type = "boolean", .default = .{ .bool = false }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.multiCursorModifier", .markdown_description = "The modifier to be used to add multiple cursors with the mouse. The Go to Definition and Open Link mouse gestures will adapt such that they do not conflict with the [multicursor modifier](https://code.visualstudio.com/docs/editor/codebasics#_multicursor-modifier).", .value_type = "string", .enum_values = &.{ .{ .string = "ctrlCmd" }, .{ .string = "alt" } }, .default = .{ .string = "alt" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.renderControlCharacters", .description = "Controls whether the editor should render control characters.", .value_type = "boolean", .default = .{ .bool = true }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.tabSize", .markdown_description = "The number of spaces a tab is equal to. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "number", .default = .{ .integer = @intCast(defaults.tabSize) }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.indentSize", .markdown_description = "The number of spaces used for indentation or `\"tabSize\"` to use the value from `#editor.tabSize#`. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "string", .value_types = &.{ "string", "number" }, .default = .{ .string = "tabSize" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.insertSpaces", .markdown_description = "Insert spaces when pressing `Tab`. This setting is overridden based on the file contents when `#editor.detectIndentation#` is on.", .value_type = "boolean", .default = .{ .bool = defaults.insertSpaces }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.detectIndentation", .markdown_description = "Controls whether `#editor.tabSize#` and `#editor.insertSpaces#` will be automatically detected when a file is opened based on the file contents.", .value_type = "boolean", .default = .{ .bool = defaults.detectIndentation }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.trimAutoWhitespace", .description = "Remove trailing auto inserted whitespace.", .value_type = "boolean", .default = .{ .bool = defaults.trimAutoWhitespace }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.largeFileOptimizations", .description = "Special handling for large files to disable certain memory intensive features.", .value_type = "boolean", .default = .{ .bool = defaults.largeFileOptimizations }, .scope = .LANGUAGE_OVERRIDABLE },
    .{
        .key = "editor.renderWhitespace",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "none" }, .{ .string = "boundary" }, .{ .string = "selection" }, .{ .string = "trailing" }, .{ .string = "all" } },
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
        .description = "Controls whether original line numbers are hidden in inline diffs. When set to null, uses the editor's default: hidden in compact multi diff editors and visible in other diff editors.",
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
