// Port of `src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBufferBuilder.ts`.
//
// Adaptations:
// - Uses UTF-8 bytes and holds back trailing incomplete UTF-8 sequences (up to
//   3 bytes) or `\r` across chunk boundaries instead of UTF-16 high surrogates.
// - `PieceTreeTextBufferFactory` is single-use because chunk ownership transfers
//   directly to the created `PieceTreeTextBuffer` without copying.
const std = @import("std");

const strings = @import("../../../../base/common/strings.zig");
const PB = @import("./pieceTreeBase.zig");
const StringBuffer = PB.StringBuffer;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const createLineStartsInto = PB.createLineStartsInto;
const createLineStartsFastInto = PB.createLineStartsFastInto;
const EOL = @import("../../core/misc/eolCounter.zig").EOL;
const PieceTreeTextBuffer = @import("./pieceTreeTextBuffer.zig").PieceTreeTextBuffer;
const replaceEOL = @import("../../core/misc/eolCounter.zig").replaceEOL;
const safeUtf8Prefix = @import("../../../../base/common/strings.zig").safeUtf8Prefix;

pub const PieceTreeTextBufferFactory = struct {
    _allocator: Allocator,
    _chunks: ArrayList(StringBuffer),
    _BOM: []const u8,
    _cr: usize,
    _lf: usize,
    _crlf: usize,
    _containsRTL: bool,
    _containsUnusualLineTerminators: bool,
    _isBasicASCII: bool,
    _normalizeEOL: bool,
    /// The terminal host always creates one buffer per factory; a second
    /// create would alias the same chunk allocations, so reject it.
    _consumed: bool = false,

    fn _getEOL(self: *const PieceTreeTextBufferFactory, defaultEOL: EOL) EOL {
        const totalEOLCount = self._cr + self._lf + self._crlf;
        const totalCRCount = self._cr + self._crlf;
        if (totalEOLCount == 0) {
            // This is an empty file or a file with precisely one line
            return if (defaultEOL == .LF) .LF else .CRLF;
        }
        if (totalCRCount > totalEOLCount / 2) {
            // More than half of the file contains \r\n ending lines
            return .CRLF;
        }
        // At least one line more ends in \n
        return .LF;
    }

    pub fn create(self: *PieceTreeTextBufferFactory, defaultEOL: EOL) !PieceTreeTextBuffer {
        if (self._consumed) return error.FactoryAlreadyConsumed;
        self._consumed = true;
        const eol = self._getEOL(defaultEOL);
        const chunks = self._chunks;

        if (self._normalizeEOL and ((eol == .CRLF and (self._cr > 0 or self._lf > 0)) or (eol == .LF and (self._cr > 0 or self._crlf > 0)))) {
            // Normalize Pieces
            var tmp_line_starts: std.ArrayList(u32) = .empty;
            defer tmp_line_starts.deinit(self._allocator);

            for (chunks.items) |*chunk| {
                try replaceEOL(chunk.allocator, &chunk.buffer, eol);
                const new_line_starts = try createLineStartsFastInto(chunk.allocator, &tmp_line_starts, self._allocator, chunk.buffer.items);
                chunk.lineStarts.deinit(chunk.allocator);
                chunk.lineStarts = new_line_starts;
            }
        }

        return PieceTreeTextBuffer
            .init(self._allocator, chunks.items, self._BOM, eol, self._containsRTL, self._containsUnusualLineTerminators, self._isBasicASCII, self._normalizeEOL);
    }

    pub fn getFirstLineText(self: *const PieceTreeTextBufferFactory, lengthLimit: usize) []const u8 {
        if (self._chunks.items.len == 0) return "";
        const buffer = self._chunks.items[0].buffer.items;
        const limited = buffer[0..@min(lengthLimit, buffer.len)];
        for (limited, 0..) |ch, index| {
            if (ch == '\r' or ch == '\n') return limited[0..index];
        }
        return limited;
    }

    pub fn deinit(self: *PieceTreeTextBufferFactory) void {
        if (!self._consumed) {
            // No buffer took ownership yet: release the chunk buffers.
            for (self._chunks.items) |*chunk| chunk.deinit();
        }
        self._chunks.deinit(self._allocator);
    }
};

