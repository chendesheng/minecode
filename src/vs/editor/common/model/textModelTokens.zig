// Port of `src/vs/editor/common/model/textModelTokens.ts`.
//
// End states live in a long-lived arena; token arrays use a per-line scratch
// arena. The TUI drives background tokenization with `poll` instead of the
// upstream scheduler; the state/accuracy rules stay upstream-shaped.
const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Pair = @import("../../../base/common/utils.zig").Pair;
const pair = @import("../../../base/common/utils.zig").pair;
const RangePriorityQueue = @import("../core/ranges/rangePriorityQueue.zig");
const OffsetRange = @import("../core/ranges/offsetRange.zig").OffsetRange;
const countEOL = @import("../core/misc/eolCounter.zig").countEOL;
const LineRange = @import("../core/ranges/lineRange.zig").LineRange;
const ModelContentChange = @import("../model.zig").ModelContentChange;
const FixedArray = @import("./fixedArray.zig").FixedArray;
const LineTokens = @import("../tokens/lineTokens.zig").LineTokens;
const TokenPacked = @import("../tokens/lineTokens.zig").TokenPacked;
const TextModel = @import("./textModel.zig").TextModel;
const Position = @import("../core/position.zig").Position;
const ContiguousMultilineTokensBuilder = @import("../tokens/contiguousMultilineTokensBuilder.zig").ContiguousMultilineTokensBuilder;
const ITokenizationSupport = @import("../languages.zig").ITokenizationSupport;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const IState = @import("../languages.zig").IState;
const EncodedTokenizationResult = @import("../languages.zig").EncodedTokenizationResult;
const StandardTokenType = @import("../encodedTokenAttributes.zig").StandardTokenType;
const TokenMetadata = @import("../encodedTokenAttributes.zig").TokenMetadata;
const nullTokenizeEncoded = @import("../languages/nullTokenize.zig").nullTokenizeEncoded;
const StopWatch = @import("../../../base/common/stopwatch.zig").StopWatch;
const IBackgroundTokenizationStore = @import("../languages.zig").IBackgroundTokenizationStore;

const CHEAP_TOKENIZATION_LENGTH_LIMIT = 2048;

