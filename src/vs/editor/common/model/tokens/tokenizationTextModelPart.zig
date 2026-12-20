// Port of `src/vs/editor/common/model/tokens/tokenizationTextModelPart.ts`.
//
// Semantic tokens, language/config events and word helpers are ported; font
// token events are absent because the terminal has one font.
const std = @import("std");
const ArrayList = std.ArrayList;
const TextModel = @import("../textModel.zig").TextModel;
const Position = @import("../../core/position.zig").Position;
const Range = @import("../../core/range.zig").Range;
const StandardTokenType = @import("../../encodedTokenAttributes.zig").StandardTokenType;
const LineTokens = @import("../../tokens/lineTokens.zig").LineTokens;
const SparseMultilineTokens = @import("../../tokens/sparseMultilineTokens.zig").SparseMultilineTokens;
const SparseTokensStore = @import("../../tokens/sparseTokensStore.zig").SparseTokensStore;
const ModelLanguageChangedEvent = @import("../../textModelEvents.zig").ModelLanguageChangedEvent;
const ModelLanguageConfigurationChangedEvent = @import("../../textModelEvents.zig").ModelLanguageConfigurationChangedEvent;
const ModelTokensChangedEvent = @import("../../textModelEvents.zig").ModelTokensChangedEvent;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const TokenizerSyntaxTokenBackend = @import("./tokenizerSyntaxTokenBackend.zig").TokenizerSyntaxTokenBackend;
const AttachedViews = @import("./abstractSyntaxTokenBackend.zig").AttachedViews;
const ModelContentChangedEvent = @import("../../textModelEvents.zig").ModelContentChangedEvent;
const WordAtPosition = @import("../../../../base/common/utils.zig").WordAtPosition;
const wordHelper = @import("../../core/wordHelper.zig");
const LanguageIdCodec = @import("../../languages.zig").LanguageIdCodec;
const NULL_LANGUAGE_ID = @import("../../languages.zig").NULL_LANGUAGE_ID;
const countEOL = @import("../../core/misc/eolCounter.zig").countEOL;
const BackgroundTokenizationState = @import("./abstractSyntaxTokenBackend.zig").BackgroundTokenizationState;
const ILanguageConfigurationService = @import("../../languages/languageConfigurationRegistry.zig").ILanguageConfigurationService;
const ResolvedLanguageConfiguration = @import("../../languages/languageConfigurationRegistry.zig").ResolvedLanguageConfiguration;
const ModelTokensChangedRange = @import("../../textModelEvents.zig").ModelTokensChangedRange;
const LanguageConfigurationServiceChangeEvent = @import("../../languages/languageConfigurationRegistry.zig").LanguageConfigurationServiceChangeEvent;
const LanguageService = @import("../../services/languageService.zig").LanguageService;

