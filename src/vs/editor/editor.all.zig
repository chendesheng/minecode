// Port of `src/vs/editor/editor.all.ts`.
// The terminal entry point composes the built-in editor contributions.
const std = @import("std");
const widget = @import("browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = widget.Editor;
const folding = @import("contrib/folding/browser/folding.zig");
const comment = @import("contrib/comment/browser/comment.zig");
const lines_operations = @import("contrib/linesOperations/browser/linesOperations.zig");
const indentation = @import("contrib/indentation/browser/indentation.zig");
const bracket_matching = @import("contrib/bracketMatching/browser/bracketMatching.zig");
const multicursor = @import("contrib/multicursor/browser/multicursor.zig");
const smart_select = @import("contrib/smartSelect/browser/smartSelect.zig");
const in_place_replace = @import("contrib/inPlaceReplace/browser/inPlaceReplace.zig");
const format = @import("contrib/format/browser/formatActions.zig");
const snippet = @import("contrib/snippet/browser/snippetController2.zig");
const cursor_undo = @import("contrib/cursorUndo/browser/cursorUndo.zig");
const CreateOptions = Editor.CreateOptions;
const LoadedText = widget.LoadedText;
const language_catalog = @import("common/services/languageCatalog.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub fn installContributions(editor: *Editor) !void {
    editor.contribution_shortcuts = &(folding.shortcuts ++
        comment.shortcuts ++
        lines_operations.shortcuts ++
        indentation.shortcuts ++
        bracket_matching.shortcuts ++
        multicursor.shortcuts ++
        smart_select.shortcuts ++
        in_place_replace.shortcuts);
    try editor.registerEditorContribution(format.FormatOnType, .before_first_interaction);
    try editor.registerEditorContribution(bracket_matching.BracketMatchingContribution, .after_first_render);
    try editor.registerEditorContribution(multicursor.MultiCursorSelectionController, .lazy);
    try editor.registerEditorContribution(smart_select.SmartSelectContribution, .lazy);
    try editor.registerEditorContribution(folding.FoldingController, .eager);
    try editor.registerEditorContribution(in_place_replace.InPlaceReplaceController, .lazy);
    try snippet.SnippetController2.registerFactory(editor);
    try cursor_undo.CursorUndoRedoController.registerFactory(editor);
}

pub fn createDetached(allocator: Allocator, io: Io, width: usize, height: usize, options: CreateOptions) !*Editor {
    return Editor.createDetached(installContributions, allocator, io, width, height, options);
}

pub fn createViewFromDocument(document: *widget.EditorDocument, width: usize, height: usize, options: CreateOptions) !*Editor {
    return Editor.createViewFromDocument(installContributions, document, width, height, options);
}

/// Creates an empty document at `path`. The editor package performs no
/// file I/O: file-backed callers resolve and decode the file in the
/// workbench first and use a `*FromLoadedText` or `createFromText`
/// constructor. This overload remains for generated and in-memory
/// documents whose initial contents are populated by their producer.
pub fn create(allocator: Allocator, io: Io, path: []const u8, width: usize, height: usize) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, null, .{}, null);
}

pub fn createWithOptions(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    options: CreateOptions,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, null, options, null);
}

/// Creates an editor whose language detection and configuration come from
/// the workbench-owned language catalog.
pub fn createWithLanguageCatalog(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, catalog, .{}, null);
}

pub fn createWithLanguageCatalogOptions(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
    options: CreateOptions,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, catalog, options, null);
}

pub fn createFromTextWithLanguageCatalog(
    allocator: Allocator,
    io: Io,
    text: []const u8,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, text, catalog, .{}, null);
}

pub fn createWithLanguageCatalogFromLoadedText(
    allocator: Allocator,
    io: Io,
    loaded: *const LoadedText,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
    options: CreateOptions,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, catalog, options, loaded);
}

pub fn createFromText(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, text, null, .{}, null);
}

pub fn createFromTextWithOptions(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize, options: CreateOptions) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, text, null, options, null);
}

/// Builds an editor from text the caller already read and decoded on a
/// worker thread. Used by `Workbench.requestOpenPath` so the TUI thread
/// never performs the disk read/realpath.
pub fn createFromLoadedText(
    allocator: Allocator,
    io: Io,
    loaded: *const LoadedText,
    path: []const u8,
    width: usize,
    height: usize,
    options: CreateOptions,
) !*Editor {
    return Editor.createInternal(installContributions, allocator, io, path, width, height, null, null, options, loaded);
}
