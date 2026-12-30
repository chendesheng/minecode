// Concrete adapter from `codeEditorWidgetTerminal.Editor` to `textEditorApi.ITextEditor`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const text_editor_api = @import("../../textEditorApi.zig");
const Editor = @import("codeEditorWidgetTerminal.zig").Editor;
const EditorTextEdit = @import("codeEditorWidgetTerminal.zig").TextEdit;
const editor_input_dispatch = @import("codeEditorWidgetTerminalInput.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const CursorColumns = @import("../../../common/core/cursorColumns.zig").CursorColumns;
const markers = @import("../../../../platform/markers/common/markers.zig");

const ITextEditor = text_editor_api.ITextEditor;
const ITextEdit = text_editor_api.ITextEdit;
const KeyInputEvent = text_editor_api.KeyInputEvent;
const RequestInvalidation = text_editor_api.RequestInvalidation;
const Invalidations = text_editor_api.Invalidations;

pub fn editorInterface(editor: *Editor) ITextEditor {
    return .{
        .context = editor,
        .language_features = editor.language_features,
        .in_snippet_fn = editorInSnippet,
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

fn editorFrom(context: *anyopaque) *Editor {
    return @ptrCast(@alignCast(context));
}

fn editorInSnippet(context: *anyopaque) bool {
    return editorFrom(context).snippet_state.in_snippet_mode;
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
