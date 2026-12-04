// Port of `src/vs/editor/common/tokens/contiguousTokensEditing.ts`.
//
// Zig adaptation: the flat `Uint32Array` token pairs are represented as
// `TokenPacked` values, and edits mutate the optional list in place instead of
// returning a replacement buffer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const LineTokens = @import("./lineTokens.zig").LineTokens;
const usizeSub = @import("../../../base/common/utils.zig").usizeSub;
const TokenPacked = @import("./lineTokens.zig").TokenPacked;

pub const EMPTY_LINE_TOKENS = &[_]TokenPacked{};
pub const ContiguousTokensEditing = struct {
    pub fn deleteBeginning(allocator: Allocator, _lineTokens: *?std.ArrayList(TokenPacked), toChIndex: usize) !void {
        if (_lineTokens.* == null or _lineTokens.*.?.items.len == 0) {
            return;
        }

        try ContiguousTokensEditing.delete(allocator, _lineTokens, 0, toChIndex);
    }

    pub fn deleteEnding(allocator: Allocator, _lineTokens: *?std.ArrayList(TokenPacked), fromChIndex: usize) !void {
        if (_lineTokens.* == null or _lineTokens.*.?.items.len == 0) {
            return;
        }

        const lineTextLength = _lineTokens.*.?.getLast().endOffset;
        if (fromChIndex >= lineTextLength) return;
        try ContiguousTokensEditing.delete(allocator, _lineTokens, fromChIndex, lineTextLength);
    }

    pub fn delete(allocator: Allocator, _lineTokens: *?std.ArrayList(TokenPacked), fromChIndex: usize, toChIndex: usize) !void {
        if (_lineTokens.* == null or _lineTokens.*.?.items.len == 0 or fromChIndex >= toChIndex) {
            return;
        }

        const lineTokens = &_lineTokens.*.?;
        var tokens: []TokenPacked = lineTokens.items;
        const tokensCount = tokens.len;

        // special case: deleting everything
        if (fromChIndex == 0 and lineTokens.getLast().endOffset == toChIndex) {
            try lineTokens.resize(allocator, 0);
            return;
        }

        const fromTokenIndex = LineTokens.findIndexInTokensArray(tokens, fromChIndex);
        const fromTokenStartOffset = if (fromTokenIndex > 0) tokens[(fromTokenIndex - 1)].endOffset else 0;
        const fromTokenEndOffset = tokens[fromTokenIndex].endOffset;

        if (toChIndex < fromTokenEndOffset) {
            // the delete range is inside a single token
            const delta: u32 = @intCast(toChIndex - fromChIndex);
            for (fromTokenIndex..tokensCount) |i| {
                tokens[i].endOffset -= delta;
            }
            return;
        }

        var dest: usize = undefined;
        var lastEnd: usize = undefined;
        if (fromTokenStartOffset != fromChIndex) {
            tokens[fromTokenIndex].endOffset = @intCast(fromChIndex);
            dest = fromTokenIndex + 1;
            lastEnd = fromChIndex;
        } else {
            dest = fromTokenIndex;
            lastEnd = fromTokenStartOffset;
        }

        const delta: u32 = @intCast(usizeSub(toChIndex, fromChIndex));
        for (fromTokenIndex + 1..tokensCount) |tokenIndex| {
            // Upstream uses JS numbers here and may produce a negative
            // intermediate value. Only the tokens that end after the deleted
            // range are kept.
            const tokenEndOffset = @as(isize, @intCast(tokens[tokenIndex].endOffset)) - @as(isize, @intCast(delta));
            if (tokenEndOffset > @as(isize, @intCast(lastEnd))) {
                const end: usize = @intCast(tokenEndOffset);
                tokens[dest].endOffset = @intCast(end);
                tokens[dest].metadata = tokens[tokenIndex].metadata;
                dest += 1;
                lastEnd = end;
            }
        }

        if (dest == tokens.len) {
            // nothing to trim
            return;
        }

        try lineTokens.resize(allocator, dest);
    }

    pub fn append(allocator: Allocator, _lineTokens: *?std.ArrayList(TokenPacked), _otherTokens: *?std.ArrayList(TokenPacked)) !void {
        const other = _otherTokens.* orelse {
            // cannot determine combined line length...
            if (_lineTokens.*) |*tokens| tokens.deinit(allocator);
            _lineTokens.* = null;
            return;
        };
        if (other.items.len == 0) return;

        if (_lineTokens.* == null) return;
        const lineTokens = &_lineTokens.*.?;
        if (lineTokens.items.len == 0) {
            // Move the other list into this slot; both lists belong to the same
            // store and share its allocator.
            lineTokens.deinit(allocator);
            _lineTokens.* = other;
            _otherTokens.* = null;
            return;
        }

        const delta = lineTokens.items[lineTokens.items.len - 1].endOffset;
        // Copy first because appending may reallocate `lineTokens`.
        const copied = try allocator.dupe(TokenPacked, other.items);
        defer allocator.free(copied);
        for (copied) |*token| {
            token.endOffset += delta;
        }
        try lineTokens.appendSlice(allocator, copied);
    }

    pub fn insert(_lineTokens: *?std.ArrayList(TokenPacked), chIndex: usize, textLength: usize) void {
        if (_lineTokens.* == null or _lineTokens.*.?.items.len == 0) {
            // nothing to do
            return;
        }

        const lineTokens = &_lineTokens.*.?;
        const tokens = lineTokens.items;

        var fromTokenIndex = LineTokens.findIndexInTokensArray(tokens, chIndex);
        if (fromTokenIndex > 0) {
            const fromTokenStartOffset = tokens[fromTokenIndex - 1].endOffset;
            if (fromTokenStartOffset == chIndex) {
                fromTokenIndex -= 1;
            }
        }
        for (tokens[fromTokenIndex..]) |*token| {
            token.endOffset += @intCast(textLength);
        }
    }
};

