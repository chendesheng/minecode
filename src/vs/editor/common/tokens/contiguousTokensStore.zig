// Port of `src/vs/editor/common/tokens/contiguousTokensStore.ts`.
//
// Zig adaptations: lines own optional `ArrayList(TokenPacked)` buffers instead
// of `Uint32Array`/`ArrayBuffer` values, so cached entries are freed on
// replacement and the store needs an allocator. `getTokens` returns borrowed
// or single-inline `LineTokens` (matching upstream's zero-copy read), and
// `setMultilineTokens` moves buffers from `ContiguousMultilineTokens` when
// allocators match (matching upstream's single-buffer handoff).
const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Range = @import("../core/range.zig").Range;
const Position = @import("../core/position.zig").Position;
const ContiguousTokensEditing = @import("./contiguousTokensEditing.zig").ContiguousTokensEditing;
const LineTokens = @import("./lineTokens.zig").LineTokens;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const LanguageId = @import("../encodedTokenAttributes.zig").LanguageId;
const TokenMetadata = @import("../encodedTokenAttributes.zig").TokenMetadata;
const ITextModel = @import("../model.zig").ITextModel;
const ContiguousMultilineTokens = @import("./contiguousMultilineTokens.zig").ContiguousMultilineTokens;
const TokenPacked = @import("./lineTokens.zig").TokenPacked;
const ModelTokensChangedRange = @import("../textModelEvents.zig").ModelTokensChangedRange;

