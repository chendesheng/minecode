// Port of the `Basic` case from
// `src/vs/editor/test/common/model/bracketPairColorizer/tokenizer.test.ts`.
//
// The tokenizer exposes the peek/read/skip stream. The custom document below reproduces upstream's
// TokenizedDocument for the two lines of the test.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const TestModel = @import("../../port/testSupport.zig").TestModel;
const TokenizationRegistry = @import("../../../../common/tokenizationRegistry.zig").TokenizationRegistry;
const languages = @import("../../../../common/languages.zig");
const ITokenizationSupport = languages.ITokenizationSupport;
const IState = languages.IState;
const EncodedTokenizationResult = languages.EncodedTokenizationResult;
const NullState = @import("../../../../common/languages/nullTokenize.zig").NullState;
const TokenPacked = @import("../../../../common/tokens/lineTokens.zig").TokenPacked;
const TokenMetadata = @import("../../../../common/encodedTokenAttributes.zig").TokenMetadata;
const StandardTokenType = @import("../../../../common/encodedTokenAttributes.zig").StandardTokenType;
const LanguageConfiguration = @import("../../../../common/languages/languageConfiguration.zig");
const CharacterPair = LanguageConfiguration.CharacterPair;
const tree = @import("../../../../common/model/bracketPairsTextModelPart/bracketPairsTree/bracketPairsTree.zig");
const Tokenizer = @import("../../../../common/model/bracketPairsTextModelPart/bracketPairsTree/tokenizer.zig").Tokenizer;
const tokenizer_mod = @import("../../../../common/model/bracketPairsTextModelPart/bracketPairsTree/tokenizer.zig");

const language_id = "tokenizerTestMode";

fn makeToken(allocator: Allocator, tokens: *ArrayList(TokenPacked), end: usize, token_type: StandardTokenType) !void {
    var metadata = TokenMetadata.default;
    metadata.languageId = 0;
    metadata.tokenType = token_type;
    metadata.balancedBrackets = true;
    try tokens.append(allocator, .{ .endOffset = @intCast(end), .metadata = metadata });
}

const Support = struct {
    fn getInitialState(_: *anyopaque, _: Allocator) anyerror!IState {
        return NullState;
    }

    fn tokenizeEncoded(_: *anyopaque, _: std.Io, allocator: Allocator, line: []const u8, _: bool, _: IState) anyerror!EncodedTokenizationResult {
        var tokens: ArrayList(TokenPacked) = .empty;
        errdefer tokens.deinit(allocator);
        if (std.mem.eql(u8, line, " { } begin end")) {
            try makeToken(allocator, &tokens, 0, .Other);
            try makeToken(allocator, &tokens, 5, .Other);
            try makeToken(allocator, &tokens, 7, .Other);
        } else {
            try makeToken(allocator, &tokens, 0, .Other);
            try makeToken(allocator, &tokens, 5, .Comment);
            try makeToken(allocator, &tokens, 6, .Other);
        }
        return .{ .tokens = try tokens.toOwnedSlice(allocator), .endState = NullState };
    }

    fn dispose(_: *anyopaque) void {}
};