pub const TokenizerWithStateStore = struct {
    const Self = @This();

    initialState: IState,
    store: TrackingTokenizationStateStore,
    /// Long-lived states (and only states) live here for the tokenizer's life.
    arena: *std.heap.ArenaAllocator,
    /// Per-tokenization scratch space for token arrays; reset after every line.
    scratch: *std.heap.ArenaAllocator,
    allocator: Allocator,

    pub fn init(allocator: Allocator, lineCount: usize, tokenizationSupport: ITokenizationSupport) !Self {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        const scratch = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(scratch);
        scratch.* = std.heap.ArenaAllocator.init(allocator);
        errdefer scratch.deinit();

        const initial_state = try tokenizationSupport.getInitialState(arena.allocator());
        return Self{
            .initialState = initial_state,
            .store = try TrackingTokenizationStateStore.init(allocator, lineCount),
            .arena = arena,
            .scratch = scratch,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.store.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.scratch.deinit();
        self.allocator.destroy(self.scratch);
    }

    pub fn stateAllocator(self: *Self) Allocator {
        return self.arena.allocator();
    }

    pub fn scratchAllocator(self: *Self) Allocator {
        return self.scratch.allocator();
    }

    pub fn resetScratch(self: *Self) void {
        _ = self.scratch.reset(.retain_capacity);
    }

    pub fn getStartState(self: *Self, lineNumber: usize) ?IState {
        return self.store.getStartState(lineNumber, self.initialState);
    }

    pub fn getFirstInvalidLine(self: *Self) !?Pair(usize, IState) {
        return self.store.getFirstInvalidLine(self.initialState);
    }
};

pub const TokenizerWithStateStoreAndTextModel = struct {
    const Self = @This();

    super: TokenizerWithStateStore,
    lineCount: usize,
    tokenizationSupport: ITokenizationSupport,
    _textModel: *anyopaque,
    _languageIdCodec: *LanguageIdCodec,

    pub fn init(lineCount: usize, tokenizationSupport: ITokenizationSupport, textModel_: *TextModel, languageIdCodec: *LanguageIdCodec) !Self {
        return Self{
            .super = try TokenizerWithStateStore.init(textModel_.getAllocator(), lineCount, tokenizationSupport),
            .lineCount = lineCount,
            .tokenizationSupport = tokenizationSupport,
            ._textModel = textModel_,
            ._languageIdCodec = languageIdCodec,
        };
    }

    pub fn deinit(self: *Self) void {
        self.super.deinit();
    }

    pub fn getStartState(self: *Self, lineNumber: usize) ?IState {
        return self.super.getStartState(lineNumber);
    }

    pub fn getFirstInvalidLine(self: *Self) !?Pair(usize, IState) {
        return self.super.getFirstInvalidLine();
    }

    pub fn getStore(self: *Self) *TrackingTokenizationStateStore {
        return &self.super.store;
    }

    pub fn getInitialState(self: *Self) IState {
        return self.super.initialState;
    }

    fn textModel(self: *Self) *TextModel {
        return @ptrCast(@alignCast(self._textModel));
    }

    pub fn forceTokenizeRange(self: *Self, builder: *ContiguousMultilineTokensBuilder, startLineNumber: usize, endLineNumber: usize) !struct { heuristicTokens: bool } {
        const line_count = self.textModel().getLineCount();
        const start = @max(@as(usize, 1), @min(startLineNumber, line_count));
        const end = @min(endLineNumber, line_count);
        if (start > end) return .{ .heuristicTokens = false };
        // A start state is only trustworthy when no earlier end state is
        // invalid. Otherwise the heuristic guessed it, and recording the
        // downstream states would mark guessed tokens as accurate.
        const first_invalid = self.getStore().getFirstInvalidEndStateLineNumberOrMax();
        const can_record_states = start <= first_invalid and self.getStartState(start) != null;
        const languageId = self.textModel().getLanguageId();

        if (can_record_states) {
            var state = self.getStartState(start).?;
            const allocator = self.super.stateAllocator();
            var lineNumber = start;
            while (lineNumber <= end) : (lineNumber += 1) {
                const text = try self.textModel().getLineContent(lineNumber);
                defer text.deinit();
                self.super.resetScratch();
                const prev_end_state = self.getStore()._tokenizationStateStore.getEndState(lineNumber);
                const r = try safeTokenizeIncremental(self.textModel().clockIo(), self.super.scratchAllocator(), allocator, self._languageIdCodec, languageId, self.tokenizationSupport, text.items, true, state, prev_end_state);
                try builder.add(lineNumber, r.tokens);
                _ = try self.getStore().setEndState(lineNumber, r.endState);
                state = r.endState;
            }
            return .{ .heuristicTokens = false };
        }

        // Guessed states are discarded at the end of the range; keep them in a
        // local arena so viewport jumps never grow the document state arena.
        var temp_state_arena = std.heap.ArenaAllocator.init(self.super.allocator);
        defer temp_state_arena.deinit();
        const temp_allocator = temp_state_arena.allocator();
        var state = self.getStartState(start) orelse try self.guessStartStateWithAllocator(start, temp_allocator);

        var lineNumber = start;
        while (lineNumber <= end) : (lineNumber += 1) {
            const text = try self.textModel().getLineContent(lineNumber);
            defer text.deinit();
            self.super.resetScratch();
            const r = try safeTokenize(self.textModel().clockIo(), self.super.scratchAllocator(), temp_allocator, self._languageIdCodec, languageId, self.tokenizationSupport, text.items, true, state);
            try builder.add(lineNumber, r.tokens);
            state = r.endState;
        }
        return .{ .heuristicTokens = true };
    }

    fn tokenizeLine(self: *Self, builder: *ContiguousMultilineTokensBuilder, lineNumber: usize, startState: IState) !void {
        const languageId = self.textModel().getLanguageId();
        const allocator = self.super.stateAllocator();
        const text = try self.textModel().getLineContent(lineNumber);
        defer text.deinit();

        self.super.resetScratch();
        const prev_end_state = self.getStore()._tokenizationStateStore.getEndState(lineNumber);
        const r = try safeTokenizeIncremental(self.textModel().clockIo(), self.super.scratchAllocator(), allocator, self._languageIdCodec, languageId, self.tokenizationSupport, text.items, true, startState, prev_end_state);
        try builder.add(lineNumber, r.tokens);
        _ = try self.getStore().setEndState(lineNumber, r.endState);
    }

    pub fn updateTokensUntilLine(self: *Self, builder: *ContiguousMultilineTokensBuilder, lineNumber: usize) !void {
        while (true) {
            const lineToTokenize = try self.getFirstInvalidLine() orelse break;
            if (lineToTokenize.first > lineNumber) break;
            try self.tokenizeLine(builder, lineToTokenize.first, lineToTokenize.second);
        }
    }

    /// Assumes the tokenization state is up to date.
    pub fn getTokenTypeIfInsertingCharacter(self: *Self, position: Position, character: []const u8) !StandardTokenType {
        const lineStartState = self.getStartState(position.lineNumber) orelse return StandardTokenType.Other;

        const languageId = self.textModel().getLanguageId();
        const lineContent = try self.textModel().getLineContent(position.lineNumber);
        defer lineContent.deinit();

        self.super.resetScratch();
        const scratch = self.super.scratchAllocator();
        var text = try std.ArrayList(u8).initCapacity(scratch, lineContent.items.len + character.len);
        text.appendSliceAssumeCapacity(lineContent.items[0 .. position.column - 1]);
        text.appendSliceAssumeCapacity(character);
        text.appendSliceAssumeCapacity(lineContent.items[position.column - 1 ..]);

        // The speculative end state and tokens are discarded immediately; keep
        // them in the scratch arena so auto-closing queries never hit the main
        // heap or grow the document state arena.
        const r = try safeTokenize(self.textModel().clockIo(), scratch, scratch, self._languageIdCodec, languageId, self.tokenizationSupport, text.items, true, lineStartState);
        if (r.tokens.len == 0) return StandardTokenType.Other;
        const tokenIndex = LineTokens.findIndexInTokensArray(r.tokens, position.column - 1);
        return r.tokens[tokenIndex].metadata.tokenType;
    }

    /// Assumes the tokenization state is up to date.
    pub fn tokenizeLinesAt(self: *Self, lineNumber: usize, lines: []const []const u8) !?ArrayList(LineTokens) {
        const lineStartState = self.getStartState(lineNumber) orelse return null;

        const allocator = self.textModel().getAllocator();
        const languageId = self.textModel().getLanguageId();
        var result: ArrayList(LineTokens) = .empty;
        errdefer {
            for (result.items) |*lineTokens| lineTokens.deinit();
            result.deinit(allocator);
        }

        // Transient states carried across `lines` are discarded on return.
        var temp_state_arena = std.heap.ArenaAllocator.init(self.super.allocator);
        defer temp_state_arena.deinit();
        const temp_allocator = temp_state_arena.allocator();

        var state = lineStartState;
        for (lines) |line| {
            self.super.resetScratch();
            const r = try safeTokenize(self.textModel().clockIo(), self.super.scratchAllocator(), temp_allocator, self._languageIdCodec, languageId, self.tokenizationSupport, line, true, state);
            var tokens = try std.ArrayList(TokenPacked).initCapacity(allocator, r.tokens.len);
            errdefer tokens.deinit(allocator);
            tokens.appendSliceAssumeCapacity(r.tokens);
            var text = try std.ArrayList(u8).initCapacity(allocator, line.len);
            errdefer text.deinit(allocator);
            text.appendSliceAssumeCapacity(line);
            try result.append(allocator, LineTokens.init(allocator, tokens, text, self._languageIdCodec));
            state = r.endState;
        }

        return result;
    }

    pub fn hasAccurateTokensForLine(self: *Self, lineNumber: usize) bool {
        return lineNumber < self.getStore().getFirstInvalidEndStateLineNumberOrMax();
    }

    pub fn isCheapToTokenize(self: *Self, lineNumber: usize) bool {
        const firstInvalidLineNumber = self.getStore().getFirstInvalidEndStateLineNumberOrMax();
        if (lineNumber < firstInvalidLineNumber) return true;
        if (lineNumber == firstInvalidLineNumber and self.textModel().getLineLength(lineNumber) < CHEAP_TOKENIZATION_LENGTH_LIMIT) return true;
        return false;
    }

    pub fn tokenizeHeuristically(self: *Self, builder: *ContiguousMultilineTokensBuilder, startLineNumber: usize, endLineNumber: usize) !struct { heuristicTokens: bool } {
        if (endLineNumber <= self.getStore().getFirstInvalidEndStateLineNumberOrMax()) {
            return .{ .heuristicTokens = false };
        }

        if (startLineNumber <= self.getStore().getFirstInvalidEndStateLineNumberOrMax()) {
            try self.updateTokensUntilLine(builder, endLineNumber);
            return .{ .heuristicTokens = false };
        }

        // Heuristic states are never stored in `self.super.store`; keep them
        // in a local arena so scrolling never grows the document state arena.
        var temp_state_arena = std.heap.ArenaAllocator.init(self.super.allocator);
        defer temp_state_arena.deinit();
        const temp_allocator = temp_state_arena.allocator();

        var state = try self.guessStartStateWithAllocator(startLineNumber, temp_allocator);
        const languageId = self.textModel().getLanguageId();

        var lineNumber = startLineNumber;
        while (lineNumber <= endLineNumber) : (lineNumber += 1) {
            const text = try self.textModel().getLineContent(lineNumber);
            defer text.deinit();
            self.super.resetScratch();
            const r = try safeTokenize(self.textModel().clockIo(), self.super.scratchAllocator(), temp_allocator, self._languageIdCodec, languageId, self.tokenizationSupport, text.items, true, state);
            try builder.add(lineNumber, r.tokens);
            state = r.endState;
        }

        return .{ .heuristicTokens = true };
    }

    fn guessStartStateWithAllocator(self: *Self, lineNumber: usize, state_allocator: Allocator) !IState {
        const res = try findLikelyRelevantLines(self.textModel(), lineNumber, &self.super);
        var likelyRelevantLines = res.likelyRelevantLines;
        defer {
            for (likelyRelevantLines.items) |line| line.deinit();
            likelyRelevantLines.deinit(self.textModel().getAllocator());
        }
        const initialState = res.initialState;

        const languageId = self.textModel().getLanguageId();
        var state = initialState orelse (self.tokenizationSupport.getInitialState(state_allocator) catch return error.StartStateMustBeDefined);
        for (likelyRelevantLines.items) |line| {
            self.super.resetScratch();
            const r = try safeTokenize(self.textModel().clockIo(), self.super.scratchAllocator(), state_allocator, self._languageIdCodec, languageId, self.tokenizationSupport, line.items, false, state);
            state = r.endState;
        }
        return state;
    }
};

const String = @import("../../../base/common/strings.zig").String;

pub fn findLikelyRelevantLines(model: *TextModel, lineNumber: usize, _store: ?*TokenizerWithStateStore) !struct { likelyRelevantLines: ArrayList(String), initialState: ?IState } {
    var nonWhitespaceColumn = try model.getLineFirstNonWhitespaceColumn(lineNumber);
    var likelyRelevantLines: ArrayList(String) = .empty;
    errdefer {
        for (likelyRelevantLines.items) |line| line.deinit();
        likelyRelevantLines.deinit(model.getAllocator());
    }
    var initialState: ?IState = null;
    var i = lineNumber - 1;
    while (nonWhitespaceColumn > 1 and i >= 1) : (i -= 1) {
        const newNonWhitespaceIndex = try model.getLineFirstNonWhitespaceColumn(i);
        if (newNonWhitespaceIndex == 0) continue;
        if (newNonWhitespaceIndex < nonWhitespaceColumn) {
            try likelyRelevantLines.append(model.getAllocator(), try model.getLineContent(i));
            nonWhitespaceColumn = newNonWhitespaceIndex;
            initialState = if (_store) |store| store.getStartState(i) else null;
            if (initialState != null) break;
        }
    }

    std.mem.reverse(String, likelyRelevantLines.items);
    return .{ .likelyRelevantLines = likelyRelevantLines, .initialState = initialState };
}

pub const TrackingTokenizationStateStore = struct {
    const Self = @This();

    _tokenizationStateStore: TokenizationStateStore,
    _invalidEndStatesLineNumbers: RangePriorityQueue,
    _lineCount: usize,

    pub fn init(allocator: Allocator, lineCount: usize) !Self {
        var queue = RangePriorityQueue.init(allocator);
        errdefer queue.deinit();
        try queue.addRange(OffsetRange.init(1, lineCount + 1));
        return .{
            ._tokenizationStateStore = TokenizationStateStore.init(allocator),
            ._invalidEndStatesLineNumbers = queue,
            ._lineCount = lineCount,
        };
    }

    pub fn deinit(self: *Self) void {
        self._tokenizationStateStore.deinit();
        self._invalidEndStatesLineNumbers.deinit();
    }

    pub fn getEndState(self: *Self, lineNumber: usize) ?IState {
        return self._tokenizationStateStore.getEndState(lineNumber);
    }

    pub fn setEndState(self: *Self, lineNumber: usize, state: IState) !bool {
        try self._invalidEndStatesLineNumbers.delete(lineNumber);
        const changed = try self._tokenizationStateStore.setEndState(lineNumber, state);
        if (changed and lineNumber < self._lineCount) {
            try self._invalidEndStatesLineNumbers.addRange(OffsetRange.init(lineNumber + 1, lineNumber + 2));
        }
        return changed;
    }

    pub fn acceptChange(self: *Self, range: LineRange, newLineCount: usize) !void {
        self._lineCount = self._lineCount + newLineCount - range.length();
        try self._tokenizationStateStore.acceptChange(range, newLineCount);
        try self._invalidEndStatesLineNumbers.addRangeAndResize(OffsetRange.init(range.startLineNumber, range.endLineNumberExclusive), newLineCount);
    }

    pub fn acceptChanges(self: *Self, changes: []ModelContentChange) !void {
        for (changes) |c| {
            const result = countEOL(c.text.items);
            try self.acceptChange(LineRange.init(c.range.startLineNumber, c.range.endLineNumber + 1), result.eolCount + 1);
        }
    }

    pub fn invalidateEndStateRange(self: *Self, range: LineRange) !void {
        try self._invalidEndStatesLineNumbers.addRange(OffsetRange.init(range.startLineNumber, range.endLineNumberExclusive));
    }

    pub fn getFirstInvalidEndStateLineNumber(self: *Self) ?usize {
        return self._invalidEndStatesLineNumbers.min();
    }

    pub fn getFirstInvalidEndStateLineNumberOrMax(self: *Self) usize {
        return self.getFirstInvalidEndStateLineNumber() orelse std.math.maxInt(usize);
    }

    pub fn allStatesValid(self: *Self) bool {
        return self._invalidEndStatesLineNumbers.min() == null;
    }

    pub fn getStartState(self: *Self, lineNumber: usize, initialState: IState) ?IState {
        if (lineNumber == 1) return initialState;
        return self.getEndState(lineNumber - 1);
    }

    pub fn getFirstInvalidLine(self: *Self, initialState: IState) !?Pair(usize, IState) {
        if (self.getFirstInvalidEndStateLineNumber()) |lineNumber| {
            const startState = self.getStartState(lineNumber, initialState) orelse return error.StartStateMustBeDefined;
            return pair(lineNumber, startState);
        }
        return null;
    }
};

pub const TokenizationStateStore = struct {
    const Self = @This();
    _lineEndStates: FixedArray(?IState),

    pub fn init(allocator: Allocator) Self {
        return .{ ._lineEndStates = FixedArray(?IState).init(allocator, null) };
    }

    pub fn deinit(self: *Self) void {
        self._lineEndStates.deinit();
    }

    pub fn getEndState(self: *Self, lineNumber: usize) ?IState {
        return self._lineEndStates.get(lineNumber);
    }

    pub fn setEndState(self: *Self, lineNumber: usize, state: IState) !bool {
        if (self._lineEndStates.get(lineNumber)) |oldState| {
            if (oldState.equals(state)) return false;
        }
        try self._lineEndStates.set(lineNumber, state);
        return true;
    }

    pub fn acceptChange(self: *Self, range: LineRange, newLineCount: usize) !void {
        var len = range.length();
        var new_line_count = newLineCount;
        if (new_line_count > 0 and len > 0) {
            len -= 1;
            new_line_count -= 1;
        }
        try self._lineEndStates.replace(range.startLineNumber, len, new_line_count);
    }

    pub fn acceptChanges(self: *Self, changes: []ModelContentChange) !void {
        for (changes) |c| {
            const result = countEOL(c.text.items);
            try self.acceptChange(LineRange.init(c.range.startLineNumber, c.range.endLineNumber + 1), result.eolCount + 1);
        }
    }
};

/// Tokenize one line. Token arrays are allocated in the caller-owned scratch
/// arena and copied by the caller before the next reset; the end state is
/// cloned into the long-lived state arena so it survives the reset.
fn safeTokenize(io: std.Io, scratch: Allocator, state_allocator: Allocator, languageIdCodec: *LanguageIdCodec, languageId: []const u8, tokenizationSupport: ITokenizationSupport, text: []const u8, hasEOL: bool, state: IState) !EncodedTokenizationResult {
    return safeTokenizeIncremental(io, scratch, state_allocator, languageIdCodec, languageId, tokenizationSupport, text, hasEOL, state, null);
}

fn safeTokenizeIncremental(io: std.Io, scratch: Allocator, state_allocator: Allocator, languageIdCodec: *LanguageIdCodec, languageId: []const u8, tokenizationSupport: ITokenizationSupport, text: []const u8, hasEOL: bool, state: IState, prev_end_state: ?IState) !EncodedTokenizationResult {
    var r: ?EncodedTokenizationResult = tokenizationSupport.tokenizeEncodedIncremental(io, scratch, state_allocator, text, hasEOL, state, prev_end_state) catch null;
    if (r == null) {
        r = try nullTokenizeEncoded(scratch, @fromBackingInt(@intCast(try languageIdCodec.encodeLanguageId(languageId))), state);
    }
    LineTokens.convertToEndOffset(r.?.tokens, text.len);
    if (prev_end_state) |existing| {
        if (existing.equals(r.?.endState)) {
            r.?.endState = existing;
            return r.?;
        }
    }
    r.?.endState = try r.?.endState.clone(state_allocator);
    return r.?;
}

pub const DefaultBackgroundTokenizer = struct {
    _isDisposed: bool = false,
    idle_task: @import("../../../base/common/windowDispatch.zig").Task = .{},
    /// Set by content/attach/visible-range changes; cleared when the store has
    /// no invalid lines left. A model-owned task advances the idle callback.
    _hasPendingWork: bool = false,
    tokenizerWithStateStore: *TokenizerWithStateStoreAndTextModel,
    backgroundTokenStore: IBackgroundTokenizationStore,

    const BackgroundSelf = @This();

    pub fn init(tokenizerWithStateStore: *TokenizerWithStateStoreAndTextModel, backgroundTokenStore: IBackgroundTokenizationStore) BackgroundSelf {
        return .{ .tokenizerWithStateStore = tokenizerWithStateStore, .backgroundTokenStore = backgroundTokenStore };
    }

    pub fn dispose(self: *BackgroundSelf) void {
        self.idle_task.schedule(null);
        self._isDisposed = true;
    }

    pub fn attachWindow(self: *BackgroundSelf, window: *@import("../../../base/common/windowDispatch.zig").Queue) void {
        if (self.idle_task.queue == window) return;
        self.idle_task.schedule(null);
        self.idle_task = .{ .queue = window, .context = self, .run = backgroundTokenizeWithDeadline };
        self.handleChanges();
    }

    fn backgroundTokenizeWithDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *BackgroundSelf = @ptrCast(@alignCast(context));
        const changed = self.poll();
        if (self.isPending()) self.idle_task.schedule(now + 1);
        return changed;
    }

    pub fn handleChanges(self: *BackgroundSelf) void {
        if (self._isDisposed or !self.tokenizerWithStateStore.textModel().isAttachedToEditor()) return;
        if (!self._hasLinesToTokenize()) {
            self.checkFinished();
            return;
        }
        self._hasPendingWork = true;
        if (self.idle_task.at == null) self.idle_task.schedule(@import("../../../base/common/timeCompat.zig").milliTimestamp(self.tokenizerWithStateStore.textModel().clockIo()));
    }

    /// Advances the background pass for at most ~1 ms, like upstream's idle
    /// callback. Returns true when tokens changed and a repaint is needed.
    pub fn poll(self: *BackgroundSelf) bool {
        if (self._isDisposed) {
            self._hasPendingWork = false;
            return false;
        }
        if (!self._hasPendingWork) return false;
        if (!self.tokenizerWithStateStore.textModel().isAttachedToEditor() or !self._hasLinesToTokenize()) {
            self._hasPendingWork = false;
            self.checkFinished();
            return false;
        }
        self._backgroundTokenizeForAtLeast1ms();
        if (!self._hasLinesToTokenize()) self._hasPendingWork = false;
        self.checkFinished();
        return true;
    }

    pub fn isPending(self: *BackgroundSelf) bool {
        return self._hasPendingWork and !self._isDisposed and
            self.tokenizerWithStateStore.textModel().isAttachedToEditor() and
            self._hasLinesToTokenize();
    }

    fn _backgroundTokenizeForAtLeast1ms(self: *BackgroundSelf) void {
        const lineCount = self.tokenizerWithStateStore.textModel().getLineCount();
        var builder = ContiguousMultilineTokensBuilder.init(self.tokenizerWithStateStore.textModel().getAllocator());
        defer builder.deinit();
        const sw = StopWatch.init(self.tokenizerWithStateStore.textModel().clockIo());

        while (true) {
            if (sw.elapsed() > 1) break;
            const tokenizedLineNumber = self._tokenizeOneInvalidLine(&builder) catch break;
            if (tokenizedLineNumber >= lineCount) break;
            if (!self._hasLinesToTokenize()) break;
        }

        self.backgroundTokenStore.setTokens(self.backgroundTokenStore.context, builder.finalize());
        self.checkFinished();
    }

    fn _hasLinesToTokenize(self: *BackgroundSelf) bool {
        return !self.tokenizerWithStateStore.getStore().allStatesValid();
    }

    fn _tokenizeOneInvalidLine(self: *BackgroundSelf, builder: *ContiguousMultilineTokensBuilder) !usize {
        const firstInvalidLine = try self.tokenizerWithStateStore.getFirstInvalidLine();
        if (firstInvalidLine == null) {
            return self.tokenizerWithStateStore.textModel().getLineCount() + 1;
        }
        try self.tokenizerWithStateStore.tokenizeLine(builder, firstInvalidLine.?.first, firstInvalidLine.?.second);
        return firstInvalidLine.?.first;
    }

    pub fn checkFinished(self: *BackgroundSelf) void {
        if (self._isDisposed) return;
        if (self.tokenizerWithStateStore.getStore().allStatesValid()) {
            self.backgroundTokenStore.backgroundTokenizationFinished(self.backgroundTokenStore.context);
        }
    }

    pub fn requestTokens(self: *BackgroundSelf, startLineNumber: usize, endLineNumberExclusive: usize) void {
        self.tokenizerWithStateStore.getStore().invalidateEndStateRange(LineRange.init(startLineNumber, endLineNumberExclusive)) catch {};
        self.handleChanges();
    }
};