pub const PieceTreeBufferBuilder = struct {
    allocator: std.mem.Allocator,
    chunks: ArrayList(StringBuffer),
    BOM: []const u8,
    // previousChar can be '\r' or a partial UTF-8 sequence
    // since UTF-8 has at most 4 bytes, 3 is enough for a partial sequence
    _previousCharLen: u2,
    _previousChar: [3]u8,
    _tmpLineStarts: std.ArrayList(u32),

    cr: usize,
    lf: usize,
    crlf: usize,
    containsRTL: bool,
    containsUnusualLineTerminators: bool,
    isBasicASCII: bool,

    pub fn init(allocator: Allocator) PieceTreeBufferBuilder {
        return PieceTreeBufferBuilder{
            .allocator = allocator,
            .chunks = .empty,
            .BOM = "",

            ._previousCharLen = 0,
            ._previousChar = undefined,
            ._tmpLineStarts = .empty,

            .cr = 0,
            .lf = 0,
            .crlf = 0,
            .containsRTL = false,
            .containsUnusualLineTerminators = false,
            .isBasicASCII = true,
        };
    }

    /// Releases any chunks still owned by the builder (for error paths before
    /// `finish` transfers ownership to `PieceTreeTextBufferFactory`) and the
    /// reusable line-start scratch buffer. Safe to call after `finish`.
    pub fn deinit(self: *PieceTreeBufferBuilder) void {
        for (self.chunks.items) |*chunk| chunk.deinit();
        self.chunks.deinit(self.allocator);
        self._tmpLineStarts.deinit(self.allocator);
    }

    pub fn acceptChunk(self: *PieceTreeBufferBuilder, chunk: []const u8) !void {
        if (chunk.len == 0) {
            return;
        }

        var content = chunk;
        if (self.chunks.items.len == 0 and self._previousCharLen == 0 and self.BOM.len == 0) {
            if (strings.startsWithUTF8BOM(content)) {
                self.BOM = strings.UTF8_BOM_CHARACTER;
                content = content[strings.UTF8_BOM_CHARACTER.len..];
            }
        }
        if (content.len == 0) return;

        const lastChar = content[content.len - 1];
        if (lastChar == '\r') {
            try self._acceptChunk1(content[0 .. content.len - 1], false);
            self._previousCharLen = 1;
            self._previousChar[0] = lastChar;
        } else {
            const chunk2 = safeUtf8Prefix(content, content.len);
            try self._acceptChunk1(chunk2, false);
            if (chunk2.len < content.len) {
                std.debug.assert(content.len - chunk2.len < 4);

                self._previousCharLen = @intCast(content.len - chunk2.len);

                for (chunk2.len..content.len) |i| {
                    self._previousChar[i - chunk2.len] = content[i];
                }
            } else {
                self._previousCharLen = 0;
            }
        }
    }

    fn _acceptChunk1(self: *PieceTreeBufferBuilder, chunk: []const u8, allowEmptyString: bool) !void {
        if (!allowEmptyString and chunk.len == 0) {
            // Nothing to do
            return;
        }

        try self._acceptChunk2(chunk);
    }

    fn _acceptChunk2(self: *PieceTreeBufferBuilder, chunk: []const u8) !void {
        const previous_char = self._getPreviousChar();
        const total_len = chunk.len + if (previous_char) |p| p.len else 0;

        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(self.allocator);
        if (total_len > 0) {
            try buffer.ensureTotalCapacityPrecise(self.allocator, total_len);
            if (previous_char) |p| {
                buffer.appendSliceAssumeCapacity(p);
            }
            buffer.appendSliceAssumeCapacity(chunk);
        }

        var lineStarts = try createLineStartsInto(self.allocator, &self._tmpLineStarts, buffer.items);
        errdefer lineStarts.deinit(self.allocator);

        const stringBuffer = StringBuffer{
            .allocator = self.allocator,
            .buffer = buffer,
            .lineStarts = lineStarts.lineStarts,
        };

        try self.chunks.append(self.allocator, stringBuffer);
        self.cr += lineStarts.cr;
        self.lf += lineStarts.lf;
        self.crlf += lineStarts.crlf;

        if (!lineStarts.isBasicASCII) {
            self.isBasicASCII = false;
            // Check the combined buffer: a multibyte RTL character or line
            // terminator can span the held-back previous-chunk bytes.
            if (!self.containsRTL) {
                self.containsRTL = strings.containsRTL(buffer.items);
            }
            if (!self.containsUnusualLineTerminators) {
                self.containsUnusualLineTerminators = strings.containsUnusualLineTerminators(buffer.items);
            }
        }
    }

    pub fn finish(self: *PieceTreeBufferBuilder, normalizeEOL: bool) !PieceTreeTextBufferFactory {
        try self._finish();
        const chunks = self.chunks;
        self.chunks = .empty;
        self._tmpLineStarts.deinit(self.allocator);
        self._tmpLineStarts = .empty;
        return PieceTreeTextBufferFactory{
            ._chunks = chunks,
            ._allocator = self.allocator,
            ._BOM = self.BOM,
            ._cr = self.cr,
            ._lf = self.lf,
            ._crlf = self.crlf,
            ._containsRTL = self.containsRTL,
            ._containsUnusualLineTerminators = self.containsUnusualLineTerminators,
            ._isBasicASCII = self.isBasicASCII,
            ._normalizeEOL = normalizeEOL,
        };
    }

    fn _getPreviousChar(self: *PieceTreeBufferBuilder) ?[]const u8 {
        if (self._previousCharLen == 0) {
            return null;
        }
        return self._previousChar[0..self._previousCharLen];
    }

    fn _finish(self: *PieceTreeBufferBuilder) !void {
        if (self.chunks.items.len == 0) {
            try self._acceptChunk1("", true);
        }

        if (self._getPreviousChar()) |previousChar| {
            // Recreate the last chunk in place: copying the StringBuffer would
            // append to (and free) the copy instead of the stored chunk.
            self._previousCharLen = 0;
            const lastChunk = &self.chunks.items[self.chunks.items.len - 1];
            try lastChunk.buffer.appendSlice(lastChunk.allocator, previousChar);

            const newLineStarts = try createLineStartsFastInto(lastChunk.allocator, &self._tmpLineStarts, self.allocator, lastChunk.buffer.items);
            lastChunk.lineStarts.deinit(lastChunk.allocator);
            lastChunk.lineStarts = newLineStarts;
            if (previousChar[0] == '\r') {
                self.cr += 1;
            }
        }
    }
};

