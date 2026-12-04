// Port of `vscode-markdown-languageservice/src/util/noLinkRanges.ts` over the
// native token stream and `markdown-zig` inline positions.
//
// Block ranges are half-open line ranges, exactly like the upstream token
// maps. Inline code spans keep character ranges so a definition or link that
// begins inside a multi-line code span is excluded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const range_mod = @import("../types/range.zig");
const Position = @import("../types/position.zig").Position;
const Range = range_mod.Range;
const parser = @import("../parser.zig");
const Token = parser.Token;

pub const BlockKind = enum { code_block, fence, html_block };

pub const BlockRange = struct {
    start_line: usize,
    end_line: usize,
    kind: BlockKind,
};

pub const NoLinkRanges = struct {
    blocks: []BlockRange = &.{},
    inline_ranges: []Range = &.{},

    pub fn contains(self: *const NoLinkRanges, pos: Position) bool {
        return self.containsExcept(pos, null);
    }

    pub fn containsExcept(self: *const NoLinkRanges, pos: Position, excluded: ?BlockKind) bool {
        for (self.blocks) |block| {
            if (excluded != null and block.kind == excluded.?) continue;
            if (pos.line >= block.start_line and pos.line < block.end_line) return true;
        }
        for (self.inline_ranges) |range| {
            if (range.containsPosition(pos)) return true;
        }
        return false;
    }

    pub fn containsPosition(self: *const NoLinkRanges, pos: Position) bool {
        return self.contains(pos);
    }
};

pub fn compute(arena: Allocator, tokens: []const Token, inline_code: []const Range) !NoLinkRanges {
    var blocks = std.array_list.Managed(BlockRange).init(arena);
    for (tokens) |token| {
        switch (token.type) {
            .code_block, .fence, .html_block => {
                const map = token.map orelse continue;
                const kind: BlockKind = switch (token.type) {
                    .code_block => .code_block,
                    .fence => .fence,
                    .html_block => .html_block,
                    else => unreachable,
                };
                try blocks.append(.{ .start_line = map[0], .end_line = map[1], .kind = kind });
            },
            else => {},
        }
    }
    const inline_ranges = try arena.dupe(Range, inline_code);
    return .{
        .blocks = try blocks.toOwnedSlice(),
        .inline_ranges = inline_ranges,
    };
}

const testing = std.testing;

test "no-link ranges: block and inline coverage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = [_]Token{
        .{ .type = .fence, .map = .{ 1, 3 } },
        .{ .type = .text, .map = null },
    };
    const ranges = try compute(arena.allocator(), &tokens, &.{Range.create(4, 2, 4, 8)});
    try testing.expect(ranges.contains(Position.create(1, 0)));
    try testing.expect(ranges.contains(Position.create(2, 99)));
    try testing.expect(!ranges.contains(Position.create(3, 0)));
    try testing.expect(ranges.contains(Position.create(4, 4)));
    try testing.expect(!ranges.contains(Position.create(4, 9)));
    try testing.expect(!ranges.containsExcept(Position.create(1, 0), .fence));
    try testing.expect(ranges.containsExcept(Position.create(1, 0), .html_block));
}
