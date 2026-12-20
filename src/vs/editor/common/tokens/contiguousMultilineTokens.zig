// Port of `src/vs/editor/common/tokens/contiguousMultilineTokens.ts`.
//
// Zig adaptation: each line is an `ArrayList(TokenPacked)` instead of a raw
// `Uint32Array`, and serialization goes through `Io.Reader`/`Io.Writer`.
const std = @import("std");
const Io = std.Io;
const native_endian = @import("builtin").cpu.arch.endian();
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Range = @import("../core/range.zig").Range;
const LineRange = @import("../core/ranges/lineRange.zig").LineRange;
const countEOL = @import("../core/misc/eolCounter.zig").countEOL;
const Position = @import("../core/position.zig").Position;
const ContiguousTokensEditing = @import("./contiguousTokensEditing.zig").ContiguousTokensEditing;
const TokenPacked = @import("./lineTokens.zig").TokenPacked;
const LineTokens = @import("./lineTokens.zig").LineTokens;

pub const ContiguousMultilineTokens = struct {
    allocator: Allocator,
    _startLineNumber: usize,
    _tokens: std.ArrayList(?std.ArrayList(TokenPacked)),

    pub fn init(allocator: Allocator, startLineNumber: usize, tokens: std.ArrayList(?std.ArrayList(TokenPacked))) ContiguousMultilineTokens {
        return .{ .allocator = allocator, ._startLineNumber = startLineNumber, ._tokens = tokens };
    }

    pub fn deinit(self: *ContiguousMultilineTokens) void {
        for (self._tokens.items) |*entry| deinitEntry(self.allocator, entry);
        self._tokens.deinit(self.allocator);
    }

    fn deinitEntry(allocator: Allocator, entry: *?std.ArrayList(TokenPacked)) void {
        if (entry.*) |*tokens| {
            tokens.deinit(allocator);
            entry.* = null;
        }
    }

    pub fn deserialize(allocator: Allocator, buff: *Io.Reader, result: *std.ArrayList(ContiguousMultilineTokens)) !void {
        const startLineNumber = try buff.takeInt(u32, .big);
        const count = try buff.takeInt(u32, .big);

        var multilineTokens: std.ArrayList(?std.ArrayList(TokenPacked)) = .empty;
        errdefer {
            for (multilineTokens.items) |*entry| deinitEntry(allocator, entry);
            multilineTokens.deinit(allocator);
        }
        try multilineTokens.ensureTotalCapacity(allocator, count);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const byteCount = try buff.takeInt(u32, .big);
            const tokensCount: usize = byteCount / @sizeOf(TokenPacked);
            var tokens = try std.ArrayList(TokenPacked).initCapacity(allocator, tokensCount);
            errdefer tokens.deinit(allocator);
            if (tokensCount > 0) {
                if (comptime native_endian == .little) {
                    tokens.items.len = tokensCount;
                    try buff.readSliceAll(std.mem.sliceAsBytes(tokens.items));
                } else {
                    var j: usize = 0;
                    while (j < tokensCount) : (j += 1) {
                        // Upstream copies the `Uint32Array` bytes verbatim, so the
                        // token payload uses the host endianness (headers stay BE).
                        const offset = try buff.takeInt(u32, native_endian);
                        const metadata = try buff.takeInt(u32, native_endian);
                        tokens.appendAssumeCapacity(LineTokens.initTokenPacked(offset, @bitCast(metadata)));
                    }
                }
            }
            multilineTokens.appendAssumeCapacity(tokens);
        }
        try result.append(allocator, ContiguousMultilineTokens.init(allocator, startLineNumber, multilineTokens));
    }

    pub fn getStartLineNumber(self: *const ContiguousMultilineTokens) usize {
        return self._startLineNumber;
    }

    pub fn getEndLineNumber(self: *const ContiguousMultilineTokens) usize {
        if (self._tokens.items.len == 0) return self._startLineNumber -| 1;
        return self._startLineNumber + self._tokens.items.len - 1;
    }

    pub fn getLineRange(self: *const ContiguousMultilineTokens) LineRange {
        return LineRange.init(self._startLineNumber, self._startLineNumber + self._tokens.items.len);
    }

    pub fn getLineTokens(self: *const ContiguousMultilineTokens, lineNumber: usize) ?[]TokenPacked {
        if (lineNumber < self._startLineNumber) return null;
        const index = lineNumber - self._startLineNumber;
        if (index >= self._tokens.items.len) return null;
        if (self._tokens.items[index]) |lineTokens| return lineTokens.items;
        return null;
    }

    /// Moves the owned line-token buffer out of this block, leaving `null` in
    /// place so `deinit` does not free it. Used by `ContiguousTokensStore` to
    /// ingest tokens without a second allocation/copy when allocators match.
    pub fn takeLineTokens(self: *ContiguousMultilineTokens, lineNumber: usize) ?std.ArrayList(TokenPacked) {
        if (lineNumber < self._startLineNumber) return null;
        const index = lineNumber - self._startLineNumber;
        if (index >= self._tokens.items.len) return null;
        const owned = self._tokens.items[index];
        self._tokens.items[index] = null;
        return owned;
    }

    pub fn appendLineTokens(self: *ContiguousMultilineTokens, lineTokens: []const TokenPacked) !void {
        const allocator = self.allocator;
        var owned = std.ArrayList(TokenPacked).fromOwnedSlice(try allocator.dupe(TokenPacked, lineTokens));
        errdefer owned.deinit(allocator);
        try self._tokens.append(allocator, owned);
    }

    pub fn serializeSize(self: *const ContiguousMultilineTokens) !usize {
        var result: usize = 8;
        for (self._tokens.items) |entry| {
            const lineTokens = entry orelse return error.NotSupported;
            result += 4 + lineTokens.items.len * @sizeOf(TokenPacked);
        }
        return result;
    }

    pub fn serialize(self: *const ContiguousMultilineTokens, destination: *Io.Writer) !void {
        try destination.writeInt(u32, @intCast(self._startLineNumber), .big);
        try destination.writeInt(u32, @intCast(self._tokens.items.len), .big);
        for (self._tokens.items) |entry| {
            const lineTokens = entry orelse return error.NotSupported;
            try destination.writeInt(u32, @intCast(lineTokens.items.len * @sizeOf(TokenPacked)), .big);
            if (comptime native_endian == .little) {
                try destination.writeAll(std.mem.sliceAsBytes(lineTokens.items));
            } else {
                for (lineTokens.items) |token| {
                    // See `deserialize`: upstream serializes raw `Uint32Array`
                    // bytes, which are host-endian.
                    try destination.writeInt(u32, token.endOffset, native_endian);
                    try destination.writeInt(u32, @bitCast(token.metadata), native_endian);
                }
            }
        }
    }

    pub fn applyEdit(self: *ContiguousMultilineTokens, range: Range, text: []const u8) !void {
        const res = countEOL(text);
        try self._acceptDeleteRange(range);
        try self._acceptInsertText(Position.init(range.startLineNumber, range.startColumn), res.eolCount, res.firstLineLength);
    }

    fn _acceptDeleteRange(self: *ContiguousMultilineTokens, range: Range) !void {
        if (range.startLineNumber == range.endLineNumber and range.startColumn == range.endColumn) return;

        const start = self._startLineNumber;
        if (range.endLineNumber < start) {
            self._startLineNumber -= range.endLineNumber - range.startLineNumber;
            return;
        }

        const count = self._tokens.items.len;
        const last = range.endLineNumber - start;
        if (range.startLineNumber >= start and range.startLineNumber - start >= count) return;

        if (range.startLineNumber < start and last >= count) {
            for (self._tokens.items) |*entry| deinitEntry(self.allocator, entry);
            self._startLineNumber = 0;
            self._tokens.clearRetainingCapacity();
            return;
        }

        if (range.startLineNumber == range.endLineNumber) {
            const index = range.startLineNumber - start;
            try ContiguousTokensEditing.delete(self.allocator, &self._tokens.items[index], range.startColumn - 1, range.endColumn - 1);
            return;
        }

        if (range.startLineNumber >= start) {
            const first = range.startLineNumber - start;
            try ContiguousTokensEditing.deleteEnding(self.allocator, &self._tokens.items[first], range.startColumn - 1);

            if (last < count) {
                try ContiguousTokensEditing.deleteBeginning(self.allocator, &self._tokens.items[last], range.endColumn - 1);
                try ContiguousTokensEditing.append(self.allocator, &self._tokens.items[first], &self._tokens.items[last]);
                // The last line is merged into the first line.
                var i = first + 1;
                while (i <= last) : (i += 1) deinitEntry(self.allocator, &self._tokens.items[i]);
                try self._tokens.replaceRange(self.allocator, first + 1, last - first, &[_]?std.ArrayList(TokenPacked){});
            } else {
                var null_item: ?std.ArrayList(TokenPacked) = null;
                try ContiguousTokensEditing.append(self.allocator, &self._tokens.items[first], &null_item);
                var i = first + 1;
                while (i < self._tokens.items.len) : (i += 1) deinitEntry(self.allocator, &self._tokens.items[i]);
                try self._tokens.resize(self.allocator, first + 1);
            }
        } else {
            // The first line does not survive.
            self._startLineNumber = range.startLineNumber;
            try ContiguousTokensEditing.deleteBeginning(self.allocator, &self._tokens.items[last], range.endColumn - 1);
            var i: usize = 0;
            while (i < last) : (i += 1) deinitEntry(self.allocator, &self._tokens.items[i]);
            try self._tokens.replaceRange(self.allocator, 0, last, &[_]?std.ArrayList(TokenPacked){});
        }
    }

    fn _acceptInsertText(self: *ContiguousMultilineTokens, position: Position, eolCount: usize, firstLineLength: usize) !void {
        if (eolCount == 0 and firstLineLength == 0) return;

        if (position.lineNumber < self._startLineNumber) {
            self._startLineNumber += eolCount;
            return;
        }

        const index = position.lineNumber - self._startLineNumber;
        if (index >= self._tokens.items.len) return;

        if (eolCount == 0) {
            ContiguousTokensEditing.insert(&self._tokens.items[index], position.column - 1, firstLineLength);
            return;
        }

        try ContiguousTokensEditing.deleteEnding(self.allocator, &self._tokens.items[index], position.column - 1);
        ContiguousTokensEditing.insert(&self._tokens.items[index], position.column - 1, firstLineLength);
        // Upstream calls `_insertLines(position.lineNumber, eolCount)`; its
        // `arrayInsert` appends when the index is past the end, so clamp to
        // the list length here.
        const insert_index = @min(position.lineNumber, self._tokens.items.len);
        const slots = try self._tokens.addManyAt(self.allocator, insert_index, eolCount);
        @memset(slots, null);
    }
};

comptime {
    // Verify that `TokenPacked` on little-endian hosts matches the wire format
    // `[endOffset: u32 LE][metadata: u32 LE]` used by bulk serialize/deserialize.
    if (native_endian == .little) {
        std.debug.assert(@sizeOf(TokenPacked) == 8);
        const probe: TokenPacked = .{
            .endOffset = 0x11223344,
            .metadata = @bitCast(@as(u32, 0x55667788)),
        };
        const bytes = std.mem.asBytes(&probe);
        std.debug.assert(bytes[0] == 0x44 and bytes[1] == 0x33 and bytes[2] == 0x22 and bytes[3] == 0x11);
        std.debug.assert(bytes[4] == 0x88 and bytes[5] == 0x77 and bytes[6] == 0x66 and bytes[7] == 0x55);
    }
}
