// Host contracts exercised by the native modal editing engines.
//
// The editor owns these narrow contracts; the workbench adapts its built-in
// extension host interfaces to them. Keeping them here lets `vimEngine` and
// `helixEngine` stay on the editor side of the boundary.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editor_input_dispatch = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const Position = @import("../../../common/core/position.zig").Position;
pub const LineRange = @import("../../../common/core/ranges/lineRange.zig").LineRange;
const CursorColumns = @import("../../../common/core/cursorColumns.zig").CursorColumns;
const markers = @import("../../../../platform/markers/common/markers.zig");
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const ArrayList = std.ArrayList;
const EditorTextEdit = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit;

pub const KeyInputEvent = ui.KeyEvent;

pub const ITextEdit = struct {
    range: Range,
    text: []const u8,
};

pub const RequestInvalidation = struct {
    context: *anyopaque,
    cancel: *const fn (*anyopaque) void,

    fn notify(self: *RequestInvalidation) !void {
        self.cancel(self.context);
    }
};

pub const Invalidations = [6]@import("../../../../base/common/event.zig").SignalSubscription;

/// Editor operations exposed to a built-in extension. Reads go through the
/// portable `TextModel`; mutations go through these methods so the editor
/// keeps ownership of undo grouping, cursor state and view invalidation.
pub const ITextEditor = struct {
    watch_language_request_fn: ?*const fn (*anyopaque, *RequestInvalidation) anyerror!Invalidations = null,
    in_snippet: bool = false,
    language_features: ?*@import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService = null,
    context: *anyopaque,
    model: *TextModel,
    path: []const u8,
    language_id: []const u8,

    /// Forward a key to the editor after extension key handling. The host
    /// dispatches editor contributions and editing commands directly.
    keyboard_input: struct {
        context: *anyopaque,
        dispatch: *const fn (context: *anyopaque, event: *const KeyInputEvent, fallback: ?KeyInputEvent) void,
        cancel_suggestions: ?*const fn (context: *anyopaque) void = null,
        suggestions_open: ?*const fn (context: *anyopaque) bool = null,
    },

    get_selection_fn: *const fn (context: *anyopaque) Selection,
    get_selections_fn: *const fn (context: *anyopaque, allocator: Allocator) anyerror![]Selection,
    set_selections_fn: *const fn (context: *anyopaque, selections: []const Selection) anyerror!void,
    cursor_position_fn: *const fn (context: *anyopaque) Position,
    cursor_view_line_fn: *const fn (context: *anyopaque) usize,
    set_cursor_fn: *const fn (context: *anyopaque, position: Position) anyerror!void,
    move_logical_line_fn: *const fn (context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void,
    move_wrapped_line_fn: *const fn (context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void,
    move_wrapped_line_clamped_fn: *const fn (context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void,
    clamp_normal_fn: *const fn (context: *anyopaque) anyerror!void,
    apply_edits_fn: *const fn (context: *anyopaque, edits: []const ITextEdit, cursors: []const Position) anyerror!void,
    insert_text_fn: *const fn (context: *anyopaque, text: []const u8) anyerror!void,
    newline_fn: *const fn (context: *anyopaque) anyerror!void,
    insert_line_before_fn: *const fn (context: *anyopaque) anyerror!void,
    insert_line_after_fn: *const fn (context: *anyopaque) anyerror!void,
    insert_tab_fn: *const fn (context: *anyopaque) anyerror!void,
    outdent_fn: *const fn (context: *anyopaque) anyerror!void,
    indent_lines_fn: *const fn (context: *anyopaque) anyerror!void,
    outdent_lines_fn: *const fn (context: *anyopaque) anyerror!void,
    delete_left_fn: *const fn (context: *anyopaque) anyerror!void,
    delete_right_fn: *const fn (context: *anyopaque) anyerror!void,
    begin_undo_group_fn: *const fn (context: *anyopaque) void,
    end_undo_group_fn: *const fn (context: *anyopaque) void,
    commit_undo_group_fn: ?*const fn (context: *anyopaque) void = null,
    undo_fn: *const fn (context: *anyopaque) anyerror!void,
    redo_fn: *const fn (context: *anyopaque) anyerror!void,
    reveal_range_fn: *const fn (context: *anyopaque, range: Range) void,
    ensure_cursor_visible_fn: *const fn (context: *anyopaque) void,
    top_view_line_fn: *const fn (context: *anyopaque) usize,
    set_top_view_line_fn: *const fn (context: *anyopaque, line: usize) bool,
    scroll_view_lines_fn: *const fn (context: *anyopaque, delta: isize) bool,
    text_height_fn: *const fn (context: *anyopaque) usize,
    view_line_count_fn: *const fn (context: *anyopaque) usize,
    model_line_number_fn: *const fn (context: *anyopaque, view_line: usize) usize,
    set_message_fn: *const fn (context: *anyopaque, text: []const u8) void,
    center_cursor_horizontally_fn: ?*const fn (*anyopaque) anyerror!void = null,
    diagnostic_ranges_fn: ?*const fn (*anyopaque, Allocator) anyerror![]Range = null,
    modified_ranges_fn: ?*const fn (*anyopaque, Allocator) anyerror!?[]LineRange = null,
    flash_ranges_fn: ?*const fn (*anyopaque, []const Range) void = null,
    /// Optional. Built-in Vim installs it to paint incremental search matches
    /// with the editor's find-match colors.
    set_search_highlights_fn: ?*const fn (context: *anyopaque, matches: []const Range, current: ?Range) void = null,

    pub fn getSelection(self: ITextEditor) Selection {
        return self.get_selection_fn(self.context);
    }
    pub fn getSelections(self: ITextEditor, allocator: Allocator) ![]Selection {
        return self.get_selections_fn(self.context, allocator);
    }
    pub fn setSelections(self: ITextEditor, selections: []const Selection) !void {
        return self.set_selections_fn(self.context, selections);
    }
    pub fn cursorPosition(self: ITextEditor) Position {
        return self.cursor_position_fn(self.context);
    }
    pub fn cursorViewLine(self: ITextEditor) usize {
        return self.cursor_view_line_fn(self.context);
    }
    pub fn setCursor(self: ITextEditor, position: Position) !void {
        return self.set_cursor_fn(self.context, position);
    }
    pub fn moveLogicalLine(self: ITextEditor, down: bool, select: bool, count: usize) !void {
        return self.move_logical_line_fn(self.context, down, select, count);
    }
    pub fn moveWrappedLine(self: ITextEditor, down: bool, select: bool, count: usize) !void {
        return self.move_wrapped_line_fn(self.context, down, select, count);
    }
    /// Like `moveWrappedLine`, but a move past the first or last view line
    /// leaves the caret in place (Helix `move_vertically` edge behavior).
    pub fn moveWrappedLineClamped(self: ITextEditor, down: bool, select: bool, count: usize) !void {
        return self.move_wrapped_line_clamped_fn(self.context, down, select, count);
    }
    pub fn clampNormal(self: ITextEditor) !void {
        return self.clamp_normal_fn(self.context);
    }
    pub fn applyEdits(self: ITextEditor, edits: []const ITextEdit, cursors: []const Position) !void {
        return self.apply_edits_fn(self.context, edits, cursors);
    }
    pub fn insertText(self: ITextEditor, text: []const u8) !void {
        return self.insert_text_fn(self.context, text);
    }
    pub fn dispatchEditorKey(self: ITextEditor, event: *const KeyInputEvent) void {
        self.keyboard_input.dispatch(self.keyboard_input.context, event, null);
    }
    /// Editor contributions see the original key before the fallback key is
    /// dispatched as editor input.
    pub fn dispatchEditorKeyWithFallback(self: ITextEditor, event: *const KeyInputEvent, fallback: KeyInputEvent) void {
        self.keyboard_input.dispatch(self.keyboard_input.context, event, fallback);
    }
    pub fn cancelEditorSuggestions(self: ITextEditor) void {
        if (self.keyboard_input.cancel_suggestions) |cancel| cancel(self.keyboard_input.context);
    }
    pub fn editorSuggestionsOpen(self: ITextEditor) bool {
        const open = self.keyboard_input.suggestions_open orelse return false;
        return open(self.keyboard_input.context);
    }
    pub fn newline(self: ITextEditor) !void {
        return self.newline_fn(self.context);
    }
    pub fn insertLineBefore(self: ITextEditor) !void {
        return self.insert_line_before_fn(self.context);
    }
    pub fn insertLineAfter(self: ITextEditor) !void {
        return self.insert_line_after_fn(self.context);
    }
    pub fn insertTab(self: ITextEditor) !void {
        return self.insert_tab_fn(self.context);
    }
    pub fn outdent(self: ITextEditor) !void {
        return self.outdent_fn(self.context);
    }
    pub fn indentLines(self: ITextEditor) !void {
        return self.indent_lines_fn(self.context);
    }
    pub fn outdentLines(self: ITextEditor) !void {
        return self.outdent_lines_fn(self.context);
    }
    pub fn deleteLeft(self: ITextEditor) !void {
        return self.delete_left_fn(self.context);
    }
    pub fn deleteRight(self: ITextEditor) !void {
        return self.delete_right_fn(self.context);
    }
    pub fn beginUndoGroup(self: ITextEditor) void {
        self.begin_undo_group_fn(self.context);
    }
    pub fn endUndoGroup(self: ITextEditor) void {
        self.end_undo_group_fn(self.context);
    }
    /// Closes any open undo group (Helix's per-command history boundary).
    pub fn commitUndoGroup(self: ITextEditor) void {
        if (self.commit_undo_group_fn) |commit| commit(self.context);
    }
    pub fn undo(self: ITextEditor) !void {
        return self.undo_fn(self.context);
    }
    pub fn redo(self: ITextEditor) !void {
        return self.redo_fn(self.context);
    }
    pub fn revealRange(self: ITextEditor, range: Range) void {
        self.reveal_range_fn(self.context, range);
    }
    pub fn ensureCursorVisible(self: ITextEditor) void {
        self.ensure_cursor_visible_fn(self.context);
    }
    pub fn topViewLine(self: ITextEditor) usize {
        return self.top_view_line_fn(self.context);
    }
    pub fn setTopViewLine(self: ITextEditor, line: usize) bool {
        return self.set_top_view_line_fn(self.context, line);
    }
    pub fn scrollViewLines(self: ITextEditor, delta: isize) bool {
        return self.scroll_view_lines_fn(self.context, delta);
    }
    pub fn textHeight(self: ITextEditor) usize {
        return self.text_height_fn(self.context);
    }
    pub fn viewLineCount(self: ITextEditor) usize {
        return self.view_line_count_fn(self.context);
    }
    pub fn modelLineNumber(self: ITextEditor, view_line: usize) usize {
        return self.model_line_number_fn(self.context, view_line);
    }
    pub fn setMessage(self: ITextEditor, text: []const u8) void {
        self.set_message_fn(self.context, text);
    }
    pub fn centerCursorHorizontally(self: ITextEditor) !void {
        if (self.center_cursor_horizontally_fn) |center| try center(self.context);
    }

    /// The caller owns both range snapshots. Null means Quick Diff is unavailable.
    pub fn modifiedRanges(self: ITextEditor, allocator: Allocator) !?[]LineRange {
        const read = self.modified_ranges_fn orelse return null;
        return read(self.context, allocator);
    }

    pub fn diagnosticRanges(self: ITextEditor, allocator: Allocator) ![]Range {
        const read = self.diagnostic_ranges_fn orelse return &.{};
        return read(self.context, allocator);
    }

    pub fn flashRanges(self: ITextEditor, ranges: []const Range) void {
        if (self.flash_ranges_fn) |flash| flash(self.context, ranges);
    }

    /// Replaces the incremental-search highlights: every range in `matches`
    /// plus the emphasized `current` match (which may be repeated in
    /// `matches`). An empty slice clears them.
    pub fn setSearchHighlights(self: ITextEditor, matches: []const Range, current: ?Range) void {
        if (self.set_search_highlights_fn) |set| set(self.context, matches, current);
    }
};

/// Narrow command contract: modal engines only execute command ids.
pub const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
pub const CommandCompletion = @import("../../../../platform/commands/common/commands.zig").Completion;

pub const ICommandService = struct {
    context: *anyopaque,
    execute_fn: *const fn (context: *anyopaque, command_id: []const u8) anyerror!bool,
    execute_with_argument_fn: ?*const fn (context: *anyopaque, command_id: []const u8, argument: CommandArgument) anyerror!bool = null,
    execute_with_completion_fn: ?*const fn (context: *anyopaque, id: []const u8, completion: CommandCompletion) anyerror!void = null,

    pub fn execute(self: ICommandService, command_id: []const u8) !bool {
        return self.execute_fn(self.context, command_id);
    }

    pub fn executeWithArgument(self: ICommandService, command_id: []const u8, argument: CommandArgument) !bool {
        if (self.execute_with_argument_fn) |call| return call(self.context, command_id, argument);
        return self.execute(command_id);
    }

    /// Like `ICommandService.executeCommand` returning a Thenable: runs the
    /// command and invokes `completion` once it settles.
    pub fn executeWithCompletion(self: ICommandService, id: []const u8, completion: CommandCompletion) !void {
        if (self.execute_with_completion_fn) |call| return call(self.context, id, completion);
        _ = try self.execute(id);
        completion.finish(completion.context, null);
    }
};

/// Narrow history contract used by `g;`/`g,` and word motions.
pub const IHistoryService = struct {
    context: *anyopaque,
    record_navigation_fn: *const fn (context: *anyopaque) void,
    go_back_fn: *const fn (context: *anyopaque) anyerror!bool,
    go_forward_fn: *const fn (context: *anyopaque) anyerror!bool,

    pub fn recordNavigation(self: IHistoryService) void {
        self.record_navigation_fn(self.context);
    }
    pub fn goBack(self: IHistoryService) !bool {
        return self.go_back_fn(self.context);
    }
    pub fn goForward(self: IHistoryService) !bool {
        return self.go_forward_fn(self.context);
    }
};

/// Narrow window contract: tab switching, open-path, messages and forced
/// close. Status entries and terminals stay in the built-in extension host.
pub const WindowAction = enum { file_picker_in_current_buffer_directory, file_picker_in_current_directory, file_explorer_in_current_buffer_directory, file_explorer_in_current_directory, buffer_picker, jumplist_picker, changed_file_picker, diagnostics_picker, goto_last_accessed_file, goto_last_modified_file, transpose_view };

pub const IWindowService = struct {
    context: *anyopaque,
    set_message_fn: *const fn (context: *anyopaque, text: []const u8) void,
    close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    force_close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    open_path_fn: *const fn (context: *anyopaque, path: []const u8) anyerror!void,
    switch_tab_fn: *const fn (context: *anyopaque, delta: isize) anyerror!void,
    io: ?std.Io = null,
    working_directory_fn: ?*const fn (*anyopaque) ?[]const u8 = null,
    modal_action_context: ?*anyopaque = null,
    modal_action_fn: ?*const fn (*anyopaque, WindowAction, bool) anyerror!?[]const u8 = null,

    pub fn runModalAction(self: IWindowService, action: WindowAction, repeat: bool) !?[]const u8 {
        const run = self.modal_action_fn orelse return "Helix: command unavailable";
        return run(self.modal_action_context orelse self.context, action, repeat);
    }

    pub fn setMessage(self: IWindowService, text: []const u8) void {
        self.set_message_fn(self.context, text);
    }
    pub fn closeActiveGroup(self: IWindowService) !void {
        return self.close_active_group_fn(self.context);
    }

    pub fn forceCloseActiveGroup(self: IWindowService) !void {
        return self.force_close_active_group_fn(self.context);
    }
    pub fn openPath(self: IWindowService, path: []const u8) !void {
        return self.open_path_fn(self.context, path);
    }
    pub fn switchTab(self: IWindowService, delta: isize) !void {
        return self.switch_tab_fn(self.context, delta);
    }
};

pub fn editorInterface(editor: *Editor) ITextEditor {
    return .{
        .context = editor,
        .language_features = editor.language_features,
        .in_snippet = editor.snippet_state.in_snippet_mode,
        .watch_language_request_fn = watchLanguageRequest,
        .model = editor.model,
        .path = editor.path,
        .language_id = editor.languageId(),
        .keyboard_input = .{ .context = editor, .dispatch = editorDispatchKey },
        .get_selection_fn = editorGetSelection,
        .get_selections_fn = editorGetSelections,
        .set_selections_fn = editorSetSelections,
        .cursor_position_fn = editorCursorPosition,
        .cursor_view_line_fn = editorCursorViewLine,
        .set_cursor_fn = editorSetCursor,
        .move_logical_line_fn = editorMoveLogicalLine,
        .move_wrapped_line_fn = editorMoveWrappedLine,
        .move_wrapped_line_clamped_fn = editorMoveWrappedLineClamped,
        .clamp_normal_fn = editorClampNormal,
        .apply_edits_fn = editorApplyEdits,
        .insert_text_fn = editorInsertText,
        .newline_fn = editorNewline,
        .insert_line_before_fn = editorInsertLineBefore,
        .insert_line_after_fn = editorInsertLineAfter,
        .insert_tab_fn = editorInsertTab,
        .outdent_fn = editorOutdent,
        .indent_lines_fn = editorIndentLines,
        .outdent_lines_fn = editorOutdentLines,
        .delete_left_fn = editorDeleteLeft,
        .delete_right_fn = editorDeleteRight,
        .begin_undo_group_fn = editorBeginUndoGroup,
        .end_undo_group_fn = editorEndUndoGroup,
        .commit_undo_group_fn = editorCommitUndoGroup,
        .undo_fn = editorUndo,
        .redo_fn = editorRedo,
        .reveal_range_fn = editorRevealRange,
        .ensure_cursor_visible_fn = editorEnsureCursorVisible,
        .top_view_line_fn = editorTopViewLine,
        .set_top_view_line_fn = editorSetTopViewLine,
        .scroll_view_lines_fn = editorScrollViewLines,
        .text_height_fn = editorTextHeight,
        .view_line_count_fn = editorViewLineCount,
        .model_line_number_fn = editorModelLineNumber,
        .set_message_fn = editorSetMessage,
        .center_cursor_horizontally_fn = editorCenterCursorHorizontally,
        .diagnostic_ranges_fn = editorDiagnosticRanges,
        .flash_ranges_fn = editorFlashRanges,
        .set_search_highlights_fn = editorSetSearchHighlights,
    };
}

/// Detach provider work before its editor, model or selection goes away.
fn watchLanguageRequest(context: *anyopaque, target: *RequestInvalidation) !Invalidations {
    const editor = editorFrom(context);
    var subscriptions: Invalidations = undefined;
    var n: usize = 0;
    errdefer for (subscriptions[0..n]) |sub| sub.dispose();
    inline for (.{ &editor.on_will_dispose, &editor.on_did_change_model, &editor.on_did_change_model_content, &editor.on_did_change_model_language, &editor.on_did_change_language_features, &editor.on_did_change_cursor_selection }) |event| {
        subscriptions[n] = try event.listenSignal(target, RequestInvalidation.notify);
        n += 1;
    }
    return subscriptions;
}

fn editorCenterCursorHorizontally(context: *anyopaque) !void {
    const editor = editorFrom(context);
    if (editor.wrap_mode != .off) return;
    const position = editor.viewCursorPosition();
    if (position.lineNumber == 0) return;
    const data = try editor.viewLineData(position.lineNumber);
    const column = std.math.clamp(position.column, data.minColumn, data.maxColumn);
    const visible = CursorColumns.visibleColumnFromColumn(data.content, column, editor.cursor_config.tabSize);
    _ = editor.setScrollLeft(visible -| (editor.textAreaWidth() / 2));
}

fn editorDiagnosticRanges(context: *anyopaque, allocator: Allocator) ![]Range {
    const editor = editorFrom(context);
    const service = editor.marker_service orelse return &.{};
    var resource = try markers.Resource.fromUri(allocator, editor.model.uri());
    defer resource.deinit(allocator);
    const severity = markers.MarkerSeverity;
    const items = try service.read(allocator, .{ .resource = resource, .severities = severity.Error | severity.Warning | severity.Info });
    defer allocator.free(items);
    const ranges = try allocator.alloc(Range, items.len);
    for (items, ranges) |item, *range| {
        range.* = Range.init(item.start_line_number, item.start_column, item.end_line_number, item.end_column);
    }
    return ranges;
}

fn editorFrom(context: *anyopaque) *Editor {
    return @ptrCast(@alignCast(context));
}

fn editorDispatchKey(context: *anyopaque, event: *const KeyInputEvent, fallback: ?KeyInputEvent) void {
    editor_input_dispatch.dispatch(editorFrom(context), fallback orelse event.*);
}

fn editorGetSelection(context: *anyopaque) Selection {
    return editorFrom(context).getSelection();
}

fn editorGetSelections(context: *anyopaque, allocator: Allocator) anyerror![]Selection {
    return editorFrom(context).getSelectionsWithAllocator(allocator);
}

fn editorSetSelections(context: *anyopaque, selections: []const Selection) anyerror!void {
    return editorFrom(context).setSelections(selections);
}

fn editorCursorPosition(context: *anyopaque) Position {
    return editorFrom(context).modelCursorPosition();
}

fn editorCursorViewLine(context: *anyopaque) usize {
    const editor = editorFrom(context);
    return editor.viewPositionOfModelPosition(editor.modelCursorPosition()).lineNumber;
}

fn editorSetCursor(context: *anyopaque, position: Position) anyerror!void {
    return editorFrom(context).setCursorPosition(position);
}

fn editorMoveLogicalLine(context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void {
    return editorFrom(context).moveLogicalLine(down, select, count);
}

fn editorMoveWrappedLine(context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void {
    const editor = editorFrom(context);
    var remaining = @max(count, 1);
    while (remaining > 0) : (remaining -= 1) {
        if (down) try editor.moveDown(select) else try editor.moveUp(select);
    }
}

fn editorMoveWrappedLineClamped(context: *anyopaque, down: bool, select: bool, count: usize) anyerror!void {
    return editorFrom(context).moveWrappedLineClamped(down, select, count);
}

fn editorClampNormal(context: *anyopaque) anyerror!void {
    return editorFrom(context).clampCursorToLastChar();
}

fn editorApplyEdits(context: *anyopaque, edits: []const ITextEdit, cursors: []const Position) anyerror!void {
    const editor = editorFrom(context);
    var translated: ArrayList(EditorTextEdit) = .empty;
    defer translated.deinit(editor.allocator);
    for (edits) |edit| {
        try translated.append(editor.allocator, .{ .range = edit.range, .text = edit.text });
    }
    try editor.applyTextEdits(translated.items, cursors);
}

fn editorInsertText(context: *anyopaque, text: []const u8) anyerror!void {
    return editorFrom(context).insertText(text);
}

fn editorNewline(context: *anyopaque) anyerror!void {
    return editorFrom(context).newline();
}

fn editorInsertLineBefore(context: *anyopaque) anyerror!void {
    return editorFrom(context).insertLineBefore();
}

fn editorInsertLineAfter(context: *anyopaque) anyerror!void {
    return editorFrom(context).insertLineAfter();
}

fn editorInsertTab(context: *anyopaque) anyerror!void {
    return editorFrom(context).insertTab();
}

fn editorOutdent(context: *anyopaque) anyerror!void {
    return editorFrom(context).outdent();
}

fn editorIndentLines(context: *anyopaque) anyerror!void {
    return editorFrom(context).indentLines();
}

fn editorOutdentLines(context: *anyopaque) anyerror!void {
    return editorFrom(context).outdentLines();
}

fn editorDeleteLeft(context: *anyopaque) anyerror!void {
    return editorFrom(context).deleteLeft();
}

fn editorDeleteRight(context: *anyopaque) anyerror!void {
    return editorFrom(context).deleteRight();
}

fn editorBeginUndoGroup(context: *anyopaque) void {
    editorFrom(context).beginUndoGroup();
}

fn editorEndUndoGroup(context: *anyopaque) void {
    editorFrom(context).endUndoGroup();
}

fn editorCommitUndoGroup(context: *anyopaque) void {
    editorFrom(context).commitUndoGroup();
}

fn editorUndo(context: *anyopaque) anyerror!void {
    return editorFrom(context).undo();
}

fn editorRedo(context: *anyopaque) anyerror!void {
    return editorFrom(context).redo();
}

fn editorRevealRange(context: *anyopaque, range: Range) void {
    _ = editorFrom(context).revealRange(range, .Center);
}

fn editorEnsureCursorVisible(context: *anyopaque) void {
    editorFrom(context).ensureCursorVisible();
}

fn editorTopViewLine(context: *anyopaque) usize {
    return editorFrom(context).topViewLine();
}

fn editorSetTopViewLine(context: *anyopaque, line: usize) bool {
    return editorFrom(context).setTopViewLine(line);
}

fn editorScrollViewLines(context: *anyopaque, delta: isize) bool {
    return editorFrom(context).scrollViewLines(delta);
}

fn editorTextHeight(context: *anyopaque) usize {
    return editorFrom(context).textHeight();
}

fn editorViewLineCount(context: *anyopaque) usize {
    return editorFrom(context).viewLineCount();
}

fn editorModelLineNumber(context: *anyopaque, view_line: usize) usize {
    return editorFrom(context).modelLineNumber(view_line);
}

fn editorSetMessage(context: *anyopaque, text: []const u8) void {
    editorFrom(context).setMessage("{s}", .{text});
}

fn editorFlashRanges(context: *anyopaque, ranges: []const Range) void {
    editorFrom(context).flashRanges(ranges);
}

fn editorSetSearchHighlights(context: *anyopaque, matches: []const Range, current: ?Range) void {
    editorFrom(context).setSearchHighlights(matches, current);
}
