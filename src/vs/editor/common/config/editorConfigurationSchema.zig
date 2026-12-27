// Port of the editor model and diff editor configuration schema fields in
// `src/vs/editor/common/config/editorConfigurationSchema.ts`.
const std = @import("std");
const registry = @import("../../../platform/configuration/common/configurationRegistry.zig");
const defaults = @import("../core/misc/textModelDefaults.zig").EDITOR_MODEL_DEFAULTS;
const diff = @import("diffEditor.zig").diffEditorDefaultOptions;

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
        .key = "diffEditor.maxComputationTime",
        .value_type = "number",
        .default = .{ .integer = diff.maxComputationTime },
        .description = "Timeout in milliseconds after which diff computation is cancelled. Use 0 for no timeout.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.maxFileSize",
        .value_type = "number",
        .default = .{ .integer = diff.maxFileSize },
        .description = "Maximum file size in MB for which to compute diffs. Use 0 for no limit.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.renderSideBySide",
        .value_type = "boolean",
        .default = .{ .bool = diff.renderSideBySide },
        .description = "Controls whether the diff editor shows the diff side by side or inline.",
        .agents_window_default = .{ .bool = true },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.renderSideBySideInlineBreakpoint",
        .value_type = "number",
        .default = .{ .integer = diff.renderSideBySideInlineBreakpoint },
        .description = "In automatic mode, use inline view when the diff editor is this many terminal columns wide or narrower.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.useInlineViewWhenSpaceIsLimited",
        .value_type = "boolean",
        .default = .{ .bool = diff.useInlineViewWhenSpaceIsLimited },
        .description = "If enabled and the editor width is too small, the inline view is used.",
        .agents_window_default = .{ .bool = true },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.hideOriginalLineNumbers",
        .description = "Controls whether original line numbers are hidden in inline diffs. When set to null, uses the editor's default: hidden in compact multi diff editors and visible in other diff editors.",
        .value_type = "boolean",
        .value_types = &.{ "boolean", "null" },
        .default = .null,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.renderMarginRevertIcon",
        .value_type = "boolean",
        .default = .{ .bool = diff.renderMarginRevertIcon },
        .description = "When enabled, the diff editor shows arrows in its glyph margin to revert changes.",
        .agents_window_default = .{ .bool = false },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.renderGutterMenu",
        .value_type = "boolean",
        .default = .{ .bool = diff.renderGutterMenu },
        .description = "When enabled, the diff editor shows a special gutter for revert and stage actions.",
        .agents_window_default = .{ .bool = false },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.ignoreTrimWhitespace",
        .value_type = "boolean",
        .default = .{ .bool = diff.ignoreTrimWhitespace },
        .description = "When enabled, the diff editor ignores changes in leading or trailing whitespace.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.renderIndicators",
        .value_type = "boolean",
        .default = .{ .bool = diff.renderIndicators },
        .description = "Controls whether the diff editor shows +/- indicators for added/removed changes.",
        .agents_window_default = .{ .bool = false },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.codeLens",
        .value_type = "boolean",
        .default = .{ .bool = diff.diffCodeLens },
        .description = "Controls whether the editor shows CodeLens.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.wordWrap",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "off" }, .{ .string = "on" }, .{ .string = "inherit" } },
        .default = .{ .string = @tagName(diff.diffWordWrap) },
        .markdown_enum_descriptions = &.{
            "Lines will never wrap.",
            "Lines will wrap at the viewport width.",
            "Lines will wrap according to the `#editor.wordWrap#` setting.",
        },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.diffAlgorithm",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "legacy" }, .{ .string = "advanced" }, .{ .string = "advanced-external" }, .{ .string = "advanced-wasm" } },
        .default = .{ .string = @tagName(diff.diffAlgorithm) },
        .markdown_enum_descriptions = &.{
            "Uses the legacy diffing algorithm.",
            "Uses the advanced diffing algorithm.",
            "Uses the advanced diffing algorithm from the external `@vscode/diff` package (pure JavaScript).",
            "Uses the advanced diffing algorithm from the external `@vscode/diff` package (WebAssembly).",
        },
        .experiment_mode = "startup",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.experimental.verifyDiffSampleRate",
        .value_type = "number",
        .default = .{ .integer = 0 },
        .minimum = 0,
        .maximum = 1,
        .description = "The probability (from 0 to 1) that a computed diff is checked for correctness and the result is reported in telemetry.",
        .included = false,
        .tags = &.{"experimental"},
        .experiment_mode = "auto",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.hideUnchangedRegions.enabled",
        .value_type = "boolean",
        .default = .{ .bool = diff.hideUnchangedRegions.enabled },
        .markdown_description = "Controls whether the diff editor shows unchanged regions.",
        .agents_window_default = .{ .bool = true },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.hideUnchangedRegions.revealLineCount",
        .value_type = "integer",
        .default = .{ .integer = diff.hideUnchangedRegions.revealLineCount },
        .markdown_description = "Controls how many lines are used for unchanged regions.",
        .minimum = 1,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.hideUnchangedRegions.minimumLineCount",
        .value_type = "integer",
        .default = .{ .integer = diff.hideUnchangedRegions.minimumLineCount },
        .markdown_description = "Controls how many lines are used as a minimum for unchanged regions.",
        .minimum = 1,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.hideUnchangedRegions.contextLineCount",
        .value_type = "integer",
        .default = .{ .integer = diff.hideUnchangedRegions.contextLineCount },
        .markdown_description = "Controls how many lines are used as context when comparing unchanged regions.",
        .minimum = 1,
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.experimental.showMoves",
        .value_type = "boolean",
        .default = .{ .bool = diff.experimental.showMoves },
        .markdown_description = "Controls whether the diff editor should show detected code moves.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.experimental.showEmptyDecorations",
        .value_type = "boolean",
        .default = .{ .bool = diff.experimental.showEmptyDecorations },
        .description = "Controls whether the diff editor shows empty decorations to see where characters got inserted or deleted.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "diffEditor.experimental.useTrueInlineView",
        .value_type = "boolean",
        .default = .{ .bool = diff.experimental.useTrueInlineView },
        .description = "If enabled and the editor uses the inline view, word changes are rendered inline.",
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
    try properties.appendSlice(configuration.allocator, &diff_editor_properties);
    for (options) |schemas| try properties.appendSlice(configuration.allocator, schemas);
    try configuration.registerConfigurationNode(.{ .id = "editor", .title = "Text Editor", .order = 1, .properties = properties.items });
}

