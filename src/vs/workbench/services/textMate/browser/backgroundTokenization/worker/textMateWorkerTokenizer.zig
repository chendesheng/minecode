// Port of
// `src/vs/workbench/services/textMate/browser/backgroundTokenization/worker/textMateWorkerTokenizer.ts`.
//
// Adaptation: upstream is a web worker `MirrorTextModel`; here the worker
// thread owns the mirror and the tokenization state stores, and hands batches
// of serialized tokens plus state-stack diffs back through `workerProtocol`.
// Like upstream, themes arrive through `accept_theme` and compile into the
// worker's own `vscode_textmate` `Registry` for `tokenizeLine2`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const LineRange = @import("../../../../../../editor/common/core/ranges/lineRange.zig").LineRange;
const ModelContentChange = @import("../../../../../../editor/common/textModelEvents.zig").ModelContentChange;
const ModelContentChangedEvent = @import("../../../../../../editor/common/textModelEvents.zig").ModelContentChangedEvent;
const String = @import("../../../../../../base/common/strings.zig").String;
const strings = @import("../../../../../../base/common/strings.zig");
const MirrorTextModel = @import("../../../../../../editor/common/model/mirrorTextModel.zig").MirrorTextModel;
const TokenizerWithStateStore = @import("../../../../../../editor/common/model/textModelTokens.zig").TokenizerWithStateStore;
const ContiguousMultilineTokensBuilder = @import("../../../../../../editor/common/tokens/contiguousMultilineTokensBuilder.zig").ContiguousMultilineTokensBuilder;
const LineTokens = @import("../../../../../../editor/common/tokens/lineTokens.zig").LineTokens;
const EncodedTokenizationResult = @import("../../../../../../editor/common/languages.zig").EncodedTokenizationResult;
const IState = @import("../../../../../../editor/common/languages.zig").IState;
const ITokenizationSupport = @import("../../../../../../editor/common/languages.zig").ITokenizationSupport;
const nullTokenizeEncoded = @import("../../../../../../editor/common/languages/nullTokenize.zig").nullTokenizeEncoded;
const textMateTokenizer = @import("../../textMateTokenizationFeature.zig");
const tm_main = @import("vscode_textmate").main;
const protocol = @import("./workerProtocol.zig");
const ui = @import("ui");
const time_compat = @import("../../../../../../base/common/timeCompat.zig");

const tokenize_debounce_ms: i64 = 10;
const tokenize_chunk_deadline_ms: i64 = 20;
const max_lines_per_chunk: usize = 200;

