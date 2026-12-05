// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/singleTextEditHelpers.ts`.
//
// The terminal model stores UTF-8 columns and LF-normalized text; the helper
// keeps the upstream contract of returning an owned replacement whose text is
// LF-normalized and whose range starts after the common prefix.
const std = @import("std");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const TextReplacement = @import("../../../../common/core/edits/textEdit.zig").TextReplacement;
const Range = @import("../../../../common/core/range.zig").Range;
const TextLength = @import("../../../../common/core/text/textLength.zig").TextLength;
const strings = @import("../../../../../base/common/strings.zig");

/// Removes the part of `edit.text` that already matches the replaced model
/// text. The returned replacement owns `text`.
pub fn singleTextRemoveCommonPrefix(allocator: std.mem.Allocator, edit: TextReplacement, model: *TextModel, valid_model_range: ?Range) !TextReplacement {
    const model_range = if (valid_model_range) |valid| blk: {
        if (edit.range.intersectRanges(&valid)) |intersection| break :blk intersection;
        return edit;
    } else edit.range;
    const normalized = try normalizeEol(allocator, edit.text);
    errdefer allocator.free(normalized);
    const value = model.getValueInRange(model_range, .LF) catch return edit;
    defer value.deinit();
    const common = strings.commonPrefixLength(value.items, normalized);
    const start = TextLength.ofText(value.items[0..common]).addToPosition(edit.range.getStartPosition());
    const text = try allocator.dupe(u8, normalized[common..]);
    allocator.free(normalized);
    return .{
        .range = Range.init(start.lineNumber, start.column, edit.range.endLineNumber, edit.range.endColumn),
        .text = text,
    };
}

/// The augmented completion must replace the base range, but may replace more.
pub fn singleTextEditAugments(edit: TextReplacement, base: TextReplacement) bool {
    return std.mem.startsWith(u8, edit.text, base.text) and rangeExtends(edit.range, base.range);
}

fn rangeExtends(extending: Range, range_to_extend: Range) bool {
    return range_to_extend.getStartPosition().equals(extending.getStartPosition()) and
        range_to_extend.getEndPosition().isBeforeOrEqual(extending.getEndPosition());
}

fn normalizeEol(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, text.len);
    errdefer result.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\r' and index + 1 < text.len and text[index + 1] == '\n') {
            try result.append(allocator, '\n');
            index += 2;
        } else {
            try result.append(allocator, text[index]);
            index += 1;
        }
    }
    return result.toOwnedSlice(allocator);
}

test "singleTextRemoveCommonPrefix removes the matching prefix" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "abc", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "abcdef");
    const result = try singleTextRemoveCommonPrefix(std.testing.allocator, edit, ctx.model, null);
    defer std.testing.allocator.free(result.text);
    try std.testing.expectEqualStrings("def", result.text);
    try std.testing.expectEqual(@as(usize, 1), result.range.startLineNumber);
    try std.testing.expectEqual(@as(usize, 4), result.range.startColumn);
    try std.testing.expectEqual(@as(usize, 4), result.range.endColumn);
}

test "singleTextRemoveCommonPrefix normalizes CRLF" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "a", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 2), "a\r\nb");
    const result = try singleTextRemoveCommonPrefix(std.testing.allocator, edit, ctx.model, null);
    defer std.testing.allocator.free(result.text);
    try std.testing.expectEqualStrings("\nb", result.text);
}

test "singleTextEditAugments requires a prefix and an extending range" {
    const base = TextReplacement.init(Range.init(1, 2, 1, 4), "ab");
    try std.testing.expect(singleTextEditAugments(TextReplacement.init(Range.init(1, 2, 1, 4), "abc"), base));
    try std.testing.expect(!singleTextEditAugments(TextReplacement.init(Range.init(1, 2, 1, 4), "bc"), base));
    try std.testing.expect(!singleTextEditAugments(TextReplacement.init(Range.init(1, 2, 1, 3), "abc"), base));
}
