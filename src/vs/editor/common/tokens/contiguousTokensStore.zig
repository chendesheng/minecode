// Port of `src/vs/editor/common/tokens/contiguousTokensStore.ts`.
//
// Zig adaptation: lines own optional `ArrayList(TokenPacked)` buffers instead
// of `Uint32Array`/`ArrayBuffer` values, so cached entries are freed on
// replacement and the store needs an allocator.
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

    /// Takes ownership of `lineText`.
    pub fn getTokens(self: *ContiguousTokensStore, topLevelLanguageId: []const u8, lineIndex: usize, lineText: @import("../../../base/common/strings.zig").String) !LineTokens {
        errdefer lineText.deinit();
        return LineTokens.initString(try self.tokensForLine(topLevelLanguageId, lineIndex, lineText.items.len), lineText, self._languageIdCodec, self.allocator);
    }

    fn tokensForLine(self: *ContiguousTokensStore, topLevelLanguageId: []const u8, lineIndex: usize, length: usize) !std.ArrayList(TokenPacked) {
        var tokens: std.ArrayList(TokenPacked) = .empty;
        errdefer tokens.deinit(self.allocator);

        if (!self.hasDefaultTokens(lineIndex)) {
            try tokens.appendSlice(self.allocator, self._lineTokens.items[lineIndex].?.items);
            return tokens;
        }

        const encodedLanguageId = try self._languageIdCodec.encodeLanguageId(topLevelLanguageId);
        try tokens.append(self.allocator, .{
            .endOffset = @intCast(length),
            .metadata = getDefaultMetadata(encodedLanguageId),
        });
        return tokens;
    }

    fn _massageTokens(allocator: Allocator, topLevelLanguageId: LanguageId, lineTextLength: usize, maybeTokens: ?[]const TokenPacked) !std.ArrayList(TokenPacked) {
        if (lineTextLength == 0) {
            var hasDifferentLanguageId = false;
            if (maybeTokens) |tokens| {
                // Upstream checks the flat `Uint32Array` length, so any token
                // pair (even a single one) carries a language id.
                if (tokens.len > 0) {
                    hasDifferentLanguageId = tokens[0].metadata.languageId != @backingInt(topLevelLanguageId);
                }
            }

            if (!hasDifferentLanguageId) {
                // Upstream returns the shared EMPTY_LINE_TOKENS buffer.
                return .empty;
            }
        }

        if (maybeTokens == null or maybeTokens.?.len == 0) {
            var tokens: std.ArrayList(TokenPacked) = .empty;
            errdefer tokens.deinit(allocator);
            try tokens.append(allocator, .{
                .endOffset = @intCast(lineTextLength),
                .metadata = getDefaultMetadata(@backingInt(topLevelLanguageId)),
            });
            return tokens;
        }

        const source = maybeTokens.?;
        var tokens: std.ArrayList(TokenPacked) = .empty;
        errdefer tokens.deinit(allocator);
        try tokens.appendSlice(allocator, source);

        // Ensure the last token covers the end of the text.
        tokens.items[tokens.items.len - 1].endOffset = @intCast(lineTextLength);
        return tokens;
    }

    fn _ensureLine(self: *ContiguousTokensStore, lineIndex: usize) !void {
        while (lineIndex >= self._len) {
            try self._lineTokens.append(self.allocator, null);
            self._len += 1;
        }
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
        var lineTokens: std.ArrayList(?std.ArrayList(TokenPacked)) = .empty;
        defer lineTokens.deinit(self.allocator);
        try lineTokens.resize(self.allocator, insertCount);
        for (lineTokens.items) |*entry| entry.* = null;
        try self._lineTokens.insertSlice(self.allocator, insertIndex, lineTokens.items);
        self._len += insertCount;
    }

    pub fn setTokens(self: *ContiguousTokensStore, topLevelLanguageId: []const u8, lineIndex: usize, lineTextLength: usize, maybeTokens: ?[]TokenPacked, checkEquality: bool) !bool {
        const encodedLanguageId: LanguageId = @fromBackingInt(try self._languageIdCodec.encodeLanguageId(topLevelLanguageId));
        var tokens = try ContiguousTokensStore._massageTokens(self.allocator, encodedLanguageId, lineTextLength, maybeTokens);
        errdefer tokens.deinit(self.allocator);
        try self._ensureLine(lineIndex);

        var oldTokens = self._lineTokens.items[lineIndex];
        const changed = if (checkEquality)
            !ContiguousTokensStore._equals(if (oldTokens) |old| old.items else null, tokens.items)
        else
            false;

        self._lineTokens.items[lineIndex] = tokens;
        if (oldTokens) |*old| old.deinit(self.allocator);
        return changed;
    }

    fn _equals(a: ?[]const TokenPacked, b: ?[]const TokenPacked) bool {
        if (a == null or b == null) return a == null and b == null;
        const a_slice = a.?;
        const b_slice = b.?;
        if (a_slice.len != b_slice.len) return false;
        for (a_slice, b_slice) |x, y| {
            if (x != y) return false;
        }
        return true;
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

        for (tokens) |*element| {
            var minChangedLineNumber: usize = 0;
            var maxChangedLineNumber: usize = 0;
            var hasChange = false;

            var lineNumber = element.getStartLineNumber();
            const endLineNumber = element.getEndLineNumber();
            while (lineNumber <= endLineNumber) : (lineNumber += 1) {
                const lineTokens = element.getLineTokens(lineNumber);
                if (hasChange) {
                    _ = try self.setTokens(textModel.getLanguageId(), lineNumber - 1, textModel.getLineLength(lineNumber), lineTokens, false);
                    maxChangedLineNumber = lineNumber;
                } else {
                    const lineHasChange = try self.setTokens(textModel.getLanguageId(), lineNumber - 1, textModel.getLineLength(lineNumber), lineTokens, true);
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
