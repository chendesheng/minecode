// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/computeGhostText.ts`.
//
// Prefix, subword and smart modes use the shared LCS diff and produce the
// same insertion-only parts as upstream; smart mode encodes parentheses by
// nesting level/group and the preview suffix is split into italic parts.
// The upstream last-request diff cache is not ported.
const std = @import("std");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const TextReplacement = @import("../../../../common/core/edits/textEdit.zig").TextReplacement;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const helpers = @import("singleTextEditHelpers.zig");
const diff = @import("../../../../../base/common/diff/diff.zig");

pub const Mode = enum { prefix, subword, subword_smart };

pub const Part = struct {
    column: usize,
    text: []u8,
    /// The italic preview suffix shown after the non-preview insertion.
    preview: bool = false,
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
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        var cursor: usize = 0;
        for (self.parts) |part| {
            const index = @min(part.column - 1, line.len);
            if (index > cursor) try result.appendSlice(allocator, line[cursor..index]);
            try result.appendSlice(allocator, part.text);
            cursor = @max(cursor, index);
        }
        if (cursor < line.len) try result.appendSlice(allocator, line[cursor..]);
        return result.toOwnedSlice(allocator);
    }
};

pub fn computeGhostText(allocator: std.mem.Allocator, edit: TextReplacement, model: *TextModel, mode: Mode, cursor_position: ?Position, preview_suffix_length: usize) !?GhostText {
    var e = try helpers.singleTextRemoveCommonPrefix(allocator, edit, model, null);
    defer allocator.free(e.text);
    if (e.range.endLineNumber != e.range.startLineNumber) return null;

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
    if (value.items.len > 5000 or e.text.len > 5000) return null;
    const preview_start = if (preview_suffix_length >= e.text.len) 0 else e.text.len - preview_suffix_length;
    const changes = if (mode == .subword_smart)
        (try smartStringDiff(allocator, value.items, e.text)) orelse return null
    else
        try diff.stringDiff(allocator, value.items, e.text, false);
    defer allocator.free(changes);
    if (mode == .prefix) {
        if (changes.len > 1) return null;
        if (changes.len == 1 and changes[0].originalStart != @as(isize, @intCast(value.items.len))) return null;
    }
    var parts: std.ArrayList(Part) = .empty;
    errdefer {
        for (parts.items) |part| allocator.free(part.text);
        parts.deinit(allocator);
    }
    for (changes) |change| {
        if (change.originalLength > 0) return null;
        if (change.modifiedLength == 0) continue;
        const insert_column = e.range.startColumn + @as(usize, @intCast(change.originalStart + change.originalLength));
        if (mode == .subword_smart) {
            if (cursor_position) |cursor| {
                if (cursor.lineNumber == e.range.startLineNumber and insert_column < cursor.column) return null;
            }
        }
        const start: usize = @intCast(change.modifiedStart);
        const end: usize = @intCast(change.modifiedStart + change.modifiedLength);
        const non_preview_end = @max(start, @min(end, preview_start));
        if (non_preview_end > start) {
            try parts.append(allocator, .{ .column = insert_column, .text = try allocator.dupe(u8, e.text[start..non_preview_end]) });
        }
        if (end > non_preview_end) {
            try parts.append(allocator, .{ .column = insert_column, .text = try allocator.dupe(u8, e.text[non_preview_end..end]), .preview = true });
        }
    }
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

test "computeGhostText subword inserts around a matched suffix" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foo()baz", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 4, 1, 6), "(x);");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .subword, null, 0)).?;
    defer ghost.deinit();
    const rendered = try ghost.render(std.testing.allocator, "foo()baz");
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("foo(x);baz", rendered);
}

test "computeGhostText smart mode hides insertions before the cursor" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foo()", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 4, 1, 6), "(x);");
    try std.testing.expect((try computeGhostText(std.testing.allocator, edit, ctx.model, .subword_smart, Position.init(1, 6), 0)) == null);
}

