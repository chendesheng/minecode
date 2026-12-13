// Port of `vscode-markdown-languageservice/src/util/noLinkRanges.ts` over the
// native token stream and `markdown-zig` inline positions.
//
// Block ranges are half-open line ranges, exactly like the upstream token
// maps. Inline code spans keep character ranges so a definition or link that
// begins inside a multi-line code span is excluded.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;
const range_mod = @import("../types/range.zig");
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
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
    blocks_sorted_disjoint: bool = false,
    inline_sorted_disjoint: bool = false,

    pub fn contains(self: *const NoLinkRanges, pos: Position) bool {
        return self.containsExcept(pos, null);
    }

    pub fn containsExcept(self: *const NoLinkRanges, pos: Position, excluded: ?BlockKind) bool {
        if (self.blocks.len > 0) {
            if (self.blocks_sorted_disjoint) {
                if (findBlockBinary(self.blocks, pos.line)) |block| {
                    if (excluded == null or block.kind != excluded.?) return true;
                }
            } else {
                for (self.blocks) |block| {
                    if (excluded != null and block.kind == excluded.?) continue;
                    if (pos.line >= block.start_line and pos.line < block.end_line) return true;
                }
            }
        }
        if (self.inline_ranges.len > 0) {
            if (self.inline_sorted_disjoint) {
                if (containsInlineBinary(self.inline_ranges, pos)) return true;
            } else {
                for (self.inline_ranges) |range| {
                    if (!position_mod.isBefore(pos, range.start) and position_mod.isBefore(pos, range.end)) return true;
                }
            }
        }
        return false;
    }

    pub fn containsPosition(self: *const NoLinkRanges, pos: Position) bool {
        return self.contains(pos);
    }
};

fn findBlockBinary(blocks: []const BlockRange, line: usize) ?BlockRange {
    var low: usize = 0;
    var high: usize = blocks.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (blocks[mid].start_line <= line) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if (low == 0) return null;
    const candidate = blocks[low - 1];
    return if (line < candidate.end_line) candidate else null;
}

fn containsInlineBinary(ranges: []const Range, pos: Position) bool {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (!position_mod.isBefore(pos, ranges[mid].start)) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if (low == 0) return false;
    return position_mod.isBefore(pos, ranges[low - 1].end);
}

fn blockLessThan(_: void, a: BlockRange, b: BlockRange) bool {
    if (a.start_line != b.start_line) return a.start_line < b.start_line;
    return a.end_line < b.end_line;
}

fn rangeLessThan(_: void, a: Range, b: Range) bool {
    if (position_mod.isBefore(a.start, b.start)) return true;
    if (position_mod.isBefore(b.start, a.start)) return false;
    return position_mod.isBefore(a.end, b.end);
}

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
    const block_slice = try blocks.toOwnedSlice();
    if (block_slice.len > 1) {
        support_sort.stable(BlockRange, block_slice, {}, blockLessThan);
    }
    var blocks_disjoint = true;
    if (block_slice.len > 1) {
        for (block_slice[0 .. block_slice.len - 1], block_slice[1..]) |prev, next| {
            if (next.start_line < prev.end_line) {
                blocks_disjoint = false;
                break;
            }
        }
    }

    const inline_ranges = try arena.dupe(Range, inline_code);
    if (inline_ranges.len > 1) {
        support_sort.unstable(Range, inline_ranges, {}, rangeLessThan);
    }
    var inline_disjoint = true;
    if (inline_ranges.len > 1) {
        for (inline_ranges[0 .. inline_ranges.len - 1], inline_ranges[1..]) |prev, next| {
            if (position_mod.isBefore(next.start, prev.end)) {
                inline_disjoint = false;
                break;
            }
        }
    }

    return .{
        .blocks = block_slice,
        .inline_ranges = inline_ranges,
        .blocks_sorted_disjoint = blocks_disjoint,
        .inline_sorted_disjoint = inline_disjoint,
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
