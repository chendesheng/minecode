// Configuration keys owned by the portable Markdown language features.
// Upstream declares these in `extensions/markdown-language-features/package.json`;
// the native service keeps the same keys and defaults so settings and the
// per-resource configuration service behave identically.

const std = @import("std");
const schema = @import("../../../vs/platform/configuration/common/configurationRegistry.zig");

fn propertyForKey(key: []const u8) ?schema.PropertySchema {
    for (properties) |property| {
        if (std.mem.eql(u8, property.key, key)) return property;
    }
    return null;
}

pub const properties = [_]schema.PropertySchema{
    .{
        .key = "markdown.suggest.paths.enabled",
        .value_type = "boolean",
        .default = .{ .bool = true },
        .scope = .RESOURCE,
        .description = "Controls whether path suggestions are shown for links in Markdown.",
    },
    .{
        .key = "markdown.suggest.paths.includeWorkspaceHeaderCompletions",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "never" }, .{ .string = "onDoubleHash" }, .{ .string = "onSingleOrDoubleHash" } },
        .default = .{ .string = "onDoubleHash" },
        .scope = .RESOURCE,
        .description = "Controls when headers from other Markdown files in the workspace are suggested. Inserting one inserts the full path to the header, for example `[link text](/path/to/file.md#header)`.",
        .markdown_enum_descriptions = &.{
            "Disable workspace header suggestions.",
            "Enable workspace header suggestions after typing `##` in a path, for example: `[link text](##`.",
            "Enable workspace header suggestions after typing either `##` or `#` in a path, for example: `[link text](#` or `[link text](##`.",
        },
    },
    .{
        .key = "markdown.occurrencesHighlight.enabled",
        .value_type = "boolean",
        .default = .{ .bool = false },
        .scope = .RESOURCE,
        .description = "Controls whether link occurrences in the current Markdown document are highlighted.",
    },
    .{
        .key = "markdown.preview.openMarkdownLinks",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "inPreview" }, .{ .string = "inEditor" } },
        .default = .{ .string = "inPreview" },
        .scope = .RESOURCE,
        .description = "Controls how links to other Markdown files in the Markdown preview should be opened.",
        .markdown_enum_descriptions = &.{ "Try to open links in the Markdown preview.", "Try to open links in the editor." },
    },
    .{
        .key = "markdown.preview.frontMatter",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "hide" }, .{ .string = "codeBlock" }, .{ .string = "table" } },
        .default = .{ .string = "table" },
        .scope = .RESOURCE,
        .description = "Controls how YAML frontmatter (delimited by `---`) at the start of a Markdown file is rendered in the preview.",
    },
    .{
        .key = "markdown.links.openLocation",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "currentGroup" }, .{ .string = "beside" } },
        .default = .{ .string = "currentGroup" },
        .scope = .RESOURCE,
        .description = "Controls where links in Markdown files are opened.",
    },
    .{
        .key = "markdown.preferredMdPathExtensionStyle",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "auto" }, .{ .string = "includeExtension" }, .{ .string = "removeExtension" } },
        .default = .{ .string = "auto" },
        .scope = .RESOURCE,
        .description = "Controls the preferred style of Markdown file extensions in link paths.",
    },
    .{
        .key = "markdown.validate.enabled",
        .value_type = "boolean",
        .default = .{ .bool = false },
        .scope = .RESOURCE,
        .description = "Controls whether Markdown link validation is enabled.",
    },
    .{
        .key = "markdown.validate.referenceLinks.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ignore" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "warning" },
        .scope = .RESOURCE,
        .description = "Controls validation of reference links.",
    },
    .{
        .key = "markdown.validate.fragmentLinks.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ignore" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "warning" },
        .scope = .RESOURCE,
        .description = "Controls validation of fragment links in the current file.",
    },
    .{
        .key = "markdown.validate.fileLinks.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ignore" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "warning" },
        .scope = .RESOURCE,
        .description = "Controls validation of links to local files.",
    },
    .{
        .key = "markdown.validate.fileLinks.markdownFragmentLinks",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "inherit" }, .{ .string = "ignore" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "inherit" },
        .scope = .RESOURCE,
        .description = "Controls validation of fragment links in other Markdown files.",
    },
    .{
        .key = "markdown.validate.unusedLinkDefinitions.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ignore" }, .{ .string = "hint" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "hint" },
        .scope = .RESOURCE,
        .description = "Controls validation of unused link definitions.",
    },
    .{
        .key = "markdown.validate.duplicateLinkDefinitions.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ignore" }, .{ .string = "warning" }, .{ .string = "error" } },
        .default = .{ .string = "warning" },
        .scope = .RESOURCE,
        .description = "Controls validation of duplicate link definitions.",
    },
    .{
        .key = "markdown.updateLinksOnFileMove.include",
        .value_type = "array",
        .scope = .WINDOW,
        .description = "Glob patterns selecting files and directories whose links are updated on move.",
    },
    .{
        .key = "markdown.updateLinksOnFileMove.enableForDirectories",
        .value_type = "boolean",
        .default = .{ .bool = true },
        .scope = .WINDOW,
        .description = "Controls whether links are updated when a directory is moved.",
    },
    .{
        .key = "markdown.validate.ignoredLinks",
        .value_type = "array",
        .scope = .RESOURCE,
        .description = "Glob patterns for links that should not be validated.",
    },
    .{
        .key = "markdown.copyFiles.destination",
        .value_type = "object",
        .scope = .RESOURCE,
        .description = "Controls where dropped or pasted files are copied to. Keys are glob patterns matched against the document path and values are destination paths.",
    },
    .{
        .key = "markdown.copyFiles.overwriteBehavior",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "nameIncrementally" }, .{ .string = "overwrite" } },
        .default = .{ .string = "nameIncrementally" },
        .scope = .RESOURCE,
        .description = "Controls whether dropped or pasted files overwrite existing files or are named incrementally.",
    },
    .{
        .key = "markdown.editor.drop.copyIntoWorkspace",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "mediaFiles" }, .{ .string = "never" } },
        .default = .{ .string = "mediaFiles" },
        .scope = .WINDOW,
        .description = "Controls whether dropped media files are copied into the workspace.",
    },
    .{
        .key = "markdown.editor.paste.copyIntoWorkspace",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "mediaFiles" }, .{ .string = "never" } },
        .default = .{ .string = "mediaFiles" },
        .scope = .WINDOW,
        .description = "Controls whether pasted media files are copied into the workspace.",
    },
    .{
        .key = "markdown.editor.pasteUrlAsFormattedLink.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "smart" }, .{ .string = "smartWithSelection" }, .{ .string = "never" } },
        .default = .{ .string = "smartWithSelection" },
        .scope = .RESOURCE,
        .description = "Controls whether pasted URLs are turned into Markdown links.",
    },
    .{
        .key = "markdown.editor.drop.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "smart" }, .{ .string = "never" } },
        .default = .{ .string = "smart" },
        .scope = .RESOURCE,
        .description = "Controls whether files dropped into the editor insert Markdown links.",
    },
    .{
        .key = "markdown.editor.filePaste.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "smart" }, .{ .string = "never" } },
        .default = .{ .string = "smart" },
        .scope = .RESOURCE,
        .description = "Controls whether pasted files insert Markdown links.",
    },
    .{
        .key = "markdown.editor.filePaste.videoSnippet",
        .value_type = "string",
        .default = .{ .string = "<video controls src=\"${src}\" title=\"${title}\"></video>" },
        .description = "Snippet used when adding videos to Markdown. Variables: `${src}` is the resolved video path and `${title}` is the title, for which a snippet placeholder is created.",
    },
    .{
        .key = "markdown.editor.filePaste.audioSnippet",
        .value_type = "string",
        .default = .{ .string = "<audio controls src=\"${src}\" title=\"${title}\"></audio>" },
        .description = "Snippet used when adding audio to Markdown. Variables: `${src}` is the resolved audio path and `${title}` is the title, for which a snippet placeholder is created.",
    },
    .{
        .key = "markdown.updateLinksOnFileMove.enabled",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "never" }, .{ .string = "prompt" }, .{ .string = "always" } },
        .default = .{ .string = "never" },
        .scope = .WINDOW,
        .description = "Controls whether links are updated when files are moved or renamed.",
    },
    .{
        .key = "markdown.editor.updateLinksOnPaste.enabled",
        .value_type = "boolean",
        .default = .{ .bool = true },
        .scope = .RESOURCE,
        .description = "Controls whether links are updated when Markdown content is pasted.",
    },
};

