// Minecode editor word-hints contribution (used by Helix `gw` and editor jump
// navigation). This is a Minecode-specific editor feature rather than an
// upstream VS Code contribution: it scans visible lines in the mounted editor
// view for word targets and selects/reveals the chosen word range.
const std = @import("std");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editor_view = @import("../../../browser/widget/codeEditor/terminalEditorView.zig");
const IEditorView = editor_view.IEditorView;
const Cell = editor_view.Cell;
const TextReader = @import("../../modal/common/textReader.zig").TextReader;
const helix_selection = @import("../../helix/browser/helixSelection.zig");

pub const WordRect = struct {
    range: Range,
    cell: Cell,
};

/// Visible word starts in the current editor viewport, using the same word
/// class as Helix's `gw` (word characters, at least two graphemes).
pub fn visibleWordRects(allocator: std.mem.Allocator, view: *IEditorView) ![]WordRect {
    view.paint() catch return &.{};
    const editor = view.editor;
    const model = editor.model;
    const top = editor.topViewLine();
    const bottom = top + editor.textHeight();
    var result: std.ArrayList(WordRect) = .empty;
    errdefer result.deinit(allocator);
    var last_model_line: usize = 0;
    var view_line = top;
    while (view_line < bottom) : (view_line += 1) {
        const model_line = editor.modelLineNumber(view_line);
        if (model_line == last_model_line) continue;
        last_model_line = model_line;
        const content_string = model.getLineContent(model_line) catch continue;
        defer content_string.deinit();
        const content = content_string.items;
        const line_offset = model.getOffsetAt(Position.init(model_line, 1));
        var index: usize = 0;
        var run_start: usize = 0;
        var run_end: usize = 0;
        var run_chars: usize = 0;
        var in_word = false;
        while (index < content.len) {
            const len = std.unicode.utf8ByteSequenceLength(content[index]) catch 1;
            const codepoint = std.unicode.utf8Decode(content[index .. index + len]) catch content[index];
            const ascii_word = codepoint < 0x80 and std.ascii.isAlphanumeric(@as(u8, @intCast(codepoint)));
            const word = ascii_word or codepoint == '_' or codepoint >= 0x80;
            if (word) {
                if (!in_word) {
                    run_start = index;
                    run_chars = 0;
                    in_word = true;
                }
                run_chars += 1;
                run_end = index + len;
            } else if (in_word) {
                if (run_chars >= 2) {
                    const start = model.getPositionAt(line_offset + run_start);
                    const end = model.getPositionAt(line_offset + index);
                    if (view.cellForModelPosition(start)) |cell| try result.append(allocator, .{
                        .range = Range.fromPositions(start, end),
                        .cell = cell,
                    });
                }
                in_word = false;
            }
            index += len;
        }
        if (in_word and run_chars >= 2) {
            const start = model.getPositionAt(line_offset + run_start);
            const end = model.getPositionAt(line_offset + run_end);
            if (view.cellForModelPosition(start)) |cell| try result.append(allocator, .{
                .range = Range.fromPositions(start, end),
                .cell = cell,
            });
        }
    }
    return result.toOwnedSlice(allocator);
}

/// Selects `word` using Helix's inclusive end-boundary convention and scrolls
/// the viewport so the target remains visible with scrolloff padding.
pub fn selectWord(editor: *Editor, word: Range) !void {
    const model = editor.model;
    const start = word.getStartPosition();
    const end = word.getEndPosition();
    const end_offset = model.getOffsetAt(end);
    var reader = try TextReader.init(model);
    defer reader.deinit();
    const display_end_offset = try helix_selection.readerPrevBoundary(&reader, end_offset);
    const display_end = model.getPositionAt(display_end_offset);
    const selection = Selection.init(
        start.lineNumber,
        start.column,
        @max(display_end.lineNumber, start.lineNumber),
        if (display_end.lineNumber == start.lineNumber) @max(display_end.column, start.column) else display_end.column,
    );
    try editor.setSelections(&.{selection});
    ensureCursorVisible(editor, selection);
}

/// Helix jump_to_label keeps the opposite edge of the primary selection.
/// The editor stores the visible cursor, one grapheme before a forward end.
pub fn extendToWord(editor: *Editor, word: Range) !void {
    const current = editor.getSelection();
    if (word.endPosition().isBeforeOrEqual(editor.modelCursorPosition())) {
        const anchor = try helix_selection.nextGraphemePosition(editor.model, current.getEndPosition());
        const extended = Selection.fromPositions(anchor, word.startPosition());
        try editor.setSelections(&.{extended});
        ensureCursorVisible(editor, extended);
    } else {
        const start = current.getStartPosition();
        try selectWord(editor, Range.fromPositions(if (start.isBefore(word.startPosition())) start else word.startPosition(), word.endPosition()));
    }
}

fn ensureCursorVisible(editor: *Editor, selection: Selection) void {
    const height = editor.textHeight();
    if (height == 0) return;
    const scrolloff = @min(5, (height -| 1) / 2);
    const view_count = editor.viewLineCount();
    const cursor_model = selection.getPosition();
    const cursor = editor.viewPositionOfModelPosition(cursor_model).lineNumber;
    const top = editor.topViewLine();
    var next = top;
    if (cursor < top +| scrolloff) {
        next = cursor -| scrolloff;
    } else if (cursor +| scrolloff >= top +| height) {
        next = cursor -| (height -| scrolloff -| 1);
    }
    next = std.math.clamp(next, 1, view_count);
    if (next != top) _ = editor.setTopViewLine(next);
}