const TestTokenState = struct {
    value: usize = 0,
};

fn testStateClone(context: *anyopaque, allocator: Allocator) anyerror!IState {
    const copy = try allocator.create(TestTokenState);
    copy.* = @as(*TestTokenState, @ptrCast(@alignCast(context))).*;
    return .{ .context = copy, .vtable = &test_state_vtable };
}

fn testStateEquals(context: *anyopaque, other: IState) bool {
    if (other.vtable != &test_state_vtable) return false;
    const self: *TestTokenState = @ptrCast(@alignCast(context));
    const other_state: *TestTokenState = @ptrCast(@alignCast(other.context));
    return self.value == other_state.value;
}

const test_state_vtable: IState.VTable = .{
    .clone = testStateClone,
    .equals = testStateEquals,
};

fn testGetInitialState(_: *anyopaque, allocator: Allocator) anyerror!IState {
    const state = try allocator.create(TestTokenState);
    state.* = .{};
    return .{ .context = state, .vtable = &test_state_vtable };
}

fn testTokenizeEncoded(_: *anyopaque, _: std.Io, allocator: Allocator, line: []const u8, _: bool, state: IState) anyerror!EncodedTokenizationResult {
    const tokens = try allocator.alloc(TokenPacked, 64);
    for (tokens, 0..) |*token, i| {
        token.* = .{
            .endOffset = @intCast(@min(line.len, i + 1)),
            .metadata = TokenMetadata.default,
        };
    }
    const next = try allocator.create(TestTokenState);
    next.* = @as(*TestTokenState, @ptrCast(@alignCast(state.context))).*;
    next.value += 1;
    return .{ .tokens = tokens, .endState = .{ .context = next, .vtable = &test_state_vtable } };
}