pub const TokenizationTextModelPart = struct {
    _semanticTokens: SparseTokensStore,
    _onDidChangeLanguage: Emitter(ModelLanguageChangedEvent),
    _onDidChangeLanguageConfiguration: Emitter(ModelLanguageConfigurationChangedEvent),
    _onDidChangeTokens: Emitter(ModelTokensChangedEvent),
    tokens: TokenizerSyntaxTokenBackend,
    _languageId: []const u8,
    _textModel: *anyopaque,
    _languageService: *LanguageService,
    _languageConfigurationService: ?ILanguageConfigurationService,

    pub fn init(
        textModel_: *TextModel,
        languageId: []const u8,
        languageService: *LanguageService,
        languageConfigurationService: ?ILanguageConfigurationService,
    ) TokenizationTextModelPart {
        const allocator = textModel_.getAllocator();
        const codec = languageService.languageIdCodec;

        return .{
            ._textModel = textModel_,
            ._languageId = languageId,
            ._semanticTokens = SparseTokensStore.init(allocator, codec),
            ._onDidChangeLanguage = Emitter(ModelLanguageChangedEvent).init(allocator),
            ._onDidChangeLanguageConfiguration = Emitter(ModelLanguageConfigurationChangedEvent).init(allocator),
            ._onDidChangeTokens = Emitter(ModelTokensChangedEvent).init(allocator),
            ._languageService = languageService,
            ._languageConfigurationService = languageConfigurationService,
            .tokens = TokenizerSyntaxTokenBackend.init(codec, textModel_, languageId),
        };
    }

    pub fn registerCallbacks(self: *TokenizationTextModelPart, attachedViews: *AttachedViews) void {
        self.tokens.registerCallbacks(attachedViews);
        self.tokens.super.onDidChangeTokens(self, struct {
            fn cb(e: ModelTokensChangedEvent, part: *TokenizationTextModelPart) !void {
                part._emitModelTokensChangedEvent(e);
            }
        }.cb) catch {};
        self.tokens.super.onDidChangeBackgroundTokenizationState(self, struct {
            fn cb(_: void, part: *TokenizationTextModelPart) !void {
                part.textModel().bracketPairs().handleDidChangeBackgroundTokenizationState();
            }
        }.cb) catch {};
    }

    pub fn deinit(self: *TokenizationTextModelPart) void {
        self._semanticTokens.deinit();
        self._onDidChangeLanguage.deinit();
        self._onDidChangeLanguageConfiguration.deinit();
        self._onDidChangeTokens.deinit();
        self.tokens.deinit();
    }

    pub fn textModel(self: *TokenizationTextModelPart) *TextModel {
        return @ptrCast(@alignCast(self._textModel));
    }

    pub fn onDidChangeTokens(self: *TokenizationTextModelPart, f: *const fn (ModelTokensChangedEvent) void) !void {
        try self._onDidChangeTokens.eventVoid(f);
    }

    pub fn listenDidChangeTokens(self: *TokenizationTextModelPart, ctx: anytype, comptime callback: fn (@TypeOf(ctx)) anyerror!void) !@import("../../../../base/common/event.zig").SignalSubscription {
        return self._onDidChangeTokens.listenSignal(ctx, callback);
    }

    pub fn onDidChangeTokensWithContext(self: *TokenizationTextModelPart, ctx: anytype, callback: fn (ModelTokensChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeTokens.event(ctx, callback);
    }

    pub fn onDidChangeLanguage(self: *TokenizationTextModelPart, ctx: anytype, f: fn (ModelLanguageChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeLanguage.event(ctx, f);
    }

    pub fn onDidChangeLanguageConfiguration(self: *TokenizationTextModelPart, ctx: anytype, f: fn (ModelLanguageConfigurationChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeLanguageConfiguration.event(ctx, f);
    }

    pub fn _hasListeners(self: *const TokenizationTextModelPart) bool {
        return self._onDidChangeLanguage.hasListeners() or self._onDidChangeLanguageConfiguration.hasListeners() or self._onDidChangeTokens.hasListeners();
    }

    pub fn handleLanguageConfigurationServiceChange(self: *TokenizationTextModelPart, e: LanguageConfigurationServiceChangeEvent) void {
        if (e.affects(self._languageId)) {
            self._onDidChangeLanguageConfiguration.fire(.{}) catch {};
        }
    }

    pub fn handleDidChangeContent(self: *TokenizationTextModelPart, e: ModelContentChangedEvent) void {
        if (e.isFlush) {
            self._semanticTokens.flush();
        } else if (!e.isEolChange) {
            for (e.changes.items) |c| {
                const res = countEOL(c.text.items);
                self._semanticTokens.acceptEdit(c.range, res.eolCount, res.firstLineLength, res.lastLineLength, if (c.text.len() > 0) c.text.items[0] else 0);
            }
        }
        self.tokens.handleDidChangeContent(e);
    }

    pub fn handleDidChangeAttached(self: *TokenizationTextModelPart) void {
        self.tokens.handleDidChangeAttached();
    }

    pub fn drainBackgroundTokenization(self: *TokenizationTextModelPart) bool {
        return self.tokens.drainBackgroundTokenization();
    }

    pub fn pollBackgroundTokenization(self: *TokenizationTextModelPart) bool {
        return self.tokens.pollBackgroundTokenization();
    }

    pub fn backgroundTokenizationPending(self: *TokenizationTextModelPart) bool {
        return self.tokens.backgroundTokenizationPending();
    }

    pub fn getLineTokens(self: *TokenizationTextModelPart, lineNumber: usize) !LineTokens {
        self.validateLineNumber(lineNumber);
        const syntacticTokens = try self.tokens.getLineTokens(lineNumber);
        return try self._semanticTokens.addSparseTokens(lineNumber, syntacticTokens);
    }

    /// A line with no cached syntax or semantic tokens is represented by a
    /// single default token (model language, Other, balanced brackets).
    pub fn hasDefaultTokens(self: *const TokenizationTextModelPart, lineNumber: usize) bool {
        return self._semanticTokens.isEmpty() and self.tokens.hasDefaultTokens(lineNumber);
    }

    fn _emitModelTokensChangedEvent(self: *TokenizationTextModelPart, e: ModelTokensChangedEvent) void {
        if (!self.textModel()._isDisposing()) {
            self.textModel().bracketPairs().handleDidChangeTokens(e);
            self._onDidChangeTokens.fire(e) catch {};
        }
    }

    fn validateLineNumber(self: *TokenizationTextModelPart, lineNumber: usize) void {
        if (lineNumber < 1 or lineNumber > self.textModel().getLineCount()) {
            unreachable;
        }
    }

    pub fn getHasTokens(self: *TokenizationTextModelPart) bool {
        return self.tokens.getHasTokens();
    }

    pub fn resetTokenization(self: *TokenizationTextModelPart) void {
        self.tokens.todo_resetTokenization(true);
    }

    pub fn getBackgroundTokenizationState(self: *TokenizationTextModelPart) BackgroundTokenizationState {
        return self.tokens.super.getBackgroundTokenizationState();
    }

    /// Upstream `onDidChangeBackgroundTokenizationState`: fired once the
    /// background tokenizer has processed every line.
    pub fn onDidChangeBackgroundTokenizationStateWithContext(self: *TokenizationTextModelPart, ctx: anytype, callback: fn (void, @TypeOf(ctx)) anyerror!void) !void {
        try self.tokens.super.onDidChangeBackgroundTokenizationState(ctx, callback);
    }

    pub fn forceTokenization(self: *TokenizationTextModelPart, lineNumber: usize) void {
        self.validateLineNumber(lineNumber);
        self.tokens.forceTokenization(lineNumber);
    }

    /// The first line with an unknown tokenization state, if any.
    pub fn firstInvalidTokenLine(self: *TokenizationTextModelPart) ?usize {
        return self.tokens.firstInvalidTokenLine();
    }

    /// Tokenizes exactly the requested line range using a guessed start state,
    /// so the synchronous cost is bounded by the viewport instead of the
    /// distance from the last valid state.
    pub fn forceTokenizeRange(self: *TokenizationTextModelPart, startLineNumber: usize, endLineNumber: usize) void {
        self.validateLineNumber(startLineNumber);
        self.validateLineNumber(endLineNumber);
        self.tokens.forceTokenizeRange(startLineNumber, endLineNumber);
    }

    pub fn refreshRange(self: *TokenizationTextModelPart, startLineNumber: usize, endLineNumber: usize) void {
        self.tokens.refreshRange(startLineNumber, endLineNumber);
    }

    /// Re-tokenizes the range regardless of the state store's validity flags.
    pub fn forceRefreshRange(self: *TokenizationTextModelPart, startLineNumber: usize, endLineNumber: usize) void {
        self.tokens.forceRefreshRange(startLineNumber, endLineNumber);
    }

    pub fn hasAccurateTokensForLine(self: *TokenizationTextModelPart, lineNumber: usize) bool {
        self.validateLineNumber(lineNumber);
        return self.tokens.hasAccurateTokensForLine(lineNumber);
    }

    pub fn isCheapToTokenize(self: *TokenizationTextModelPart, lineNumber: usize) bool {
        self.validateLineNumber(lineNumber);
        return self.tokens.isCheapToTokenize(lineNumber);
    }

    pub fn tokenizeIfCheap(self: *TokenizationTextModelPart, lineNumber: usize) void {
        self.validateLineNumber(lineNumber);
        if (self.tokens.isCheapToTokenize(lineNumber)) self.tokens.forceTokenization(lineNumber);
    }

    pub fn getTokenTypeIfInsertingCharacter(self: *TokenizationTextModelPart, lineNumber: usize, column: usize, character: []const u8) !StandardTokenType {
        return try self.tokens.getTokenTypeIfInsertingCharacter(lineNumber, column, character);
    }

    pub fn tokenizeLinesAt(self: *TokenizationTextModelPart, lineNumber: usize, lines: []const []const u8) !?ArrayList(LineTokens) {
        return try self.tokens.tokenizeLinesAt(lineNumber, lines);
    }

    // #region Semantic Tokens

    pub fn setSemanticTokens(self: *TokenizationTextModelPart, tokens_: ?[]SparseMultilineTokens, isComplete: bool) !void {
        try self._semanticTokens.set(tokens_, isComplete, self.textModel().interface());
        var ranges = [_]ModelTokensChangedRange{.{ .fromLineNumber = 1, .toLineNumber = self.textModel().getLineCount() }};
        self._emitModelTokensChangedEvent(.{ .semanticTokensApplied = tokens_ != null, .ranges = &ranges });
    }

    pub fn hasCompleteSemanticTokens(self: *TokenizationTextModelPart) bool {
        return self._semanticTokens.isComplete();
    }

    pub fn hasSomeSemanticTokens(self: *TokenizationTextModelPart) bool {
        return !self._semanticTokens.isEmpty();
    }

    pub fn setPartialSemanticTokens(self: *TokenizationTextModelPart, range: Range, tokens: []SparseMultilineTokens) !void {
        if (self.hasCompleteSemanticTokens()) {
            // The full response won the race. This call owns the discarded
            // pieces just as the store owns them when it accepts the update.
            for (tokens) |*piece| piece.deinit();
            return;
        }
        const changedRange = self.textModel().validateRange(try self._semanticTokens.setPartial(range, tokens));
        var ranges = [_]ModelTokensChangedRange{.{ .fromLineNumber = changedRange.startLineNumber, .toLineNumber = changedRange.endLineNumber }};
        self._emitModelTokensChangedEvent(.{ .semanticTokensApplied = true, .ranges = &ranges });
    }

    // #endregion

    pub fn getWordAtPosition(self: *TokenizationTextModelPart, _position: Position) ?WordAtPosition {
        const position = self.textModel().validatePosition(_position);
        var lineTokens = self.getLineTokens(position.lineNumber) catch return null;
        defer lineTokens.deinit();
        if (lineTokens.getCount() == 0) return null;
        const lineContent = lineTokens.getLineContent();
        const tokenIndex = lineTokens.findTokenIndexAtOffset(position.column - 1);

        const wordDefinition = self.getWordDefinition(lineTokens.getLanguageId(tokenIndex));

        const rightBoundaries = findLanguageBoundaries(&lineTokens, tokenIndex);
        if (wordHelper.getWordAtText(self.textModel().clockIo(), position.column, wordDefinition, lineContent[rightBoundaries[0]..rightBoundaries[1]], rightBoundaries[0])) |match| {
            if (match.startColumn <= _position.column and _position.column <= match.endColumn) {
                return makeOwnedWord(self.textModel().getAllocator(), match);
            }
        }

        if (tokenIndex > 0 and rightBoundaries[0] == position.column - 1) {
            const leftBoundaries = findLanguageBoundaries(&lineTokens, tokenIndex - 1);
            const leftWordDefinition = self.getWordDefinition(lineTokens.getLanguageId(tokenIndex - 1));
            if (wordHelper.getWordAtText(self.textModel().clockIo(), position.column, leftWordDefinition, lineContent[leftBoundaries[0]..leftBoundaries[1]], leftBoundaries[0])) |match| {
                if (match.startColumn <= _position.column and _position.column <= match.endColumn) {
                    return makeOwnedWord(self.textModel().getAllocator(), match);
                }
            }
        }

        return null;
    }

    fn getWordDefinition(self: *TokenizationTextModelPart, languageId: []const u8) ?@import("regexp").RegExp {
        if (self._languageConfigurationService) |service| {
            var config = service.getLanguageConfiguration(languageId);
            return config.getWordDefinition();
        }
        // The TUI's models are constructed without a separate language
        // configuration service; the language service owns the registered
        // configurations, so use the language's word pattern when it has one.
        if (self._languageService.getLanguageConfiguration(languageId)) |config| {
            if (config.wordPattern) |pattern| return pattern;
        }
        return null;
    }

    fn makeOwnedWord(allocator: std.mem.Allocator, match: wordHelper.IWordAtPosition) ?WordAtPosition {
        var word: std.ArrayList(u8) = .empty;
        word.appendSlice(allocator, match.word) catch {
            word.deinit(allocator);
            return null;
        };
        return .{ .allocator = allocator, .word = word, .startColumn = match.startColumn, .endColumn = match.endColumn };
    }

    fn findLanguageBoundaries(lineTokens: *const LineTokens, tokenIndex: usize) [2]usize {
        const languageId = lineTokens.getMetadata(tokenIndex).languageId;
        var startOffset: usize = 0;
        var i = tokenIndex + 1;
        while (i > 0) {
            i -= 1;
            if (lineTokens.getMetadata(i).languageId != languageId) break;
            startOffset = lineTokens.getStartOffset(i);
        }

        var endOffset = lineTokens.getLineContent().len;
        i = tokenIndex;
        const count = lineTokens.getCount();
        while (i < count and lineTokens.getMetadata(i).languageId == languageId) : (i += 1) {
            endOffset = lineTokens.getEndOffset(i);
        }
        return .{ startOffset, endOffset };
    }

    pub fn getWordUntilPosition(self: *TokenizationTextModelPart, position: Position) WordAtPosition {
        const allocator = self.textModel().getAllocator();
        if (self.getWordAtPosition(position)) |wordAtPosition| {
            var word = wordAtPosition;
            defer word.deinit();
            const len = @min(word.word.items.len, position.column - word.startColumn);
            var result: std.ArrayList(u8) = .empty;
            result.appendSlice(allocator, word.word.items[0..len]) catch {};
            return .{ .allocator = allocator, .word = result, .startColumn = word.startColumn, .endColumn = position.column };
        }
        return .{
            .allocator = allocator,
            .word = .empty,
            .startColumn = position.column,
            .endColumn = position.column,
        };
    }

    pub fn getLanguageId(self: *TokenizationTextModelPart) []const u8 {
        return self._languageId;
    }

    pub fn getLanguageIdAtPosition(self: *TokenizationTextModelPart, lineNumber: usize, column: usize) []const u8 {
        const position = self.textModel().validatePosition(Position.init(lineNumber, column));
        const language_id = self.tokens.getLanguageIdAtOffset(position.lineNumber, position.column - 1);
        // Tokenizers may leave the base language unset on plain tokens. Fall
        // back to the model language so callers such as comment commands still
        // resolve the right configuration.
        if (language_id.len == 0 or std.mem.eql(u8, language_id, NULL_LANGUAGE_ID)) {
            return self._languageId;
        }
        return language_id;
    }

    pub fn setLanguageId(self: *TokenizationTextModelPart, languageId: []const u8, source: []const u8) void {
        if (std.mem.eql(u8, self._languageId, languageId)) return;

        const e: ModelLanguageChangedEvent = .{
            .oldLanguage = self._languageId,
            .newLanguage = languageId,
            .source = source,
        };

        self._languageId = languageId;
        self.tokens.setLanguageId(languageId);
        self.tokens.todo_resetTokenization(true);
        self._onDidChangeLanguage.fire(e) catch {};
        self._onDidChangeLanguageConfiguration.fire(.{}) catch {};
    }
};
