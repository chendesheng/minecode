// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/inlineCompletionIsVisible.ts`.
//
// A completion can be hidden even when its range is valid: the text after the
// cursor must still be discoverable from the inserted text. The terminal uses
// the same ASCII subsequence matcher as the suggest widget.
const std = @import("std");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const TextReplacement = @import("../../../../common/core/edits/textEdit.zig").TextReplacement;
const Range = @import("../../../../common/core/range.zig").Range;
const Position = @import("../../../../common/core/position.zig").Position;
const filters = @import("../../../../../base/common/filters.zig");
const helpers = @import("singleTextEditHelpers.zig");

pub fn inlineCompletionIsVisible(allocator: std.mem.Allocator, edit: TextReplacement, original_range: ?Range, model: *TextModel, cursor_position: Position) !bool {
    const minimized = try helpers.singleTextRemoveCommonPrefix(allocator, edit, model, null);
    defer allocator.free(minimized.text);
    if (original_range) |original| {
        if (!original.getStartPosition().equals(minimized.range.getStartPosition())) return false;
    }
    if (cursor_position.lineNumber != minimized.range.startLineNumber) return false;
    if (minimized.range.isEmpty() and minimized.text.len == 0) return false;

    const original_value = model.getValueInRange(minimized.range, .LF) catch return false;
    defer original_value.deinit();
    const filter_text = minimized.text;

    const cursor_index = if (cursor_position.column > minimized.range.startColumn)
        @min(cursor_position.column - minimized.range.startColumn, filter_text.len)
    else
        0;

    var filter_before = filter_text[0..cursor_index];
    var filter_after = filter_text[cursor_index..];
    var original_before = original_value.items[0..@min(cursor_index, original_value.items.len)];
    var original_after = original_value.items[@min(cursor_index, original_value.items.len)..];

    const indent_column = lineIndentColumn(model, minimized.range.startLineNumber) catch 1;
    if (minimized.range.startColumn <= indent_column) {
        original_before = std.mem.trimStart(u8, original_before, " \t");
        if (original_before.len == 0) original_after = std.mem.trimStart(u8, original_after, " \t");
        filter_before = std.mem.trimStart(u8, filter_before, " \t");
        if (filter_before.len == 0) filter_after = std.mem.trimStart(u8, filter_after, " \t");
    }

    if (!std.mem.startsWith(u8, filter_before, original_before)) return false;
    const matches = try filters.matchesSubString(allocator, original_after, filter_after);
    if (matches) |ranges| allocator.free(ranges) else return false;
    return true;
}

fn lineIndentColumn(model: *TextModel, line_number: usize) !usize {
    const line = try model.getLineContent(line_number);
    defer line.deinit();
    var column: usize = 1;
    for (line.items) |byte| {
        if (byte == ' ' or byte == '\t') {
            column += 1;
        } else break;
    }
    return column;
}

test "inline completion visibility accepts an insertion at the cursor" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "hello", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 6, 1, 6), " world");
    try std.testing.expect(try inlineCompletionIsVisible(std.testing.allocator, edit, null, ctx.model, Position.init(1, 6)));
}

test "inline completion visibility rejects a replacement that hides the suffix" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "hello", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 6), "help");
    try std.testing.expect(!try inlineCompletionIsVisible(std.testing.allocator, edit, null, ctx.model, Position.init(1, 3)));
}

test "inline completion visibility requires the cursor on the edit line" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "hello", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 6, 1, 6), " world");
    try std.testing.expect(!try inlineCompletionIsVisible(std.testing.allocator, edit, null, ctx.model, Position.init(2, 1)));
}
