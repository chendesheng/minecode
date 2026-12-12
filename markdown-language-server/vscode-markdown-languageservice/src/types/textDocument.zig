// Native port of the `ITextDocument` contract from
// `vscode-markdown-languageservice/src/types/textDocument.ts`.
//
// Adaptations:
// - the document borrows its text; the owning server document controls the
//   lifetime and rebuilds this view after each edit;
// - `lineCount` and `positionAt`/`offsetAt` use zero-based UTF-8 byte columns;
// - no LSP `URI` object is stored here. Callers own the resource identity.

const std = @import("std");
const Allocator = std.mem.Allocator;
const position = @import("position.zig");
const Position = position.Position;
const range_mod = @import("range.zig");
const Range = range_mod.Range;

pub const TextDocument = struct {
    allocator: Allocator,
    uri: []const u8,
    language_id: []const u8,
    version: i64,
    text: []const u8,
    line_starts: []usize,

    pub fn init(
        allocator: Allocator,
        uri: []const u8,
        language_id: []const u8,
        version: i64,
        text: []const u8,
    ) !TextDocument {
        return .{
            .allocator = allocator,
            .uri = uri,
            .language_id = language_id,
            .version = version,
            .text = text,
            .line_starts = try computeLineStarts(allocator, text),
        };
    }

    pub fn deinit(self: *TextDocument) void {
        self.allocator.free(self.line_starts);
        self.line_starts = &.{};
    }

    pub fn lineCount(self: *const TextDocument) usize {
        return self.line_starts.len;
    }

    fn computeLineStarts(allocator: Allocator, text: []const u8) ![]usize {
        var starts: std.ArrayList(usize) = .empty;
        errdefer starts.deinit(allocator);
        try starts.ensureTotalCapacity(allocator, text.len / 32 + 2);
        try starts.append(allocator, 0);
        var index: usize = 0;
        while (std.mem.indexOfAnyPos(u8, text, index, "\n\r")) |found| {
            if (text[found] == '\r' and found + 1 < text.len and text[found + 1] == '\n') {
                index = found + 2;
            } else {
                index = found + 1;
            }
            try starts.append(allocator, index);
        }
        return starts.toOwnedSlice(allocator);
    }

    /// Start offset of a line. Out-of-range lines clamp to the text end.
    pub fn lineStart(self: *const TextDocument, line: usize) usize {
        if (line >= self.line_starts.len) return self.text.len;
        return self.line_starts[line];
    }

    /// End offset of a line excluding its `\n`/`\r\n` terminator.
    pub fn lineEnd(self: *const TextDocument, line: usize) usize {
        if (line >= self.line_starts.len) return self.text.len;
        var end = if (line + 1 < self.line_starts.len) self.line_starts[line + 1] else self.text.len;
        if (end > 0 and end <= self.text.len and self.text[end - 1] == '\n') end -= 1;
        if (end > 0 and self.text[end - 1] == '\r') end -= 1;
        return @max(end, self.line_starts[line]);
    }

    /// Upstream `getLine`: the line without its line ending.
    pub fn getLine(self: *const TextDocument, line: usize) []const u8 {
        if (line >= self.line_starts.len) return "";
        return self.text[self.line_starts[line]..self.lineEnd(line)];
    }

    pub fn positionAt(self: *const TextDocument, offset_in: usize) Position {
        if (self.line_starts.len == 0) return .{ .line = 0, .character = 0 };
        const offset = @min(offset_in, self.text.len);
        var low: usize = 0;
        var high: usize = self.line_starts.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.line_starts[mid] <= offset) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        const line = low - 1;
        return .{ .line = line, .character = offset - self.line_starts[line] };
    }

    pub fn offsetAt(self: *const TextDocument, pos: Position) usize {
        if (pos.line >= self.line_starts.len) return self.text.len;
        const start = self.line_starts[pos.line];
        const length = self.lineEnd(pos.line) - start;
        return start + @min(pos.character, length);
    }

    /// Borrowed source text inside a range. The range is clamped to the
    /// document, matching the LSP text-document contract.
    pub fn getText(self: *const TextDocument, range: Range) []const u8 {
        const start = self.offsetAt(range.start);
        const end = @max(start, self.offsetAt(range.end));
        return self.text[start..end];
    }

    pub fn fullRange(self: *const TextDocument) Range {
        if (self.line_starts.len == 0) return Range.create(0, 0, 0, 0);
        const last = self.line_starts.len - 1;
        return Range.fromPositions(
            Position.create(0, 0),
            Position.create(last, self.lineEnd(last) - self.line_starts[last]),
        );
    }
};

const testing = std.testing;

test "text document: UTF-8 positions, CRLF lines and trailing newline" {
    var doc = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, "# Hé\r\n\r\nbody\n");
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 4), doc.lineCount());
    try testing.expectEqualStrings("# Hé", doc.getLine(0));
    try testing.expectEqualStrings("", doc.getLine(1));
    try testing.expectEqualStrings("body", doc.getLine(2));
    try testing.expectEqualStrings("", doc.getLine(3));

    // Columns are UTF-8 bytes: é is two bytes.
    const pos = doc.positionAt(4);
    try testing.expectEqual(@as(usize, 0), pos.line);
    try testing.expectEqual(@as(usize, 4), pos.character);
    try testing.expectEqual(@as(usize, 4), doc.offsetAt(pos));

    const body = doc.positionAt(9);
    try testing.expectEqual(@as(usize, 2), body.line);
    try testing.expectEqual(@as(usize, 0), body.character);
    try testing.expectEqualStrings("ody", doc.getText(Range.create(2, 1, 2, 4)));
}
