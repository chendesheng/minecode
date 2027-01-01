// Port of the file editor factory and configuration declarations in
// src/vs/workbench/contrib/files/browser/files.contribution.ts. Save participant
// behavior belongs to the text-file service, not the schema registry.
const registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");

pub fn registerFileEditorFactory(factories: *@import("../../../common/editor/editorFactory.zig").EditorFactoryRegistry) !void {
    const FileEditorInput = @import("editors/fileEditorInput.zig").FileEditorInput;
    try factories.registerFileEditorFactory(.{ .type_id = FileEditorInput.TYPE_ID, .createFileEditor = FileEditorInput.init, .isFileEditor = FileEditorInput.isFileEditor });
}

const encodings = @import("../../../services/textfile/common/encoding.zig").supported_encodings;
const encoding_ids = blk: {
    var ids: [encodings.len]@import("std").json.Value = undefined;
    for (encodings, 0..) |entry, i| ids[i] = .{ .string = entry.id };
    break :blk ids;
};
const encoding_labels = blk: {
    var labels: [encodings.len][]const u8 = undefined;
    for (encodings, 0..) |entry, i| labels[i] = entry.label;
    break :blk labels;
};

pub fn registerConfigurations(config: *registry.ConfigurationRegistry) !void {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(config.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ids = std.json.Array.init(a);
    var labels = std.json.Array.init(a);
    for (encodings) |entry| {
        if (entry.guessable_name == null) continue;
        try ids.append(.{ .string = entry.id });
        try labels.append(.{ .string = entry.label });
    }
    var items = std.json.Value{ .object = .empty };
    try items.object.put(a, "type", .{ .string = "string" });
    try items.object.put(a, "enum", .{ .array = ids });
    try items.object.put(a, "enumDescriptions", .{ .array = labels });
    var schemas = properties;
    for (&schemas) |*schema| {
        if (std.mem.eql(u8, schema.key, "files.candidateGuessEncodings")) schema.items = items;
    }
    try config.registerConfiguration("files", &schemas);
}

pub const properties = [_]registry.PropertySchema{
    .{
        .key = "files.encoding",
        .value_type = "string",
        .enum_values = &encoding_ids,
        .enum_descriptions = &encoding_labels,
        .description = "The default character set encoding to use when reading and writing files.",
        .default = .{ .string = "utf8" },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "files.autoGuessEncoding",
        .value_type = "boolean",
        .default = .{ .bool = false },
        .markdown_description = "When enabled, the editor will attempt to guess the character set encoding when opening files. This setting can also be configured per language. Note, this setting is not respected by text search. Only `#files.encoding#` is respected.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{
        .key = "files.candidateGuessEncodings",
        .value_type = "array",
        .markdown_description = "List of character set encodings that the editor should attempt to guess. If guessing fails for non-UTF-8 content, a legacy encoding is used only if it is the only lossless match among the candidates. If no encoding can be determined, `#files.encoding#` is respected.",
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{ .key = "files.hotExit", .value_type = "string", .enum_values = &.{ .{ .string = "off" }, .{ .string = "onExit" }, .{ .string = "onExitAndWindowClose" } }, .default = .{ .string = "onExit" }, .description = "Controls whether unsaved files are remembered between sessions.", .scope = .APPLICATION },
    .{ .key = "files.readonlyInclude", .value_type = "object", .description = "Glob patterns for files to open read-only.", .scope = .RESOURCE },
    .{ .key = "files.readonlyExclude", .value_type = "object", .description = "Glob patterns excluded from files.readonlyInclude.", .scope = .RESOURCE },
    .{
        .key = "files.eol",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "\n" }, .{ .string = "\r\n" }, .{ .string = "auto" } },
        .enum_descriptions = &.{ "Use line feed (LF) as the end-of-line character.", "Use carriage return and line feed (CRLF) as the end-of-line character.", "Use the file's existing line endings." },
        .description = "The default end of line character.",
        .default = .{ .string = "auto" },
        .scope = .LANGUAGE_OVERRIDABLE,
    },
    .{ .key = "files.trimTrailingWhitespaceInRegexAndStrings", .value_type = "boolean", .description = "When enabled, trailing whitespace will be removed from multiline strings and regexes on save or when executing 'editor.action.trimTrailingWhitespace'.", .default = .{ .bool = true }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "files.insertFinalNewline", .value_type = "boolean", .description = "When enabled, insert a final new line at the end of the file when saving it.", .default = .{ .bool = false }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "files.enableTrash", .value_type = "boolean", .description = "Moves files/folders to the OS trash (recycle bin on Windows) when deleting. Disabling this will delete files/folders permanently.", .default = .{ .bool = true } },
    .{
        .key = "files.exclude",
        .value_type = "object",
        .description = "Configure glob patterns for excluding files and folders. For example, the file Explorer decides which files and folders to show or hide based on this setting.",
        .scope = .RESOURCE,
    },
    .{
        .key = "files.watcherInclude",
        .value_type = "array",
        .description = "Configure file paths and glob patterns to include when watching for file changes.",
        .scope = .RESOURCE,
    },
};

/// Explorer settings owned by `src/vs/workbench/contrib/files/browser/explorerView.ts`.
pub const explorer_properties = [_]registry.PropertySchema{
    .{ .key = "explorer.copyRelativePathSeparator", .value_type = "string", .enum_values = &.{ .{ .string = "/" }, .{ .string = "\\" }, .{ .string = "auto" } }, .description = "The path separation character used when copying relative file paths.", .default = .{ .string = "auto" } },
    .{ .key = "explorer.copyPathSeparator", .value_type = "string", .enum_values = &.{ .{ .string = "/" }, .{ .string = "\\" }, .{ .string = "auto" } }, .description = "The path separation character used when copying file paths.", .default = .{ .string = "auto" } },
    .{ .key = "explorer.confirmDelete", .value_type = "boolean", .description = "Controls whether the Explorer should ask for confirmation when deleting files and folders.", .default = .{ .bool = true } },
    .{ .key = "explorer.confirmPasteNative", .value_type = "boolean", .description = "Controls whether the Explorer should ask for confirmation when pasting native files and folders.", .default = .{ .bool = true } },
    .{
        .key = "explorer.incrementalNaming",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "simple" }, .{ .string = "smart" }, .{ .string = "disabled" } },
        .enum_descriptions = &.{
            "Appends the word \"copy\" at the end of the duplicated name potentially followed by a number.",
            "Adds a number at the end of the duplicated name. If some number is already part of the name, tries to increase that number.",
            "Disables incremental naming. If two files with the same name exist you will be prompted to overwrite the existing file.",
        },
        .description = "Controls which naming strategy to use when giving a new name to a duplicated Explorer item on paste.",
        .default = .{ .string = "simple" },
    },
    .{ .key = "explorer.enableUndo", .value_type = "boolean", .description = "Controls whether the Explorer should support undoing file and folder operations.", .default = .{ .bool = true } },
    .{
        .key = "explorer.confirmUndo",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "verbose" }, .{ .string = "default" }, .{ .string = "light" } },
        .enum_descriptions = &.{ "Explorer will prompt before all undo operations.", "Explorer will prompt before destructive undo operations.", "Explorer will not prompt before undo operations when focused." },
        .description = "Controls whether the Explorer should ask for confirmation when undoing.",
        .default = .{ .string = "default" },
    },
    .{
        .key = "explorer.excludeGitIgnore",
        .value_type = "boolean",
        .description = "Controls whether entries in .gitignore should be ignored in the Explorer.",
        .default = .{ .bool = true },
        .scope = .RESOURCE,
    },
};
