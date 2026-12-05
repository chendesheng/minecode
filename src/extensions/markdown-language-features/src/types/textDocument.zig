// Port of the `ITextDocument` contract from
// `extensions/markdown-language-features/src/types/textDocument.ts`.
//
// The upstream interface is the minimal `vscode.TextDocument` surface the
// extension uses. This port borrows the document text and URI (the caller owns
// both) and keeps the markdown language service's zero-based UTF-8 byte
// columns, matching the editor model and AGENTS.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const position_mod = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/position.zig");
const range_mod = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/types/range.zig");

pub const Position = position_mod.Position;
pub const Range = range_mod.Range;

pub const ITextDocument = struct {
    allocator: Allocator,
    uri: URI,
    text: []const u8,
    line_starts: []usize,

    pub const init = create;

    pub fn create(allocator: Allocator, uri: URI, text: []const u8) !ITextDocument {
        return .{
            .allocator = allocator,
            .uri = uri,
            .text = text,
            .line_starts = try computeLineStarts(allocator, text),
        };
    }

    pub fn deinit(self: *ITextDocument) void {
        self.allocator.free(self.line_starts);
        self.line_starts = &.{};
    }

    pub fn lineCount(self: *const ITextDocument) usize {
        return self.line_starts.len;
    }

    pub fn lineStart(self: *const ITextDocument, line: usize) usize {
        if (line >= self.line_starts.len) return self.text.len;
        return self.line_starts[line];
    }

    /// End offset of a line excluding its `\n`/`\r\n` terminator.
    pub fn lineEnd(self: *const ITextDocument, line: usize) usize {
        if (line >= self.line_starts.len) return self.text.len;
        var end = if (line + 1 < self.line_starts.len) self.line_starts[line + 1] else self.text.len;
        if (end > 0 and end <= self.text.len and self.text[end - 1] == '\n') end -= 1;
        if (end > 0 and self.text[end - 1] == '\r') end -= 1;
        return @max(end, self.line_starts[line]);
    }

    pub fn getLine(self: *const ITextDocument, line: usize) []const u8 {
        if (line >= self.line_starts.len) return "";
        return self.text[self.line_starts[line]..self.lineEnd(line)];
    }

    pub fn positionAt(self: *const ITextDocument, offset_in: usize) Position {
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

    /// Character offsets clamp to the line content (excluding the terminator),
    /// like `vscode.TextDocument.offsetAt`.
    pub fn offsetAt(self: *const ITextDocument, pos: Position) usize {
        if (pos.line >= self.line_starts.len) return self.text.len;
        const start = self.line_starts[pos.line];
        const length = self.lineEnd(pos.line) - start;
        return start + @min(pos.character, length);
    }

    /// Borrowed source text inside a range, clamped to the document.
    pub fn getText(self: *const ITextDocument, range: Range) []const u8 {
        const start = self.offsetAt(range.start);
        const end = @max(start, self.offsetAt(range.end));
        return self.text[start..end];
    }

    pub fn fullRange(self: *const ITextDocument) Range {
        if (self.line_starts.len == 0) return Range.create(0, 0, 0, 0);
        const last = self.line_starts.len - 1;
        return Range.fromPositions(
            Position.create(0, 0),
            Position.create(last, self.lineEnd(last) - self.line_starts[last]),
        );
    }
};

fn computeLineStarts(allocator: Allocator, text: []const u8) ![]usize {
    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(allocator);
    try starts.append(allocator, 0);
    for (text, 0..) |byte, index| {
        if (byte == '\n') try starts.append(allocator, index + 1);
    }
    return starts.toOwnedSlice(allocator);
}

const testing = std.testing;

test "text document: CRLF lines, clamping and range text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const uri = try uri_mod.parse(arena, "file:///readme.md");

    var doc = try ITextDocument.create(arena, uri, "hello\r\n\r\nworld");
    try testing.expectEqual(@as(usize, 3), doc.lineCount());
    try testing.expectEqualStrings("hello", doc.getLine(0));
    try testing.expectEqualStrings("", doc.getLine(1));
    try testing.expectEqualStrings("world", doc.getLine(2));
    try testing.expectEqualStrings("hello", doc.getText(Range.create(0, 0, 0, 99)));
    try testing.expectEqualStrings("lo\r\n\r\nwo", doc.getText(Range.create(0, 3, 2, 2)));
}
