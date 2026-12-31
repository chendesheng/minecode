// Narrow interactive text-editor contract exposed to built-in extensions and
// modal editing engines.
//
// Reads go through the portable `TextModel`; mutations go through this
// interface so the editor retains ownership of undo grouping, cursor state
// and view invalidation. Concrete editor bindings live in
// `widget/codeEditor/codeEditorTextEditorAdapter.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const Position = @import("../common/core/position.zig").Position;
pub const LineRange = @import("../common/core/ranges/lineRange.zig").LineRange;
const Range = @import("../common/core/range.zig").Range;
const Selection = @import("../common/core/selection.zig").Selection;
const TextModel = @import("../common/model/textModel.zig").TextModel;
const LanguageFeaturesService = @import("../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const SignalSubscription = @import("../../base/common/event.zig").SignalSubscription;

pub const KeyInputEvent = ui.KeyEvent;

pub const ITextEdit = struct {
    range: Range,
    text: []const u8,
};

pub const RequestInvalidation = struct {
    context: *anyopaque,
    cancel: *const fn (*anyopaque) void,

    pub fn notify(self: *RequestInvalidation) !void {
        self.cancel(self.context);
    }
};

pub const Invalidations = [6]SignalSubscription;

/// Editor operations exposed to a built-in extension. Reads go through the
/// portable `TextModel`; mutations go through these methods so the editor
/// keeps ownership of undo grouping, cursor state and view invalidation.
pub const ITextEditor = struct {
    watch_language_request_fn: ?*const fn (*anyopaque, *RequestInvalidation) anyerror!Invalidations = null,
    in_snippet_fn: ?*const fn (context: *anyopaque) bool = null,
    language_features: ?*LanguageFeaturesService = null,
    context: *anyopaque,
    model: *TextModel,
    path: []const u8,
    language_id: []const u8,

    /// Comparisons navigate through workbench commands. The two endpoints
    /// are widget operations without corresponding VS Code command IDs.
    diff_navigation: ?struct {
        context: *anyopaque,
        multi: bool,
        reveal_boundary: *const fn (*anyopaque, last: bool) anyerror!void,
        is_active: *const fn (*anyopaque, *const ITextEditor) bool,
    } = null,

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
    /// Optional. Paints incremental search matches with the editor's
    /// find-match colors.
    set_search_highlights_fn: ?*const fn (context: *anyopaque, matches: []const Range, current: ?Range) void = null,

    pub fn inSnippet(self: ITextEditor) bool {
        const read = self.in_snippet_fn orelse return false;
        return read(self.context);
    }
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
    /// Closes any open undo group (per-command history boundary).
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