test "PieceTreeBufferBuilder" {
    const allocator = std.testing.allocator;
    var builder = PieceTreeBufferBuilder.init(allocator);
    defer builder.deinit();

    try builder.acceptChunk("Hello");
    try builder.acceptChunk("World");

    var factory = try builder.finish(false);
    defer factory.deinit();

    var buffer = try factory.create(.LF);
    defer buffer.deinit();

    const lineContent = try buffer.getLineContent(1);
    defer lineContent.deinit();
    try std.testing.expectEqualStrings("HelloWorld", lineContent.items);
}

test "PieceTreeBufferBuilder unicode" {
    const allocator = std.testing.allocator;
    var builder = PieceTreeBufferBuilder.init(allocator);
    defer builder.deinit();

    const str = "你好世界";
    try builder.acceptChunk(str[0..5]);
    try builder.acceptChunk(str[5..]);

    var factory = try builder.finish(false);
    defer factory.deinit();

    var buffer = try factory.create(.LF);
    defer buffer.deinit();

    const lineContent = try buffer.getLineContent(1);
    defer lineContent.deinit();

    try std.testing.expectEqualStrings("你好世界", lineContent.items);
}

test "PieceTreeBufferBuilder: a trailing CR held back is re-added to the last chunk" {
    const allocator = std.testing.allocator;
    var builder = PieceTreeBufferBuilder.init(allocator);
    defer builder.deinit();
    try builder.acceptChunk("a\r");

    var factory = try builder.finish(false);
    defer factory.deinit();
    var buffer = try factory.create(.LF);
    defer buffer.deinit();

    var lines = try buffer.getLinesContent();
    defer {
        for (lines.items) |line| line.deinit();
        lines.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("a", lines.items[0].items);
    try std.testing.expectEqualStrings("", lines.items[1].items);
}

test "PieceTreeBufferBuilder: BOM preserved when first chunk holds back CR or ends after BOM" {
    const allocator = std.testing.allocator;
    {
        var builder = PieceTreeBufferBuilder.init(allocator);
        defer builder.deinit();
        try builder.acceptChunk("\xef\xbb\xbf\r");
        try builder.acceptChunk("\nabc");

        var factory = try builder.finish(true);
        defer factory.deinit();
        var buffer = try factory.create(.LF);
        defer buffer.deinit();

        try std.testing.expectEqualStrings(strings.UTF8_BOM_CHARACTER, buffer.getBOM());
        try std.testing.expectEqual(@as(usize, 2), buffer.getLineCount());
        const l2 = try buffer.getLineContent(2);
        defer l2.deinit();
        try std.testing.expectEqualStrings("abc", l2.items);
    }
    {
        var builder = PieceTreeBufferBuilder.init(allocator);
        defer builder.deinit();
        try builder.acceptChunk("\xef\xbb\xbf");
        try builder.acceptChunk("hello");

        var factory = try builder.finish(true);
        defer factory.deinit();
        var buffer = try factory.create(.LF);
        defer buffer.deinit();

        try std.testing.expectEqualStrings(strings.UTF8_BOM_CHARACTER, buffer.getBOM());
        const l1 = try buffer.getLineContent(1);
        defer l1.deinit();
        try std.testing.expectEqualStrings("hello", l1.items);
    }
}

test "PieceTreeTextBufferFactory: first line text clamps, strips CR and is single-use" {
    const allocator = std.testing.allocator;
    var builder = PieceTreeBufferBuilder.init(allocator);
    defer builder.deinit();
    try builder.acceptChunk("ab\r\ncd");

    var factory = try builder.finish(false);
    defer factory.deinit();
    try std.testing.expectEqualStrings("ab", factory.getFirstLineText(1_000_000));
    try std.testing.expectEqualStrings("a", factory.getFirstLineText(1));

    var buffer = try factory.create(.LF);
    defer buffer.deinit();
    try std.testing.expectError(error.FactoryAlreadyConsumed, factory.create(.LF));
}