test "ContiguousTokensEditing.delete skips tokens before the deleted range" {
    const allocator = std.testing.allocator;
    var tokens: std.ArrayList(TokenPacked) = .empty;
    try tokens.append(allocator, .{ .endOffset = 2, .metadata = .default });
    try tokens.append(allocator, .{ .endOffset = 4, .metadata = .default });
    try tokens.append(allocator, .{ .endOffset = 10, .metadata = .default });

    var optional: ?std.ArrayList(TokenPacked) = tokens;
    defer if (optional) |*value| value.deinit(allocator);
    try ContiguousTokensEditing.delete(allocator, &optional, 0, 8);
    const result = optional.?;
    try std.testing.expectEqual(@as(usize, 1), result.items.len);
    try std.testing.expectEqual(@as(u32, 2), result.items[0].endOffset);
}

test "ContiguousTokensEditing.append releases an empty destination buffer" {
    const allocator = std.testing.allocator;
    var first: ?std.ArrayList(TokenPacked) = .empty;
    try first.?.append(allocator, .{ .endOffset = 4, .metadata = .default });
    try ContiguousTokensEditing.delete(allocator, &first, 0, 4);
    try std.testing.expectEqual(@as(usize, 0), first.?.items.len);

    var second: ?std.ArrayList(TokenPacked) = .empty;
    try second.?.append(allocator, .{ .endOffset = 4, .metadata = .default });

    try ContiguousTokensEditing.append(allocator, &first, &second);
    var result = first.?;
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.items.len);
}

test "ContiguousTokensEditing.append frees the destination when other is null" {
    const allocator = std.testing.allocator;
    var first: ?std.ArrayList(TokenPacked) = .empty;
    try first.?.append(allocator, .{ .endOffset = 4, .metadata = .default });

    var none: ?std.ArrayList(TokenPacked) = null;
    try ContiguousTokensEditing.append(allocator, &first, &none);
    try std.testing.expect(first == null);
}