test "markdown configuration: copyFiles and editor paste/drop defaults" {
    const copy_destination = propertyForKey("markdown.copyFiles.destination").?;
    try std.testing.expectEqualStrings("object", copy_destination.value_type);

    const overwrite = propertyForKey("markdown.copyFiles.overwriteBehavior").?;
    try std.testing.expectEqualStrings("nameIncrementally", overwrite.default.?.string);

    const drop_copy = propertyForKey("markdown.editor.drop.copyIntoWorkspace").?;
    try std.testing.expectEqualStrings("mediaFiles", drop_copy.default.?.string);
    const drop_values = drop_copy.enum_values.?;
    try std.testing.expectEqual(@as(usize, 2), drop_values.len);
    try std.testing.expectEqualStrings("never", drop_values[1].string);

    const paste_copy = propertyForKey("markdown.editor.paste.copyIntoWorkspace").?;
    try std.testing.expectEqualStrings("mediaFiles", paste_copy.default.?.string);

    const file_paste = propertyForKey("markdown.editor.filePaste.enabled").?;
    try std.testing.expectEqualStrings("smart", file_paste.default.?.string);

    const video_snippet = propertyForKey("markdown.editor.filePaste.videoSnippet").?;
    try std.testing.expectEqualStrings("string", video_snippet.value_type);
    try std.testing.expectEqualStrings(
        "<video controls src=\"${src}\" title=\"${title}\"></video>",
        video_snippet.default.?.string,
    );

    const audio_snippet = propertyForKey("markdown.editor.filePaste.audioSnippet").?;
    try std.testing.expectEqualStrings("string", audio_snippet.value_type);
    try std.testing.expectEqualStrings(
        "<audio controls src=\"${src}\" title=\"${title}\"></audio>",
        audio_snippet.default.?.string,
    );

    const header_completions = propertyForKey("markdown.suggest.paths.includeWorkspaceHeaderCompletions").?;
    try std.testing.expectEqualStrings("string", header_completions.value_type);
    try std.testing.expectEqualStrings("onDoubleHash", header_completions.default.?.string);
    try std.testing.expectEqual(@as(usize, 3), header_completions.enum_values.?.len);
    try std.testing.expectEqualStrings("onSingleOrDoubleHash", header_completions.enum_values.?[2].string);
    try std.testing.expectEqual(
        @import("../../../vs/platform/configuration/common/configurationRegistry.zig").ConfigurationScope.RESOURCE,
        header_completions.scope,
    );
}