const test_support_vtable: ITokenizationSupport.VTable = .{
    .getInitialState = testGetInitialState,
    .tokenizeEncoded = testTokenizeEncoded,
};

test "tokenization: token arrays stay in the scratch arena" {
    const allocator = std.testing.allocator;
    var state_arena = std.heap.ArenaAllocator.init(allocator);
    defer state_arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var codec = try LanguageIdCodec.init(allocator);
    defer codec.deinit();

    const support = ITokenizationSupport{ .context = undefined, .vtable = &test_support_vtable };
    var state = try support.getInitialState(state_arena.allocator());
    var line: [64]u8 = undefined;
    @memset(&line, 'a');

    for (0..5000) |_| {
        _ = scratch.reset(.retain_capacity);
        const result = try safeTokenize(
            std.testing.io,
            scratch.allocator(),
            state_arena.allocator(),
            &codec,
            "test",
            support,
            &line,
            true,
            state,
        );
        state = result.endState;
    }

    // Only the 5000 small end states live in the state arena; the 64-token
    // arrays must not accumulate there.
    try std.testing.expect(state_arena.queryCapacity() < 256 * 1024);
}

test "forceTokenizeRange does not record guessed end states as accurate" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..60) |i| {
        if (i > 0) try text.append(allocator, '\n');
        try text.appendSlice(allocator, "x = 1;");
    }

    const TokenizationRegistry = @import("../tokenizationRegistry.zig").TokenizationRegistry;
    const support = ITokenizationSupport{ .context = undefined, .vtable = &test_support_vtable };
    try TokenizationRegistry.instance.register("auditTokens", support);
    defer TokenizationRegistry.instance.unregister("auditTokens");

    var test_model = try TestModel.init(allocator, text.items, "auditTokens");
    defer test_model.deinit();

    try std.testing.expect(!test_model.model.hasAccurateTokensForLine(50));

    // The start state is guessed (an earlier end state is invalid), so the
    // range must stay marked as needing background repair.
    test_model.model.tokenization().forceTokenizeRange(40, 50);
    try std.testing.expect(!test_model.model.hasAccurateTokensForLine(50));

    // From a valid start state the states are recorded.
    test_model.model.tokenization().forceTokenizeRange(1, 10);
    try std.testing.expect(test_model.model.hasAccurateTokensForLine(10));
    try std.testing.expect(!test_model.model.hasAccurateTokensForLine(11));
}

