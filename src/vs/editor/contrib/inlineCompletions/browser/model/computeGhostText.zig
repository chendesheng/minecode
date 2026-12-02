// Port of the prefix-mode subset of
// `src/vs/editor/contrib/inlineCompletions/browser/model/computeGhostText.ts`.
//
// The terminal currently renders one ghost-text part per line and does not
// implement the upstream subword LCS/smart-bracket diff. Prefix mode (the
// default `editor.inlineSuggest.mode` fallback) is ported literally: after
// removing the common prefix, only trailing insertions are visible.
const std = @import("std");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const TextReplacement = @import("../../../../common/core/edits/textEdit.zig").TextReplacement;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const helpers = @import("singleTextEditHelpers.zig");

pub const Mode = enum { prefix, subword, subword_smart };

pub const Part = struct {
    column: usize,
    text: []u8,
};

pub const GhostText = struct {
    allocator: std.mem.Allocator,
    line_number: usize,
    parts: []Part,

    pub fn deinit(self: *GhostText) void {
        for (self.parts) |part| self.allocator.free(part.text);
        self.allocator.free(self.parts);
        self.* = undefined;
    }

    pub fn isEmpty(self: *const GhostText) bool {
        for (self.parts) |part| if (part.text.len != 0) return false;
        return true;
    }

    pub fn lineCount(self: *const GhostText) usize {
        var count: usize = 1;
        for (self.parts) |part| {
            var lines: usize = 1;
            for (part.text) |byte| if (byte == '\n') {
                lines += 1;
            };
            count += lines - 1;
        }
        return count;
    }

    /// Applies the parts to the given model line (1-based columns).
    pub fn render(self: *const GhostText, allocator: std.mem.Allocator, line: []const u8) ![]u8 {
        var result = std.array_list.Managed(u8).init(allocator);
        errdefer result.deinit();
        var cursor: usize = 0;
        for (self.parts) |part| {
            const index = @min(part.column - 1, line.len);
            if (index > cursor) try result.appendSlice(line[cursor..index]);
            try result.appendSlice(part.text);
            cursor = @max(cursor, index);
        }
        if (cursor < line.len) try result.appendSlice(line[cursor..]);
        return result.toOwnedSlice();
    }
};

pub fn computeGhostText(allocator: std.mem.Allocator, edit: TextReplacement, model: *TextModel, mode: Mode, cursor_position: ?Position, preview_suffix_length: usize) !?GhostText {
    var e = try helpers.singleTextRemoveCommonPrefix(allocator, edit, model, null);
    defer allocator.free(e.text);
    if (e.range.endLineNumber != e.range.startLineNumber) return null;
    if (mode != .prefix) return null;

    const source = try model.getLineContent(e.range.startLineNumber);
    defer source.deinit();
    const source_indent = leadingWhitespace(source.items);
    if (e.range.startColumn - 1 <= source_indent.len) {
        const replaced_indent = source.items[e.range.startColumn - 1 .. @min(source_indent.len, source.items.len)];
        const added_indent = leadingWhitespace(e.text);
        const text = if (std.mem.startsWith(u8, e.text, replaced_indent))
            try allocator.dupe(u8, e.text[replaced_indent.len..])
        else
            try allocator.dupe(u8, e.text[added_indent.len..]);
        const start = e.range.getStartPosition();
        const new_start_column = if (start.column + replaced_indent.len <= e.range.endColumn)
            start.column + replaced_indent.len
        else
            e.range.endColumn;
        allocator.free(e.text);
        e = .{ .range = Range.init(start.lineNumber, new_start_column, start.lineNumber, e.range.endColumn), .text = text };
    }

    const value = try model.getValueInRange(e.range, .LF);
    defer value.deinit();
    if (preview_suffix_length > 0) {
        // The non-preview split is only consumed by the subword modes.
        return null;
    }
    if (!std.mem.startsWith(u8, e.text, value.items)) return null;
    const remainder = e.text[value.items.len..];
    var parts: std.ArrayList(Part) = .empty;
    errdefer {
        for (parts.items) |part| allocator.free(part.text);
        parts.deinit(allocator);
    }
    if (remainder.len != 0) {
        try parts.append(allocator, .{ .column = e.range.startColumn + value.items.len, .text = try allocator.dupe(u8, remainder) });
    }
    _ = cursor_position;
    return .{ .allocator = allocator, .line_number = e.range.startLineNumber, .parts = try parts.toOwnedSlice(allocator) };
}

fn leadingWhitespace(text: []const u8) []const u8 {
    var length: usize = 0;
    while (length < text.len and (text[length] == ' ' or text[length] == '\t')) length += 1;
    return text[0..length];
}

test "computeGhostText prefix insertion" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foobaz", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "foobar");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .prefix, null, 0)).?;
    defer ghost.deinit();
    try std.testing.expectEqual(@as(usize, 1), ghost.parts.len);
    try std.testing.expectEqual(@as(usize, 4), ghost.parts[0].column);
    try std.testing.expectEqualStrings("bar", ghost.parts[0].text);
    const rendered = try ghost.render(std.testing.allocator, "foobaz");
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("foobarbaz", rendered);
}

test "computeGhostText rejects a replacement" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foobaz", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "boobar");
    try std.testing.expect((try computeGhostText(std.testing.allocator, edit, ctx.model, .prefix, null, 0)) == null);
}

test "computeGhostText accepts an empty insertion" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foo", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "foo");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .prefix, null, 0)).?;
    defer ghost.deinit();
    try std.testing.expect(ghost.isEmpty());
}