const BracketSequence = struct {
    elements: []i32,

    fn init(allocator: std.mem.Allocator, text: []const u8, max_char: i32, smart: bool) !BracketSequence {
        const elements = try allocator.alloc(i32, text.len);
        var level: i32 = 0;
        var group: i32 = 0;
        for (text, 0..) |byte, index| {
            if (smart and byte == '(') {
                const id = group * 100 + level;
                elements[index] = max_char + 2 * id + 1;
                level += 1;
            } else if (smart and byte == ')') {
                level = @max(level - 1, 0);
                const id = group * 100 + level;
                elements[index] = max_char + 2 * id + 2;
                if (level == 0) group += 1;
            } else {
                elements[index] = @as(i32, byte);
            }
        }
        return .{ .elements = elements };
    }

    fn deinit(self: *BracketSequence, allocator: std.mem.Allocator) void {
        allocator.free(self.elements);
    }

    fn sequence(self: *BracketSequence) diff.ISequence {
        return .{ .context = self, .getElementsFn = struct {
            fn get(context: *anyopaque) diff.Elements {
                const self_: *BracketSequence = @ptrCast(@alignCast(context));
                return .{ .ints = self_.elements };
            }
        }.get };
    }
};

/// Upstream `smartDiff`: encodes parentheses by nesting level and group so an
/// opening bracket only matches the corresponding closing bracket, then runs
/// the same LCS. Bracket preprocessing is ASCII-only (`(`/`)`), matching the
/// upstream TODO for other bracket kinds.
fn smartStringDiff(allocator: std.mem.Allocator, original: []const u8, modified: []const u8) !?[]diff.DiffChange {
    if (original.len > 5000 or modified.len > 5000) return null;
    var max_char: i32 = 0;
    for (original) |byte| max_char = @max(max_char, @as(i32, byte));
    for (modified) |byte| max_char = @max(max_char, @as(i32, byte));
    var left = try BracketSequence.init(allocator, original, max_char, true);
    defer left.deinit(allocator);
    var right = try BracketSequence.init(allocator, modified, max_char, true);
    defer right.deinit(allocator);
    var lcs = try diff.LcsDiff.init(allocator, left.sequence(), right.sequence(), null);
    defer lcs.deinit();
    var result = try lcs.computeDiff(false);
    defer result.deinit(allocator);
    return try allocator.dupe(diff.DiffChange, result.changes);
}

test "computeGhostText smart mode matches parentheses by nesting" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "console.log()", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 14), "console.log({ label: \"(\" })");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .subword_smart, Position.init(1, 12), 0)).?;
    defer ghost.deinit();
    const rendered = try ghost.render(std.testing.allocator, "console.log()");
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("console.log({ label: \"(\" })", rendered);
}

test "computeGhostText smart mode keeps a closing parenthesis match" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, ")", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 2), "())");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .subword_smart, Position.init(1, 1), 0)).?;
    defer ghost.deinit();
    const rendered = try ghost.render(std.testing.allocator, ")");
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("())", rendered);
}

test "computeGhostText splits the preview suffix" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foo", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "foobar");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .prefix, null, 2)).?;
    defer ghost.deinit();
    try std.testing.expectEqual(@as(usize, 2), ghost.parts.len);
    try std.testing.expectEqualStrings("b", ghost.parts[0].text);
    try std.testing.expect(!ghost.parts[0].preview);
    try std.testing.expectEqualStrings("ar", ghost.parts[1].text);
    try std.testing.expect(ghost.parts[1].preview);
    const rendered = try ghost.render(std.testing.allocator, "foo");
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("foobar", rendered);
}

test "computeGhostText clamps an oversized preview suffix" {
    const test_support = @import("../../../../test/common/port/testSupport.zig");
    var ctx = try test_support.TestModel.init(std.testing.allocator, "foo", "nullLanguage");
    defer ctx.deinit();
    const edit = TextReplacement.init(Range.init(1, 1, 1, 4), "foobar");
    var ghost = (try computeGhostText(std.testing.allocator, edit, ctx.model, .prefix, null, 20)).?;
    defer ghost.deinit();
    try std.testing.expectEqual(@as(usize, 1), ghost.parts.len);
    try std.testing.expect(ghost.parts[0].preview);
    try std.testing.expectEqualStrings("bar", ghost.parts[0].text);
}