pub const Tokenizer = struct {
    allocator: Allocator,
    registry: *textMateTokenizer.WorkerRegistry,
    io: std.Io,
    mirror: MirrorTextModel,
    language_id: []u8,
    encoded_language_id: u8,
    max_tokenization_line_length: usize,
    support: ?ITokenizationSupport = null,
    tokenizer: ?TokenizerWithStateStore = null,
    /// Per-line scratch space for token arrays; end states are cloned into the
    /// tokenizer's long-lived state arena.
    scratch: *std.heap.ArenaAllocator,
    next_tokenize_at_ms: i64 = 0,
    disposed: bool = false,

    pub fn init(
        allocator: Allocator,
        registry: *textMateTokenizer.WorkerRegistry,
        io: std.Io,
        data: *const protocol.RawModelData,
    ) !*Tokenizer {
        var line_list = try strings.splitLines(allocator, data.text.get().?.items());
        defer line_list.deinit(allocator);

        const self = try allocator.create(Tokenizer);
        errdefer allocator.destroy(self);
        const scratch = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(scratch);
        scratch.* = std.heap.ArenaAllocator.init(allocator);
        errdefer scratch.deinit();
        self.* = .{
            .allocator = allocator,
            .registry = registry,
            .io = io,
            .mirror = try MirrorTextModel.init(allocator, "", line_list.items, data.eol, data.version_id),
            .language_id = try allocator.dupe(u8, data.language_id),
            .encoded_language_id = data.encoded_language_id,
            .max_tokenization_line_length = data.max_tokenization_line_length,
            .scratch = scratch,
        };
        errdefer {
            self.mirror.deinit();
            allocator.free(self.language_id);
        }
        errdefer if (self.support) |support| support.dispose();
        errdefer if (self.tokenizer) |*tokenizer| tokenizer.deinit();
        try self.resetTokenization();
        self.next_tokenize_at_ms = 0;
        return self;
    }

    pub fn deinit(self: *Tokenizer) void {
        self.disposed = true;
        if (self.tokenizer) |*tokenizer| tokenizer.deinit();
        self.tokenizer = null;
        if (self.support) |support| support.dispose();
        self.support = null;
        self.mirror.deinit();
        self.allocator.free(self.language_id);
        self.scratch.deinit();
        self.allocator.destroy(self.scratch);
        self.allocator.destroy(self);
    }

    pub fn acceptChange(self: *Tokenizer, event: *const protocol.ModelChanged) void {
        var changes = std.ArrayList(ModelContentChange).initCapacity(self.allocator, event.changes.len) catch return;
        defer {
            for (changes.items) |*change| change.text.deinit();
            changes.deinit(self.allocator);
        }
        for (event.changes) |change| {
            changes.appendAssumeCapacity(.{
                .range = change.range,
                .rangeOffset = 0,
                .rangeLength = 0,
                .text = String.initBorrowed(change.text.slice()),
            });
        }
        var model_event = ModelContentChangedEvent{
            .changes = changes,
            .eol = event.eol,
            .versionId = event.version_id,
            .isUndoing = false,
            .isRedoing = false,
            .isFlush = false,
            .isEolChange = false,
        };
        self.mirror.onEvents(&model_event) catch return;
        if (self.tokenizer) |*tokenizer| {
            tokenizer.store.acceptChanges(changes.items) catch {};
        }
        self.scheduleTokenization();
    }

    pub fn retokenize(self: *Tokenizer, start_line_number: usize, end_line_number_exclusive: usize) void {
        if (self.tokenizer) |*tokenizer| {
            tokenizer.store.invalidateEndStateRange(LineRange.init(start_line_number, end_line_number_exclusive)) catch {};
        }
        self.scheduleTokenization();
    }

    pub fn acceptMaxTokenizationLineLength(self: *Tokenizer, value: usize) void {
        self.max_tokenization_line_length = value;
        self.scheduleTokenization();
    }

    pub fn onLanguageId(self: *Tokenizer, language_id: []const u8, encoded_language_id: u8) void {
        const copy = self.allocator.dupe(u8, language_id) catch return;
        self.allocator.free(self.language_id);
        self.language_id = copy;
        self.encoded_language_id = encoded_language_id;
        self.resetTokenization() catch return;
        self.next_tokenize_at_ms = 0;
    }

    pub fn onDidChangeTheme(self: *Tokenizer) void {
        // Re-tokenize from line 1 so cached `AttributedScopeStack` nodes on
        // prior end states pick up the new theme's color IDs and font styles.
        if (self.tokenizer) |*tokenizer| {
            const line_count = self.mirror.getLineCount();
            tokenizer.store.invalidateEndStateRange(LineRange.init(1, line_count + 1)) catch {};
        }
        self.next_tokenize_at_ms = 0;
    }

    pub fn versionId(self: *const Tokenizer) i64 {
        return self.mirror.version();
    }

    pub fn isFinished(self: *Tokenizer) bool {
        const tokenizer = &(self.tokenizer orelse return true);
        return tokenizer.store.allStatesValid();
    }

    pub fn hasPendingWork(self: *Tokenizer) bool {
        return !self.disposed and !self.isFinished();
    }

    pub fn nextDeadline(self: *const Tokenizer) i64 {
        return self.next_tokenize_at_ms;
    }

    fn scheduleTokenization(self: *Tokenizer) void {
        self.next_tokenize_at_ms = time_compat.milliTimestamp(self.io) + tokenize_debounce_ms;
    }

    fn isStopRequested(self: *const Tokenizer) bool {
        const flag = self.registry.loader.canceled orelse return false;
        return flag.load(.acquire);
    }

    fn resetTokenization(self: *Tokenizer) !void {
        if (self.tokenizer) |*tokenizer| tokenizer.deinit();
        self.tokenizer = null;
        if (self.support) |support| support.dispose();
        self.support = null;
        if (self.isStopRequested()) return;

        const grammar = (try self.registry.loadGrammarForLanguage(self.io, self.language_id, @as(u32, self.encoded_language_id))) orelse return;
        grammar.setCancelFlag(self.registry.loader.canceled);
        const support = try self.registry.createSupport(self.allocator, self.language_id, grammar);
        self.support = support;
        self.tokenizer = try TokenizerWithStateStore.init(self.allocator, self.mirror.getLineCount(), support);
    }

    /// Tokenizes one batch. Returns null when there is nothing invalid left.
    pub fn tokenizeBatch(self: *Tokenizer) ?protocol.TokensAndStates {
        const tokenizer = &(self.tokenizer orelse return null);
        if (self.disposed or self.isStopRequested()) return null;

        var builder = ContiguousMultilineTokensBuilder.init(self.allocator);
        errdefer builder.deinit();
        var delta_builder = StateDeltaBuilder.init(self.allocator);
        errdefer delta_builder.deinit();

        const start_ms = time_compat.milliTimestamp(self.io);
        var tokenized_lines: usize = 0;
        while (tokenized_lines < max_lines_per_chunk) {
            if (self.isStopRequested()) {
                builder.deinit();
                delta_builder.deinit();
                return null;
            }
            if (time_compat.milliTimestamp(self.io) - start_ms > tokenize_chunk_deadline_ms) break;

            const line_to_tokenize = tokenizer.getFirstInvalidLine() catch break orelse break;
            tokenized_lines += 1;

            const line = self.mirror.getLineContent(line_to_tokenize.first);
            _ = self.scratch.reset(.retain_capacity);
            const prev_end_state = tokenizer.store._tokenizationStateStore.getEndState(line_to_tokenize.first);
            const result = self.tokenizeLine(
                self.scratch.allocator(),
                tokenizer.stateAllocator(),
                line,
                line_to_tokenize.second,
                prev_end_state,
            ) orelse break;
            const changed = tokenizer.store.setEndState(line_to_tokenize.first, result.endState) catch false;
            if (changed) {
                const start_stack = textMateTokenizer.stackOfState(line_to_tokenize.second) orelse tm_main.INITIAL;
                const end_stack = textMateTokenizer.stackOfState(result.endState) orelse tm_main.INITIAL;
                const delta = tm_main.diffStateStacksRefEq(self.allocator, start_stack, end_stack) catch null;
                if (delta) |stack_diff| {
                    const owned = self.allocator.create(tm_main.StackDiff) catch {
                        var diff = stack_diff;
                        diff.deinit(self.allocator);
                        break;
                    };
                    owned.* = stack_diff;
                    delta_builder.setState(line_to_tokenize.first, owned);
                } else {
                    delta_builder.setState(line_to_tokenize.first, null);
                }
            } else {
                delta_builder.setState(line_to_tokenize.first, null);
            }

            LineTokens.convertToEndOffset(result.tokens, line.len);
            builder.add(line_to_tokenize.first, result.tokens) catch break;
        }

        if (tokenized_lines == 0) {
            builder.deinit();
            delta_builder.deinit();
            return null;
        }

        var serialized = builder.serialize() catch {
            builder.deinit();
            delta_builder.deinit();
            return null;
        };
        builder.deinit();
        const token_bytes = serialized.toOwnedSlice(self.allocator) catch {
            serialized.deinit(self.allocator);
            delta_builder.deinit();
            return null;
        };
        const state_deltas = delta_builder.finalize();
        delta_builder.deinit();
        return .{
            .controller_id = 0,
            .version_id = self.mirror.version(),
            .token_bytes = ui.Transfer(ui.OwnedBytes).init(ui.OwnedBytes.fromOwnedSlice(self.allocator, token_bytes)),
            .state_deltas = state_deltas,
        };
    }

    fn tokenizeLine(
        self: *Tokenizer,
        scratch: Allocator,
        state_allocator: Allocator,
        line: []const u8,
        state: IState,
        prev_end_state: ?IState,
    ) ?EncodedTokenizationResult {
        const support = self.support orelse return null;
        var result: ?EncodedTokenizationResult = null;
        if (@import("../../tokenizationSupport/tokenizationSupportWithLineLimit.zig").atLimit(line, self.max_tokenization_line_length)) {
            result = nullTokenizeEncoded(scratch, @fromBackingInt(@intCast(self.encoded_language_id)), state) catch null;
        } else if (self.tokenizer != null) {
            result = support.tokenizeEncodedIncremental(self.io, scratch, state_allocator, line, true, state, prev_end_state) catch null;
        }
        if (result == null) {
            result = nullTokenizeEncoded(scratch, @fromBackingInt(@intCast(self.encoded_language_id)), state) catch null;
        }
        if (result) |r| {
            // Reuse the existing persistent end state directly when unchanged
            // so live edits do not grow the worker's state arena.
            if (prev_end_state) |existing| {
                if (existing.equals(r.endState)) {
                    return .{ .tokens = r.tokens, .endState = existing };
                }
            }
            // The token array belongs to the caller-owned scratch arena; the
            // end state must outlive the next reset.
            const end_state = r.endState.clone(state_allocator) catch return null;
            return .{ .tokens = r.tokens, .endState = end_state };
        }
        return null;
    }
};

