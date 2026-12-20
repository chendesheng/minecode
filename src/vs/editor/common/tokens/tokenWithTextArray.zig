// Port of `src/vs/editor/common/tokens/tokenWithTextArray.ts`.
//
// Zig adaptation: token texts are borrowed slices instead of owned strings,
// and `toLineTokens` takes the allocator explicitly.
const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const OffsetRange = @import("../core/ranges/offsetRange.zig").OffsetRange;
const LineTokens = @import("./lineTokens.zig").LineTokens;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const TokenMetadata = @import("../encodedTokenAttributes.zig").TokenMetadata;

/// This class represents a sequence of tokens, where each token carries its
/// own text. The text slices are borrowed and must outlive this array.
pub const TokenWithTextArray = struct {
    allocator: std.mem.Allocator,
    _tokenInfo: ArrayList(TokenWithTextInfo),

    pub fn fromLineTokens(lineTokens: *const LineTokens) !TokenWithTextArray {
        var tokenInfo: ArrayList(TokenWithTextInfo) = .empty;
        errdefer tokenInfo.deinit(lineTokens.allocator);
        for (0..lineTokens.getCount()) |i| {
            try tokenInfo.append(lineTokens.allocator, .{
                .text = lineTokens.getTokenText(i),
                .metadata = lineTokens.getMetadata(i),
            });
        }
        return TokenWithTextArray.init(lineTokens.allocator, tokenInfo);
    }

    pub fn init(allocator: std.mem.Allocator, tokenInfo: ArrayList(TokenWithTextInfo)) TokenWithTextArray {
        return .{ .allocator = allocator, ._tokenInfo = tokenInfo };
    }

    pub fn deinit(self: *TokenWithTextArray) void {
        self._tokenInfo.deinit(self.allocator);
    }

    pub fn toLineTokens(self: *const TokenWithTextArray, allocator: Allocator, decoder: *LanguageIdCodec) !LineTokens {
        return try LineTokens.createFromTextAndMetadata(allocator, self._tokenInfo.items, decoder);
    }

    pub fn forEach(self: *const TokenWithTextArray, context: anytype, cb: fn (range: OffsetRange, tokenInfo: TokenWithTextInfo, ctx: @TypeOf(context)) void) void {
        var lengthSum: usize = 0;
        for (self._tokenInfo.items) |tokenInfo| {
            const range = OffsetRange.init(lengthSum, lengthSum + tokenInfo.text.len);
            cb(range, tokenInfo, context);
            lengthSum += tokenInfo.text.len;
        }
    }

    pub fn map(self: *const TokenWithTextArray, comptime T: type, context: anytype, cb: fn (range: OffsetRange, tokenInfo: TokenWithTextInfo, ctx: @TypeOf(context)) T) !ArrayList(T) {
        var result: ArrayList(T) = .empty;
        errdefer result.deinit(self.allocator);
        var lengthSum: usize = 0;
        for (self._tokenInfo.items) |tokenInfo| {
            const range = OffsetRange.init(lengthSum, lengthSum + tokenInfo.text.len);
            try result.append(self.allocator, cb(range, tokenInfo, context));
            lengthSum += tokenInfo.text.len;
        }
        return result;
    }

    pub fn slice(self: *const TokenWithTextArray, range: OffsetRange) !TokenWithTextArray {
        var result: ArrayList(TokenWithTextInfo) = .empty;
        errdefer result.deinit(self.allocator);
        var lengthSum: usize = 0;
        for (self._tokenInfo.items) |tokenInfo| {
            const tokenStart = lengthSum;
            const tokenEndEx = tokenStart + tokenInfo.text.len;
            if (tokenEndEx > range.start) {
                if (tokenStart >= range.endExclusive) break;
                const deltaBefore = range.start -| tokenStart;
                const deltaAfter = tokenEndEx -| range.endExclusive;
                try result.append(self.allocator, .{
                    .text = tokenInfo.text[deltaBefore .. tokenInfo.text.len - deltaAfter],
                    .metadata = tokenInfo.metadata,
                });
            }
            lengthSum = tokenEndEx;
        }
        return TokenWithTextArray.init(self.allocator, result);
    }

    pub fn append(self: *const TokenWithTextArray, other: *const TokenWithTextArray) !TokenWithTextArray {
        var result: ArrayList(TokenWithTextInfo) = .empty;
        errdefer result.deinit(self.allocator);
        try result.appendSlice(self.allocator, self._tokenInfo.items);
        try result.appendSlice(self.allocator, other._tokenInfo.items);
        return TokenWithTextArray.init(self.allocator, result);
    }
};

pub const TokenWithTextInfo = @import("./lineTokens.zig").TokenTextMetadata;

pub const TokenWithTextArrayBuilder = struct {
    allocator: std.mem.Allocator,
    _tokens: ArrayList(TokenWithTextInfo),

    pub fn init(allocator: Allocator) TokenWithTextArrayBuilder {
        return .{ .allocator = allocator, ._tokens = .empty };
    }

    pub fn deinit(self: *TokenWithTextArrayBuilder) void {
        self._tokens.deinit(self.allocator);
    }

    pub fn add(self: *TokenWithTextArrayBuilder, text: []const u8, metadata: TokenMetadata) !void {
        try self._tokens.append(self.allocator, .{ .text = text, .metadata = metadata });
    }

    pub fn build(self: *TokenWithTextArrayBuilder) TokenWithTextArray {
        const tokens = self._tokens;
        self._tokens = .empty;
        return TokenWithTextArray.init(self.allocator, tokens);
    }
};