test "bracket tokenizer: Basic" {
    const allocator = std.testing.allocator;
    const support = ITokenizationSupport{ .context = undefined, .vtable = &.{
        .getInitialState = Support.getInitialState,
        .tokenizeEncoded = Support.tokenizeEncoded,
        .dispose = Support.dispose,
    } };
    try TokenizationRegistry.instance.register(language_id, support);
    defer TokenizationRegistry.instance.unregister(language_id);

    var ctx = try TestModel.init(allocator, " { } begin end\nhello{}", language_id);
    defer ctx.deinit();

    var brackets = [_]CharacterPair{ .{ "{", "}" }, .{ "[", "]" }, .{ "(", ")" }, .{ "begin", "end" } };
    var config = LanguageConfiguration.empty();
    config.brackets = &brackets;
    try ctx.languageService.registerLanguageConfiguration(language_id, config);
    ctx.model.forceTokenization(2);

    var ids = tree.StringIdProvider.init(allocator);
    defer ids.deinit();
    var bracket_map = std.StringHashMap(tree.LanguageBrackets).init(allocator);
    defer {
        var it = bracket_map.valueIterator();
        while (it.next()) |value| {
            value.defs.deinit(allocator);
            value.all.deinit(allocator);
        }
        bracket_map.deinit();
    }

    var tokenizer = Tokenizer.init(allocator, ctx.model, ctx.languageConfigurationService, &ids, &bracket_map);
    defer tokenizer.deinit();
    tokenizer.enableLazy(false);

    const Expected = struct {
        text: []const u8,
        bracket_key: ?[]const u8,
        bracket_keys: []const []const u8,
        kind: tokenizer_mod.TokenKind,
    };
    const expected = [_]Expected{
        .{ .text = " ", .bracket_key = null, .bracket_keys = &.{}, .kind = .text },
        .{ .text = "{", .bracket_key = "tokenizerTestMode:::{", .bracket_keys = &.{"tokenizerTestMode:::{"}, .kind = .opening_bracket },
        .{ .text = " ", .bracket_key = null, .bracket_keys = &.{}, .kind = .text },
        .{ .text = "}", .bracket_key = "tokenizerTestMode:::{", .bracket_keys = &.{"tokenizerTestMode:::{"}, .kind = .closing_bracket },
        .{ .text = " ", .bracket_key = null, .bracket_keys = &.{}, .kind = .text },
        .{ .text = "begin", .bracket_key = "tokenizerTestMode:::begin", .bracket_keys = &.{"tokenizerTestMode:::begin"}, .kind = .opening_bracket },
        .{ .text = " ", .bracket_key = null, .bracket_keys = &.{}, .kind = .text },
        .{ .text = "end", .bracket_key = "tokenizerTestMode:::begin", .bracket_keys = &.{"tokenizerTestMode:::begin"}, .kind = .closing_bracket },
        .{ .text = "\nhello{", .bracket_key = null, .bracket_keys = &.{}, .kind = .text },
        .{ .text = "}", .bracket_key = "tokenizerTestMode:::{", .bracket_keys = &.{"tokenizerTestMode:::{"}, .kind = .closing_bracket },
    };

    var offset: tree.Length = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        try tokenizer.prepare();
        const token = tokenizer.read() orelse break;
        try std.testing.expect(index < expected.len);
        const want = expected[index];
        var text = try ctx.model.getValueInRange(tree.lengthsToRange(offset, tree.lengthAdd(offset, token.length)), .LF);
        defer text.deinit();
        try std.testing.expectEqualStrings(want.text, text.items);
        try std.testing.expectEqual(want.kind, token.kind);

        if (want.bracket_key) |key| {
            const id = try ids.get(key);
            try std.testing.expectEqual(id, token.bracket_id);
        } else {
            try std.testing.expectEqual(@as(usize, 0), token.bracket_id);
        }
        var expected_ids: std.ArrayList(usize) = .empty;
        defer expected_ids.deinit(allocator);
        for (want.bracket_keys) |key| try expected_ids.append(allocator, try ids.get(key));
        try std.testing.expectEqual(expected_ids.items.len, token.bracket_ids.count());
        for (expected_ids.items) |id| try std.testing.expect(token.bracket_ids.has(id));
        offset = tree.lengthAdd(offset, token.length);
    }
    try std.testing.expectEqual(expected.len, index);

    // A reused AST subtree can jump across an entire line without producing
    // its tokens. The following match still respects token metadata.
    var seeking = Tokenizer.init(allocator, ctx.model, ctx.languageConfigurationService, &ids, &bracket_map);
    defer seeking.deinit();
    seeking.enableLazy(false);
    seeking.skip(tree.toLength(1, 0));
    try std.testing.expectEqual(@as(usize, 0), seeking.tokens.items.len);
    try seeking.prepare();
    const text_token = seeking.read().?;
    try std.testing.expectEqual(tokenizer_mod.TokenKind.text, text_token.kind);
    try std.testing.expectEqual(tree.toLength(0, 6), text_token.length);
    const closing = seeking.read().?;
    try std.testing.expectEqual(tokenizer_mod.TokenKind.closing_bracket, closing.kind);
    try seeking.prepare();
    try std.testing.expect(seeking.read() == null);
}