pub const ContiguousTokensStore = struct {
    allocator: Allocator,
    _lineTokens: std.ArrayList(?std.ArrayList(TokenPacked)),
    _len: usize,
    _languageIdCodec: *LanguageIdCodec,

    pub fn init(allocator: Allocator, languageIdCodec: *LanguageIdCodec) ContiguousTokensStore {
        return .{
            .allocator = allocator,
            ._lineTokens = .empty,
            ._len = 0,
            ._languageIdCodec = languageIdCodec,
        };
    }

    pub fn deinit(self: *ContiguousTokensStore) void {
        for (self._lineTokens.items) |*entry| deinitEntry(self.allocator, entry);
        self._lineTokens.deinit(self.allocator);
    }

    fn deinitEntry(allocator: Allocator, entry: *?std.ArrayList(TokenPacked)) void {
        if (entry.*) |*tokens| {
            tokens.deinit(allocator);
            entry.* = null;
        }
    }

    pub fn flush(self: *ContiguousTokensStore) void {
        for (self._lineTokens.items) |*entry| deinitEntry(self.allocator, entry);
        self._lineTokens.clearRetainingCapacity();
        self._len = 0;
    }

    pub fn hasTokens(self: *const ContiguousTokensStore) bool {
        return self._lineTokens.items.len > 0;
    }

    /// The exact condition under which tokensForLine synthesizes a single
    /// default token. A synchronous reader need not allocate that token.
    pub fn hasDefaultTokens(self: *const ContiguousTokensStore, lineIndex: usize) bool {
        if (lineIndex >= self._len) return true;
        const cached = self._lineTokens.items[lineIndex] orelse return true;
        return cached.items.len == 0;
    }

    /// Returns the raw cached tokens for `lineIndex`, or `null` when the line
    /// uses default/empty tokens. Zero allocations.
    pub fn getRawLineTokens(self: *const ContiguousTokensStore, lineIndex: usize) ?[]const TokenPacked {
        if (lineIndex >= self._len) return null;
        const cached = self._lineTokens.items[lineIndex] orelse return null;
        if (cached.items.len == 0) return null;
        return cached.items;
    }

    /// Takes ownership of `lineText`. Returned `LineTokens` borrows the stored
    /// token slice (or stores a single default token inline) with zero heap
    /// allocations, matching upstream's shared `Uint32Array` reference.
    pub fn getTokens(self: *ContiguousTokensStore, topLevelLanguageId: []const u8, lineIndex: usize, lineText: @import("../../../base/common/strings.zig").String) !LineTokens {
        errdefer lineText.deinit();
        if (self.getRawLineTokens(lineIndex)) |cached| {
            return LineTokens.initBorrowedTokens(cached, lineText, self._languageIdCodec, self.allocator);
        }
        const encodedLanguageId = try self._languageIdCodec.encodeLanguageId(topLevelLanguageId);
        return LineTokens.initSingleToken(.{
            .endOffset = @intCast(lineText.items.len),
            .metadata = getDefaultMetadata(encodedLanguageId),
        }, lineText, self._languageIdCodec, self.allocator);
    }

    fn _ensureLine(self: *ContiguousTokensStore, lineIndex: usize) !void {
        if (lineIndex < self._len) return;
        const new_len = lineIndex + 1;
        try self._lineTokens.resize(self.allocator, new_len);
        @memset(self._lineTokens.items[self._len..new_len], null);
        self._len = new_len;
    }

    fn _deleteLines(self: *ContiguousTokensStore, start: usize, delete_count_: usize) !void {
        var deleteCount = delete_count_;
        if (deleteCount == 0) return;
        if (start + deleteCount > self._len) deleteCount = self._len - start;

        var i = start;
        while (i < start + deleteCount) : (i += 1) deinitEntry(self.allocator, &self._lineTokens.items[i]);
        try self._lineTokens.replaceRange(self.allocator, start, deleteCount, &[_]?std.ArrayList(TokenPacked){});
        self._len -= deleteCount;
    }

    fn _insertLines(self: *ContiguousTokensStore, insertIndex: usize, insertCount: usize) !void {
        if (insertCount == 0) return;
        const slots = try self._lineTokens.addManyAt(self.allocator, insertIndex, insertCount);
        @memset(slots, null);
        self._len += insertCount;
    }

    fn sliceEqualsMassaged(old: []const TokenPacked, source: []const TokenPacked, lineTextLength: usize) bool {
        if (old.len != source.len) return false;
        if (source.len == 0) return true;
        const last = source.len - 1;
        if (last > 0 and !std.mem.eql(TokenPacked, old[0..last], source[0..last])) return false;
        return old[last].endOffset == @as(u32, @intCast(lineTextLength)) and old[last].metadata == source[last].metadata;
    }

    pub fn setTokens(self: *ContiguousTokensStore, topLevelLanguageId: []const u8, lineIndex: usize, lineTextLength: usize, maybeTokens: ?[]TokenPacked, checkEquality: bool) !bool {
        const encodedLanguageId: LanguageId = @fromBackingInt(try self._languageIdCodec.encodeLanguageId(topLevelLanguageId));
        return self.setTokensWithEncoded(encodedLanguageId, lineIndex, lineTextLength, maybeTokens, checkEquality);
    }

    fn setTokensWithEncoded(self: *ContiguousTokensStore, encodedLanguageId: LanguageId, lineIndex: usize, lineTextLength: usize, maybeTokens: ?[]const TokenPacked, checkEquality: bool) !bool {
        try self._ensureLine(lineIndex);
        const slot = &self._lineTokens.items[lineIndex];

        if (lineTextLength == 0) {
            var hasDifferentLanguageId = false;
            if (maybeTokens) |tokens| {
                if (tokens.len > 0) {
                    hasDifferentLanguageId = tokens[0].metadata.languageId != @backingInt(encodedLanguageId);
                }
            }
            if (!hasDifferentLanguageId) {
                const changed = if (checkEquality)
                    !ContiguousTokensStore._equals(if (slot.*) |old| old.items else null, &.{})
                else
                    false;
                if (slot.*) |*old| {
                    if (old.items.len > 0) {
                        old.deinit(self.allocator);
                        slot.* = .empty;
                    }
                } else {
                    slot.* = .empty;
                }
                return changed;
            }
        }

        if (maybeTokens == null or maybeTokens.?.len == 0) {
            const default_tok = TokenPacked{
                .endOffset = @intCast(lineTextLength),
                .metadata = getDefaultMetadata(@backingInt(encodedLanguageId)),
            };
            const single = (&default_tok)[0..1];
            const changed = if (checkEquality)
                !ContiguousTokensStore._equals(if (slot.*) |old| old.items else null, single)
            else
                false;
            if (checkEquality and !changed) return false;
            if (slot.*) |*old| {
                old.clearRetainingCapacity();
                try old.append(self.allocator, default_tok);
            } else {
                var tokens = try std.ArrayList(TokenPacked).initCapacity(self.allocator, 1);
                tokens.appendAssumeCapacity(default_tok);
                slot.* = tokens;
            }
            return changed;
        }

        const source = maybeTokens.?;
        const changed = if (checkEquality)
            if (slot.*) |old| !sliceEqualsMassaged(old.items, source, lineTextLength) else true
        else
            false;
        if (checkEquality and !changed) return false;

        if (slot.*) |*old| {
            old.clearRetainingCapacity();
            try old.appendSlice(self.allocator, source);
            old.items[old.items.len - 1].endOffset = @intCast(lineTextLength);
        } else {
            var tokens = try std.ArrayList(TokenPacked).initCapacity(self.allocator, source.len);
            tokens.appendSliceAssumeCapacity(source);
            tokens.items[tokens.items.len - 1].endOffset = @intCast(lineTextLength);
            slot.* = tokens;
        }
        return changed;
    }

    /// Ownership-transfer variant for `setMultilineTokens` when `maybeOwned`
    /// was allocated with `self.allocator`. Always consumes or frees `maybeOwned`.
    fn setTokensOwned(self: *ContiguousTokensStore, encodedLanguageId: LanguageId, lineIndex: usize, lineTextLength: usize, maybeOwned: ?std.ArrayList(TokenPacked), checkEquality: bool) !bool {
        var owned_opt = maybeOwned;
        errdefer if (owned_opt) |*owned| owned.deinit(self.allocator);

        if (lineTextLength == 0) {
            var hasDifferentLanguageId = false;
            if (owned_opt) |owned| {
                if (owned.items.len > 0) {
                    hasDifferentLanguageId = owned.items[0].metadata.languageId != @backingInt(encodedLanguageId);
                }
            }
            if (!hasDifferentLanguageId) {
                if (owned_opt) |*owned| {
                    owned.deinit(self.allocator);
                    owned_opt = null;
                }
                return self.setTokensWithEncoded(encodedLanguageId, lineIndex, 0, null, checkEquality);
            }
        }

        if (owned_opt == null or owned_opt.?.items.len == 0) {
            if (owned_opt) |*owned| {
                owned.deinit(self.allocator);
                owned_opt = null;
            }
            return self.setTokensWithEncoded(encodedLanguageId, lineIndex, lineTextLength, null, checkEquality);
        }

        var owned = owned_opt.?;
        owned.items[owned.items.len - 1].endOffset = @intCast(lineTextLength);
        try self._ensureLine(lineIndex);

        var oldTokens = self._lineTokens.items[lineIndex];
        const changed = if (checkEquality)
            !ContiguousTokensStore._equals(if (oldTokens) |old| old.items else null, owned.items)
        else
            false;

        if (checkEquality and !changed) {
            owned.deinit(self.allocator);
            return false;
        }

        self._lineTokens.items[lineIndex] = owned;
        if (oldTokens) |*old| old.deinit(self.allocator);
        return changed;
    }

    fn _equals(a: ?[]const TokenPacked, b: ?[]const TokenPacked) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(TokenPacked, a.?, b.?);
    }

    pub fn acceptEdit(self: *ContiguousTokensStore, range: Range, eolCount: usize, firstLineLength: usize) !void {
        try self._acceptDeleteRange(range);
        try self._acceptInsertText(Position.init(range.startLineNumber, range.startColumn), eolCount, firstLineLength);
    }

    fn _acceptDeleteRange(self: *ContiguousTokensStore, range: Range) !void {
        const firstLineIndex = range.startLineNumber - 1;
        if (firstLineIndex >= self._len) return;

        if (range.startLineNumber == range.endLineNumber) {
            if (range.startColumn == range.endColumn) return;
            try ContiguousTokensEditing.delete(self.allocator, &self._lineTokens.items[firstLineIndex], range.startColumn - 1, range.endColumn - 1);
            return;
        }

        try ContiguousTokensEditing.deleteEnding(self.allocator, &self._lineTokens.items[firstLineIndex], range.startColumn - 1);

        const lastLineIndex = range.endLineNumber - 1;
        if (lastLineIndex < self._len) {
            try ContiguousTokensEditing.deleteBeginning(self.allocator, &self._lineTokens.items[lastLineIndex], range.endColumn - 1);
            try ContiguousTokensEditing.append(self.allocator, &self._lineTokens.items[firstLineIndex], &self._lineTokens.items[lastLineIndex]);
            deinitEntry(self.allocator, &self._lineTokens.items[lastLineIndex]);
        } else {
            var null_item: ?std.ArrayList(TokenPacked) = null;
            try ContiguousTokensEditing.append(self.allocator, &self._lineTokens.items[firstLineIndex], &null_item);
        }

        try self._deleteLines(firstLineIndex + 1, range.endLineNumber - range.startLineNumber);
    }

    fn _acceptInsertText(self: *ContiguousTokensStore, position: Position, eolCount: usize, firstLineLength: usize) !void {
        if (eolCount == 0 and firstLineLength == 0) return;

        const lineIndex = position.lineNumber - 1;
        if (lineIndex >= self._len) return;

        if (eolCount == 0) {
            ContiguousTokensEditing.insert(&self._lineTokens.items[lineIndex], position.column - 1, firstLineLength);
            return;
        }

        try ContiguousTokensEditing.deleteEnding(self.allocator, &self._lineTokens.items[lineIndex], position.column - 1);
        ContiguousTokensEditing.insert(&self._lineTokens.items[lineIndex], position.column - 1, firstLineLength);

        try self._insertLines(position.lineNumber, eolCount);
    }

    pub fn setMultilineTokens(self: *ContiguousTokensStore, allocator: std.mem.Allocator, tokens: []ContiguousMultilineTokens, textModel: ITextModel, changes: *ArrayList(ModelTokensChangedRange)) !void {
        if (tokens.len == 0) return;

        const encodedLanguageId: LanguageId = @fromBackingInt(try self._languageIdCodec.encodeLanguageId(textModel.getLanguageId()));

        for (tokens) |*element| {
            var minChangedLineNumber: usize = 0;
            var maxChangedLineNumber: usize = 0;
            var hasChange = false;

            var lineNumber = element.getStartLineNumber();
            const endLineNumber = element.getEndLineNumber();
            if (lineNumber > endLineNumber) continue;

            try self._ensureLine(endLineNumber - 1);
            const can_move = element.allocator.ptr == self.allocator.ptr and element.allocator.vtable == self.allocator.vtable;

            while (lineNumber <= endLineNumber) : (lineNumber += 1) {
                const lineLength = textModel.getLineLength(lineNumber);
                if (hasChange) {
                    if (can_move) {
                        _ = try self.setTokensOwned(encodedLanguageId, lineNumber - 1, lineLength, element.takeLineTokens(lineNumber), false);
                    } else {
                        _ = try self.setTokensWithEncoded(encodedLanguageId, lineNumber - 1, lineLength, element.getLineTokens(lineNumber), false);
                    }
                    maxChangedLineNumber = lineNumber;
                } else {
                    const lineHasChange = if (can_move)
                        try self.setTokensOwned(encodedLanguageId, lineNumber - 1, lineLength, element.takeLineTokens(lineNumber), true)
                    else
                        try self.setTokensWithEncoded(encodedLanguageId, lineNumber - 1, lineLength, element.getLineTokens(lineNumber), true);
                    if (lineHasChange) {
                        hasChange = true;
                        minChangedLineNumber = lineNumber;
                        maxChangedLineNumber = lineNumber;
                    }
                }
            }

            if (hasChange) {
                try changes.append(allocator, .{ .fromLineNumber = minChangedLineNumber, .toLineNumber = maxChangedLineNumber });
            }
        }
    }
};

fn getDefaultMetadata(topLevelLanguageId: u8) TokenMetadata {
    var metadata = TokenMetadata.default;
    metadata.languageId = topLevelLanguageId;
    // If there is no grammar, guess that brackets are balanced so bracket
    // matching still works (upstream sets BALANCED_BRACKETS_MASK).
    metadata.balancedBrackets = true;
    return metadata;
}