test "transient heuristic and tokenizeLinesAt states do not grow the document state arena" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;
    const TokenizationRegistry = @import("../tokenizationRegistry.zig").TokenizationRegistry;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..60) |i| {
        if (i > 0) try text.append(allocator, '\n');
        try text.appendSlice(allocator, "    x = 1;");
    }

    const support = ITokenizationSupport{ .context = undefined, .vtable = &test_support_vtable };
    try TokenizationRegistry.instance.register("auditTransientArena", support);
    defer TokenizationRegistry.instance.unregister("auditTransientArena");

    var test_model = try TestModel.init(allocator, text.items, "auditTransientArena");
    defer test_model.deinit();

    const tokenizer = test_model.model.tokenization().tokens._tokenizer.?;
    const capacity_before = tokenizer.super.arena.queryCapacity();

    // Repeated heuristic jumps must keep transient states out of the long-lived arena.
    for (0..50) |_| {
        var builder = ContiguousMultilineTokensBuilder.init(allocator);
        defer builder.deinit();
        const res = try tokenizer.tokenizeHeuristically(&builder, 40, 55);
        try std.testing.expect(res.heuristicTokens);
    }
    try std.testing.expectEqual(capacity_before, tokenizer.super.arena.queryCapacity());

    // Repeated tokenizeLinesAt calls must also keep transient states out of the document arena.
    const lines = [_][]const u8{ "a", "b", "c", "d" };
    for (0..50) |_| {
        var result = (try tokenizer.tokenizeLinesAt(1, &lines)).?;
        for (result.items) |*lt| lt.deinit();
        result.deinit(allocator);
    }
    try std.testing.expectEqual(capacity_before, tokenizer.super.arena.queryCapacity());

    // Speculative getTokenTypeIfInsertingCharacter must not grow the state arena either.
    for (0..50) |_| {
        _ = try tokenizer.getTokenTypeIfInsertingCharacter(Position.init(1, 2), "(");
    }
    try std.testing.expectEqual(capacity_before, tokenizer.super.arena.queryCapacity());
}