pub fn registerDesktopFonts(configuration: *registry.ConfigurationRegistry) !void {
    try configuration.registerConfigurationNode(.{ .id = "editor", .title = "Text Editor", .order = 1, .properties = &@import("editorOptions.zig").desktop_font_options });
}

test "only a font-capable application window registers editor fonts" {
    const configuration = try registry.ConfigurationRegistry.init(std.testing.allocator);
    defer configuration.deinit();
    try registerEditorConfiguration(configuration);
    const properties = configuration.getConfigurationProperties();
    try std.testing.expect(!properties.contains("editor.fontFamily"));
    try std.testing.expect(!properties.contains("editor.fontSize"));
    try registerDesktopFonts(configuration);
    const registered = configuration.getConfigurationProperties();
    try std.testing.expectEqualStrings(@import("fontInfo.zig").EDITOR_FONT_DEFAULTS.fontFamily, registered.get("editor.fontFamily").?.default.string);
    try std.testing.expectEqual(registry.ConfigurationScope.LANGUAGE_OVERRIDABLE, registered.get("editor.fontSize").?.scope);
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
    for (diff_editor_properties) |property| {
        if (property.included) try names.putNoClobber(property.key, {});
    }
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
    try std.testing.expectEqualStrings("insert", model.getValue("editor.suggest.insertMode").?.string);
    try std.testing.expect(!model.getValue("editor.suggest.showStatusBar").?.bool);
    try std.testing.expect(model.getValue("editor.suggest.showInlineDetails").?.bool);
    try std.testing.expect(model.getValue("editor.suggest.showIcons").?.bool);
    try std.testing.expectEqualStrings("offWhenInlineCompletions", model.getValue("editor.quickSuggestions").?.object.get("other").?.string);
}