const StateDeltaBuilder = struct {
    allocator: Allocator,
    groups: ArrayList(Group),
    last_start_line_number: usize = 0,
    has_last: bool = false,

    const Group = struct {
        start_line_number: usize,
        deltas: ArrayList(?*tm_main.StackDiff),
    };

    fn init(allocator: Allocator) StateDeltaBuilder {
        return .{ .allocator = allocator, .groups = .empty };
    }

    fn deinit(self: *StateDeltaBuilder) void {
        for (self.groups.items) |*group| {
            for (group.deltas.items) |maybe_delta| {
                if (maybe_delta) |delta| {
                    delta.deinit(self.allocator);
                    self.allocator.destroy(delta);
                }
            }
            group.deltas.deinit(self.allocator);
        }
        self.groups.deinit(self.allocator);
    }

    fn setState(self: *StateDeltaBuilder, line_number: usize, delta: ?*tm_main.StackDiff) void {
        if (self.has_last and line_number == self.last_start_line_number + self.groups.items[self.groups.items.len - 1].deltas.items.len) {
            self.groups.items[self.groups.items.len - 1].deltas.append(self.allocator, delta) catch {};
        } else {
            var group = Group{
                .start_line_number = line_number,
                .deltas = .empty,
            };
            group.deltas.append(self.allocator, delta) catch return;
            self.groups.append(self.allocator, group) catch {
                group.deltas.deinit(self.allocator);
                return;
            };
        }
        self.has_last = true;
        self.last_start_line_number = self.groups.items[self.groups.items.len - 1].start_line_number;
    }

    fn finalize(self: *StateDeltaBuilder) []protocol.StateDeltas {
        const result = self.allocator.alloc(protocol.StateDeltas, self.groups.items.len) catch return &.{};
        for (self.groups.items, 0..) |*group, i| {
            result[i] = .{
                .start_line_number = group.start_line_number,
                .state_deltas = group.deltas.toOwnedSlice(self.allocator) catch &.{},
            };
        }
        self.groups.clearRetainingCapacity();
        return result;
    }
};
