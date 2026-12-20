// Port of `src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeBase.ts`.
//
// The port uses UTF-8 byte offsets/columns instead of UTF-16 code units.
// `getCharCode` returns the byte at the offset; the codepoint helpers are the
// UTF-8-aware replacements used by the text model.
// Piece buffers are append-only and never reallocated once written (the active
// change buffer rolls over to a new chunk before exceeding capacity), so
// single-piece substrings returned as `String` from `getLineContent`,
// `getLinesContent`, and `getValueInRange` borrow directly from `_buffers`
// without heap allocation and stay valid across `insert`/`delete` (invalidated
// only by `setEOL` or `deinit`). Multi-piece lines/ranges allocate owned bytes.
const std = @import("std");
const Io = std.Io;
const rbt = @import("./rbTreeBase.zig");
const Position = @import("../../core/position.zig").Position;
const Range = @import("../../core/range.zig").Range;
const SENTINEL = rbt.SENTINEL;
const TreeNode = rbt.TreeNode;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const safeUtf8Prefix = @import("../../../../base/common/strings.zig").safeUtf8Prefix;
const safeUtf8Range = @import("../../../../base/common/strings.zig").safeUtf8Range;
const String = @import("../../../../base/common/strings.zig").String;
const EOL = @import("../../core/misc/eolCounter.zig").EOL;
const replaceEOL = @import("../../core/misc/eolCounter.zig").replaceEOL;
const eolToString = @import("../../core/misc/eolCounter.zig").eolToString;
const strings = @import("../../../../base/common/strings.zig");
const usizeSub = @import("../../../../base/common/utils.zig").usizeSub;
const usizeAdd = @import("../../../../base/common/utils.zig").usizeAdd;
const FindMatch = @import("../../model.zig").FindMatch;
const SearchData = @import("../../model.zig").SearchData;
const Searcher = @import("../textModelSearch.zig").Searcher;
const createFindMatch = @import("../textModelSearch.zig").createFindMatch;
const isValidMatch = @import("../textModelSearch.zig").isValidMatch;
const RegExp = @import("regexp").RegExp;
const re = @import("regexp");

const AverageBufferSize = 65535;

fn appendLineStarts(allocator: Allocator, lineStarts: *std.ArrayList(usize), str: []const u8, base_offset: usize) !void {
    var i: usize = 0;
    while (i < str.len) : (i += 1) {
        const chr = str[i];
        if (chr == '\r') {
            if (i + 1 < str.len and str[i + 1] == '\n') {
                try lineStarts.append(allocator, base_offset + i + 2);
                i += 1;
            } else {
                try lineStarts.append(allocator, base_offset + i + 1);
            }
        } else if (chr == '\n') {
            try lineStarts.append(allocator, base_offset + i + 1);
        }
    }
}

pub fn createLineStartsFast(allocator: Allocator, str: []const u8) !std.ArrayList(usize) {
    var r: std.ArrayList(usize) = .empty;
    errdefer r.deinit(allocator);
    try r.append(allocator, 0);
    try appendLineStarts(allocator, &r, str, 0);
    return r;
}

pub const LineStarts = struct {
    lineStarts: std.ArrayList(usize),
    cr: usize,
    lf: usize,
    crlf: usize,
    isBasicASCII: bool,

    fn deinit(self: *LineStarts, allocator: Allocator) void {
        self.lineStarts.deinit(allocator);
    }
};

pub fn createLineStarts(allocator: Allocator, str: []const u8) !LineStarts {
    var r: std.ArrayList(usize) = .empty;
    errdefer r.deinit(allocator);

    try r.append(allocator, 0);
    var rLength: usize = 1;
    var cr: usize = 0;
    var lf: usize = 0;
    var crlf: usize = 0;
    var isBasicASCII = true;

    var i: usize = 0;
    while (i < str.len) : (i += 1) {
        const chr = str[i];
        if (chr == '\r') {
            if (i + 1 < str.len and str[i + 1] == '\n') {
                // \r\n... case
                crlf += 1;
                try r.append(allocator, i + 2);
                rLength += 1;
                i += 1; // skip \n
            } else {
                cr += 1;
                // \r... case
                try r.append(allocator, i + 1);
                rLength += 1;
            }
        } else if (chr == '\n') {
            lf += 1;
            try r.append(allocator, i + 1);
            rLength += 1;
        } else {
            if (isBasicASCII) {
                if (chr != '\t' and (chr < 32 or chr > 126)) {
                    isBasicASCII = false;
                }
            }
        }
    }

    const result = LineStarts{
        .lineStarts = r,
        .cr = cr,
        .lf = lf,
        .crlf = crlf,
        .isBasicASCII = isBasicASCII,
    };

    return result;
}

const NodePosition = struct {
    // Piece Index
    node: *TreeNode,
    // remainder in current piece.
    remainder: usize,
    // node start offset in document
    nodeStartOffset: usize,
};

const BufferCursor = struct {
    // Line number in current buffer, 0-based
    line: usize,
    // Column number in current buffer, 0-based
    column: usize,
};

pub const Piece = struct {
    bufferIndex: usize,
    start: BufferCursor,
    end: BufferCursor,
    length: usize,
    lineFeedCnt: usize,
};

/// JS `String.prototype.substring` semantics: clamp to the string and swap
/// reversed offsets instead of panicking the Zig slice.
fn jsSubstring(str: []const u8, start_: usize, end_: usize) []const u8 {
    var start = @min(start_, str.len);
    var end = @min(end_, str.len);
    if (start > end) std.mem.swap(usize, &start, &end);
    return str[start..end];
}

pub const StringBuffer = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8),
    lineStarts: std.ArrayList(usize),

    pub fn init(allocator: Allocator, str: []const u8) !StringBuffer {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(allocator);
        if (str.len > 0) {
            try buffer.ensureTotalCapacityPrecise(allocator, str.len);
            buffer.appendSliceAssumeCapacity(str);
        }
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .lineStarts = try createLineStartsFast(allocator, str),
        };
    }

    pub fn initCapacity(allocator: Allocator, cap: usize) !StringBuffer {
        var buffer = try std.ArrayList(u8).initCapacity(allocator, cap);
        errdefer buffer.deinit(allocator);
        var lineStarts: std.ArrayList(usize) = .empty;
        errdefer lineStarts.deinit(allocator);
        try lineStarts.append(allocator, 0);
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .lineStarts = lineStarts,
        };
    }

    /// On success the buffer is adopted. It must use the supplied allocator.
    pub fn initFromArrayList(allocator: Allocator, buffer: std.ArrayList(u8)) !StringBuffer {
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .lineStarts = try createLineStartsFast(allocator, buffer.items),
        };
    }

    pub fn deinit(self: *StringBuffer) void {
        self.buffer.deinit(self.allocator);
        self.lineStarts.deinit(self.allocator);
    }

    pub fn length(self: *const StringBuffer) usize {
        return self.buffer.items.len;
    }

    fn charCodeAt(self: *const StringBuffer, i: usize) u8 {
        return self.buffer.items[i];
    }

    fn codepointAt(self: *const StringBuffer, i: usize) u21 {
        const range = safeUtf8Range(self.buffer.items, i, i + 1);
        return std.unicode.utf8Decode(self.buffer.items[range[0]..range[1]]) catch unreachable;
    }

    fn codepointRelativeRange(self: *const StringBuffer, i: usize) [2]isize {
        const range = safeUtf8Range(self.buffer.items, i, i + 1);
        return [2]isize{ usizeSub(range[0], i), usizeSub(range[1], i) };
    }

    fn substring(self: *const StringBuffer, start: usize, end: usize) []const u8 {
        return jsSubstring(self.buffer.items, start, end);
    }

    fn substr(self: *const StringBuffer, start: usize, len: usize) []const u8 {
        return jsSubstring(self.buffer.items, start, start +| len);
    }

    fn append(self: *StringBuffer, value: []const u8) !void {
        try self.buffer.appendSlice(value);
    }

    pub fn logInit(self: *const StringBuffer, logger: *Io.Writer) !void {
        // json stringify string
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try std.json.Stringify.value(self.buffer.items, .{}, &content.writer);
        try logger.print("StringBuffer.init(allocator, {s})", .{content.writer.buffered()});
    }
};

/// Readonly snapshot for piece tree.
///
/// The port copies `Piece` values instead of referencing live tree nodes, so
/// later edits cannot mutate a snapshot. The tree itself must outlive the
/// snapshot because piece contents are read from its buffers lazily.
pub const PieceTreeSnapshot = struct {
    allocator: Allocator,
    _pieces: ArrayList(Piece),
    _index: usize,
    _tree: *const PieceTreeBase,
    /// First read with a BOM is `BOM + first piece`; precomputed so `read`
    /// stays infallible.
    _first_read: ?std.ArrayList(u8),
    _BOM: []const u8,

    fn init(tree: *const PieceTreeBase, BOM: []const u8) !PieceTreeSnapshot {
        var pieces: ArrayList(Piece) = .empty;
        errdefer pieces.deinit(tree.allocator);

        var iter = tree.root.iterator();
        while (iter.next()) |node| {
            if (node.piece) |piece| {
                try pieces.append(tree.allocator, piece);
            }
        }

        var first_read: ?std.ArrayList(u8) = null;
        if (pieces.items.len > 0 and BOM.len > 0) {
            var joined: std.ArrayList(u8) = .empty;
            errdefer joined.deinit(tree.allocator);
            try joined.appendSlice(tree.allocator, BOM);
            try joined.appendSlice(tree.allocator, tree.getPieceContent(&pieces.items[0]));
            first_read = joined;
        }

        return .{
            .allocator = tree.allocator,
            ._pieces = pieces,
            ._index = 0,
            ._tree = tree,
            ._first_read = first_read,
            ._BOM = BOM,
        };
    }

    pub fn deinit(self: *PieceTreeSnapshot) void {
        if (self._first_read) |*first| first.deinit(self._tree.allocator);
        self._pieces.deinit(self.allocator);
    }

    pub fn read(self: *PieceTreeSnapshot) ?[]const u8 {
        if (self._pieces.items.len == 0) {
            if (self._index == 0) {
                self._index = 1;
                return self._BOM;
            }
            return null;
        }

        if (self._index >= self._pieces.items.len) {
            return null;
        }

        const index = self._index;
        self._index += 1;
        if (index == 0) {
            if (self._first_read) |*first| return first.items;
            return self._tree.getPieceContent(&self._pieces.items[0]);
        }
        return self._tree.getPieceContent(&self._pieces.items[index]);
    }
};

const CacheEntry = struct {
    node: *TreeNode,
    nodeStartOffset: usize,
    nodeStartLineNumber: ?usize,
};

const PieceTreeSearchCache = struct {
    allocator: Allocator,
    _limit: usize,
    _cache: std.ArrayList(CacheEntry),

    fn init(allocator: Allocator, limit: usize) PieceTreeSearchCache {
        return .{
            .allocator = allocator,
            ._limit = limit,
            ._cache = .empty,
        };
    }

    fn deinit(self: *const PieceTreeSearchCache) void {
        self.allocator.free(self._cache.allocatedSlice());
    }

    fn get(self: *const PieceTreeSearchCache, offset: usize) ?CacheEntry {
        const len = self._cache.items.len;
        if (len == 0) {
            return null;
        }

        var i: usize = len - 1;
        while (i >= 0) {
            const nodePos = self._cache.items[i];
            if (nodePos.nodeStartOffset <= offset and nodePos.nodeStartOffset + nodePos.node.piece.?.length >= offset) {
                return nodePos;
            }

            if (i == 0) break;
            i -= 1;
        }
        return null;
    }

    fn get2(self: *const PieceTreeSearchCache, lineNumber: usize) ?CacheEntry {
        const len = self._cache.items.len;
        if (len == 0) {
            return null;
        }

        var i: usize = len - 1;
        while (i >= 0) {
            const nodePos = self._cache.items[i];
            if (nodePos.nodeStartLineNumber) |n| {
                if (n < lineNumber and n + nodePos.node.piece.?.lineFeedCnt >= lineNumber) {
                    return nodePos;
                }
            }

            if (i == 0) break;
            i -= 1;
        }
        return null;
    }

    fn set(self: *PieceTreeSearchCache, nodePosition: CacheEntry) !void {
        if (self._cache.items.len >= self._limit) {
            _ = self._cache.orderedRemove(0);
        }
        try self._cache.append(self.allocator, nodePosition);
    }

    fn validate(self: *PieceTreeSearchCache, offset: usize) void {
        var i: usize = self._cache.items.len;
        while (i > 0) {
            i -= 1;

            const nodePos = self._cache.items[i];
            if (nodePos.node == SENTINEL or nodePos.nodeStartOffset >= offset) {
                _ = self._cache.orderedRemove(i);
            }
        }
    }

    fn reset(self: *PieceTreeSearchCache) !void {
        self._cache.clearRetainingCapacity();
    }
};

const LastVisitedLine = struct {
    lineNumber: usize = 0,
    /// Borrowed directly from an immutable chunk in `_buffers`. Only single-piece
    /// lines are cached here so overwriting `_lastVisitedLine` on a subsequent
    /// `getLineContent` call never invalidates previously returned `String` values.
    bytes: []const u8 = "",

    fn reset(self: *LastVisitedLine) void {
        self.* = .{};
    }
};

pub const PieceTreeBase = struct {
    allocator: Allocator,
    root: *TreeNode,
    _buffers: ArrayList(StringBuffer),
    /// Index of the current append-only change buffer in `_buffers`. When an
    /// append would exceed its fixed capacity, a fresh chunk is pushed to
    /// `_buffers` so already-written bytes never reallocate or move.
    _changeBufferIndex: usize,
    _lineCnt: usize,
    _length: usize,
    _EOL: EOL,
    _EOLNormalized: bool,
    _EOLLength: usize,
    _lastChangeBufferPos: BufferCursor,
    _searchCache: PieceTreeSearchCache,
    _lastVisitedLine: LastVisitedLine,

    _logger: ?*Io.Writer,

    pub fn init(allocator: Allocator, logger: ?*Io.Writer, chunks: []const StringBuffer, eol: EOL, eolNormalized: bool) !PieceTreeBase {
        var tree = PieceTreeBase{
            .allocator = allocator,
            .root = SENTINEL,
            ._buffers = .empty,
            ._changeBufferIndex = 0,
            ._lineCnt = 1,
            ._length = 0,
            ._EOL = eol,
            ._EOLNormalized = eolNormalized,
            ._EOLLength = if (eol == .CRLF) 2 else 1,
            ._lastChangeBufferPos = .{ .line = 0, .column = 0 },
            ._searchCache = PieceTreeSearchCache.init(allocator, 1),
            ._lastVisitedLine = .{},
            ._logger = logger,
        };

        if (tree._logger) |w| {
            tree.log("init(allocator, &[_]StringBuffer{{", .{});
            for (chunks) |chunk| {
                try chunk.logInit(w);
                try w.print(",\n", .{});
            }
            tree.log("}}, {s}, {s})\n", .{
                if (eol == .CRLF) ".CRLF" else ".LF",
                if (eolNormalized) "true" else "false",
            });
        }

        try tree.resetBuffers(chunks);
        return tree;
    }

    pub fn deinit(self: *PieceTreeBase) void {
        rbt.freeTree(self.allocator, self.root);
        for (self._buffers.items) |*buffer| {
            buffer.deinit();
        }
        self._buffers.deinit(self.allocator);
        self._searchCache.deinit();
    }

    fn resetBuffers(self: *PieceTreeBase, chunks: []const StringBuffer) !void {
        if (self._buffers.items.len > 0) {
            for (self._buffers.items) |*buffer| {
                buffer.deinit();
            }
            try self._buffers.resize(self.allocator, 0);
        }

        self._changeBufferIndex = 0;
        try self._buffers.append(self.allocator, try StringBuffer.init(self.allocator, ""));

        var lastNode: ?*TreeNode = null;
        for (1.., chunks) |i, chunk| {
            if (chunk.length() > 0) {
                const piece = Piece{
                    .bufferIndex = i,
                    .start = .{ .line = 0, .column = 0 },
                    .end = .{ .line = chunk.lineStarts.items.len - 1, .column = chunk.length() - chunk.lineStarts.items[chunk.lineStarts.items.len - 1] },
                    .lineFeedCnt = chunk.lineStarts.items.len - 1,
                    .length = chunk.length(),
                };
                try self._buffers.append(self.allocator, chunk);
                lastNode = try self.rbInsertRight(lastNode, piece);
            } else {
                var empty_chunk = chunk;
                empty_chunk.deinit();
            }
        }

        self.computeBufferMetadata();
    }

    fn normalizeEOL(self: *PieceTreeBase, eol: EOL) !void {
        var tempChunk: std.ArrayList(u8) = .empty;
        defer tempChunk.deinit(self.allocator);

        var chunks: ArrayList(StringBuffer) = .empty;
        defer chunks.deinit(self.allocator);

        var iter = self.root.iterator();
        while (iter.next()) |node| {
            const averageBufferSize = AverageBufferSize;
            const min = averageBufferSize - @divFloor(averageBufferSize, 3);
            const max = min * 2;

            const str = self.getNodeContent(node);

            if (tempChunk.items.len <= min or tempChunk.items.len + str.len < max) {
                try tempChunk.appendSlice(self.allocator, str);
            } else {
                // flush anyways
                try replaceEOL(self.allocator, &tempChunk, eol);
                try chunks.append(self.allocator, try StringBuffer.init(self.allocator, tempChunk.items));
                try tempChunk.replaceRange(self.allocator, 0, tempChunk.items.len, str);
            }
        }

        if (tempChunk.items.len > 0) {
            try replaceEOL(self.allocator, &tempChunk, eol);
            try chunks.append(self.allocator, try StringBuffer.init(self.allocator, tempChunk.items));
        }

        rbt.freeTree(self.allocator, self.root);
        self.root = SENTINEL;
        self._lineCnt = 1;
        self._EOL = eol;
        self._EOLNormalized = true;
        self._EOLLength = if (eol == .CRLF) 2 else 1;
        try self._searchCache.reset();
        self._lastVisitedLine.reset();
        // Upstream `create()` starts from a fresh tree state; without this the
        // next insert uses a cursor from the previous document.
        self._lastChangeBufferPos = .{ .line = 0, .column = 0 };
        try self.resetBuffers(chunks.items);
    }

    fn rbDelete(self: *PieceTreeBase, node: *TreeNode) void {
        self.root = rbt.rbDelete(self.root, node);
        self.allocator.destroy(node);
    }

    pub fn getEOL(self: *const PieceTreeBase) []const u8 {
        return eolToString(self._EOL);
    }

    pub fn log(self: *const PieceTreeBase, comptime format: []const u8, args: anytype) void {
        if (self._logger) |logger| {
            logger.print(format, args) catch {};
        }
    }

    pub fn setEOL(self: *PieceTreeBase, eol: EOL) !void {
        self.log("setEOL({s})\n", .{if (eol == .CRLF) ".CRLF" else ".LF"});

        self._EOL = eol;
        try self.normalizeEOL(self._EOL);
    }

    pub fn createSnapshot(self: *const PieceTreeBase, BOM: []const u8) !PieceTreeSnapshot {
        return try PieceTreeSnapshot.init(self, BOM);
    }

    pub fn equal(self: *const PieceTreeBase, other: *const PieceTreeBase) !bool {
        if (self.getLength() != other.getLength()) {
            return false;
        }
        if (self.getLineCount() != other.getLineCount()) {
            return false;
        }

        var offset: usize = 0;
        var ret = true;

        var iter = self.root.iterator();
        while (iter.next()) |node| {
            if (node == SENTINEL) {
                continue;
            }

            const str = self.getNodeContent(node);
            if (str.len == 0) continue;
            const startPosition = other.nodeAt(offset) orelse return false;
            var x = startPosition.node;
            var rem = startPosition.remainder;
            var remaining = str;
            while (remaining.len > 0) {
                if (x == SENTINEL) {
                    ret = false;
                    break;
                }
                const piece = x.piece.?;
                const avail = piece.length - rem;
                if (avail == 0) {
                    x = x.next();
                    rem = 0;
                    continue;
                }
                const chunk_len = @min(remaining.len, avail);
                const buf = other._buffers.items[piece.bufferIndex];
                const stOffset = other.offsetInBuffer(piece.bufferIndex, piece.start) + rem;
                if (!std.mem.eql(u8, remaining[0..chunk_len], buf.buffer.items[stOffset .. stOffset + chunk_len])) {
                    ret = false;
                    break;
                }
                remaining = remaining[chunk_len..];
                rem += chunk_len;
                if (rem == piece.length) {
                    x = x.next();
                    rem = 0;
                }
            }
            if (!ret) break;
            offset += str.len;
        }

        return ret;
    }

    pub fn getOffsetAt(self: *const PieceTreeBase, lineNumber: usize, column: usize) usize {
        var leftLen: usize = 0; // inorder

        var x = self.root;
        var line = lineNumber;

        while (x != SENTINEL) {
            const piece = x.piece.?;
            if (x.left != SENTINEL and x.lf_left + 1 >= line) {
                x = x.left;
            } else if (x.lf_left + piece.lineFeedCnt + 1 >= line) {
                leftLen += x.size_left;
                // lineNumber >= 2
                const accumualtedValInCurrentIndex = if (line < x.lf_left + 2)
                    0
                else
                    self.getAccumulatedValue(x, line - x.lf_left - 2);
                leftLen += accumualtedValInCurrentIndex + column - 1;
                break;
            } else {
                line -= x.lf_left + piece.lineFeedCnt;
                leftLen += x.size_left + piece.length;
                x = x.right;
            }
        }

        return leftLen;
    }

    pub fn getPositionAt(self: *const PieceTreeBase, off: usize) Position {
        var offset = off;
        offset = @max(0, offset);

        var x = self.root;
        var lfCnt: usize = 0;
        const originalOffset = offset;

        while (x != SENTINEL) {
            const piece = x.piece.?;
            if (x.size_left != 0 and x.size_left >= offset) {
                x = x.left;
            } else if (x.size_left + piece.length >= offset) {
                const out = self.getIndexOf(x, offset - x.size_left);

                lfCnt += x.lf_left + out.index;

                if (out.index == 0) {
                    const lineStartOffset = self.getOffsetAt(lfCnt + 1, 1);
                    const column = originalOffset - lineStartOffset;
                    return Position.create(lfCnt + 1, column + 1);
                }

                return Position.create(lfCnt + 1, out.remainder + 1);
            } else {
                offset -= x.size_left + piece.length;
                lfCnt += x.lf_left + piece.lineFeedCnt;

                if (x.right == SENTINEL) {
                    // last node
                    const lineStartOffset = self.getOffsetAt(lfCnt + 1, 1);
                    const column = originalOffset - offset - lineStartOffset;
                    return Position.create(lfCnt + 1, column + 1);
                } else {
                    x = x.right;
                }
            }
        }

        return Position.create(1, 1);
    }

    pub fn getValueInRange(self: *const PieceTreeBase, range: Range, eol_: ?EOL) !String {
        self.log("getValueInRange({d}, {d}, {d}, {d}, {s})\n", .{ range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn, if (eol_) |eol| if (eol == .CRLF) ".CRLF" else ".LF" else "null" });

        if (range.startLineNumber == range.endLineNumber and range.startColumn == range.endColumn) {
            return String.Empty;
        }

        const startPosition = self.nodeAtPosition(range.startLineNumber, range.startColumn).?;
        const endPosition = self.nodeAtPosition(range.endLineNumber, range.endColumn).?;

        var value = try self.getValueInRange2(startPosition, endPosition);
        if (eol_) |eol| {
            // Single-line ranges contain no line endings, so no EOL conversion is needed.
            if (range.startLineNumber != range.endLineNumber and (eol != self._EOL or !self._EOLNormalized)) {
                errdefer value.deinit();
                var owned = try value.toArrayList(self.allocator);
                errdefer owned.deinit(self.allocator);
                try replaceEOL(self.allocator, &owned, eol);
                return String.initOwned(self.allocator, owned);
            }
        }
        return value;
    }

    pub fn getValueInRange2(self: *const PieceTreeBase, startPosition: NodePosition, endPosition: NodePosition) !String {
        if (startPosition.node == endPosition.node) {
            const node = startPosition.node;
            const buffer = self._buffers.items[node.piece.?.bufferIndex];
            const startOffset = self.offsetInBuffer(node.piece.?.bufferIndex, node.piece.?.start);
            return String.initBorrowed(buffer.substring(startOffset + startPosition.remainder, startOffset + endPosition.remainder));
        }

        // Precompute exact byte length so the multi-piece join does a single allocation.
        var total_len: usize = startPosition.node.piece.?.length - startPosition.remainder;
        {
            var scan = startPosition.node.next();
            while (scan != SENTINEL) {
                if (scan == endPosition.node) {
                    total_len += endPosition.remainder;
                    break;
                }
                total_len += scan.piece.?.length;
                scan = scan.next();
            }
        }

        var ret = try std.ArrayList(u8).initCapacity(self.allocator, total_len);
        errdefer ret.deinit(self.allocator);

        var x = startPosition.node;
        var piece = x.piece.?;
        const buffer = self._buffers.items[piece.bufferIndex];
        const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
        ret.appendSliceAssumeCapacity(buffer.substring(startOffset + startPosition.remainder, startOffset + piece.length));

        x = x.next();
        while (x != SENTINEL) {
            piece = x.piece.?;
            const buf = self._buffers.items[piece.bufferIndex];
            const stOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);

            if (x == endPosition.node) {
                ret.appendSliceAssumeCapacity(buf.substring(stOffset, stOffset + endPosition.remainder));
                break;
            } else {
                ret.appendSliceAssumeCapacity(buf.substr(stOffset, piece.length));
            }

            x = x.next();
        }

        return String.initOwned(self.allocator, ret);
    }

    const PendingLine = struct {
        allocator: Allocator,
        borrowed: ?[]const u8 = null,
        owned: std.ArrayList(u8),

        fn init(allocator: Allocator) PendingLine {
            return .{ .allocator = allocator, .owned = .empty };
        }

        fn deinit(self: *PendingLine) void {
            self.owned.deinit(self.allocator);
        }

        fn append(self: *PendingLine, slice: []const u8) !void {
            if (slice.len == 0) return;
            if (self.owned.items.len > 0) {
                try self.owned.appendSlice(self.allocator, slice);
                return;
            }
            if (self.borrowed) |prev| {
                try self.owned.ensureTotalCapacity(self.allocator, prev.len + slice.len);
                self.owned.appendSliceAssumeCapacity(prev);
                self.owned.appendSliceAssumeCapacity(slice);
                self.borrowed = null;
            } else {
                self.borrowed = slice;
            }
        }

        fn finish(self: *PendingLine) String {
            if (self.owned.capacity > 0) {
                const str = String.initOwned(self.allocator, self.owned);
                self.owned = .empty;
                self.borrowed = null;
                return str;
            }
            if (self.borrowed) |slice| {
                self.borrowed = null;
                return String.initBorrowed(slice);
            }
            return String.Empty;
        }

        fn restore(self: *PendingLine, str: String) void {
            self.owned.deinit(self.allocator);
            if (str.allocator) |alloc| {
                self.allocator = alloc;
                self.owned = .empty;
                self.owned.items = @constCast(str.items);
                self.owned.capacity = str.capacity;
                self.borrowed = null;
            } else {
                self.owned = .empty;
                self.borrowed = if (str.items.len > 0) str.items else null;
            }
        }
    };

    pub fn getLinesContent(self: *const PieceTreeBase) !ArrayList(String) {
        var lines = try ArrayList(String).initCapacity(self.allocator, self._lineCnt);
        errdefer {
            for (lines.items) |line| line.deinit();
            lines.deinit(self.allocator);
        }

        var currentLine = PendingLine.init(self.allocator);
        defer currentLine.deinit();

        var danglingCR = false;

        var iter = self.root.iterator();
        while (iter.next()) |node| {
            if (node == SENTINEL) {
                continue;
            }

            const piece = node.piece.?;
            var pieceLength = piece.length;
            if (pieceLength == 0) {
                continue;
            }

            const buffer = self._buffers.items[piece.bufferIndex];
            const lineStarts = buffer.lineStarts.items;

            const pieceStartLine = piece.start.line;
            const pieceEndLine = piece.end.line;
            var pieceStartOffset = lineStarts[pieceStartLine] + piece.start.column;

            if (danglingCR) {
                if (buffer.charCodeAt(pieceStartOffset) == '\n') {
                    // pretend the \n was in the previous piece.
                    pieceStartOffset += 1;
                    pieceLength -= 1;
                }
                try lines.append(self.allocator, currentLine.finish());
                danglingCR = false;
                if (pieceLength == 0) {
                    continue;
                }
            }

            if (pieceStartLine == pieceEndLine) {
                // this piece has no new lines
                if (!self._EOLNormalized and buffer.charCodeAt(pieceStartOffset + pieceLength - 1) == '\r') {
                    danglingCR = true;
                    try currentLine.append(buffer.substr(pieceStartOffset, pieceLength - 1));
                } else {
                    try currentLine.append(buffer.substr(pieceStartOffset, pieceLength));
                }
                continue;
            }

            // add the text before the first line start in this piece
            try currentLine.append(if (self._EOLNormalized) buffer.substring(pieceStartOffset, @max(pieceStartOffset, lineStarts[pieceStartLine + 1] - self._EOLLength)) else sliceLineFeeds(buffer.substring(pieceStartOffset, lineStarts[pieceStartLine + 1])));
            try lines.append(self.allocator, currentLine.finish());

            for (pieceStartLine + 1..pieceEndLine) |line| {
                const slice = if (self._EOLNormalized) buffer.substring(lineStarts[line], lineStarts[line + 1] - self._EOLLength) else sliceLineFeeds(buffer.substring(lineStarts[line], lineStarts[line + 1]));
                try lines.append(self.allocator, String.initBorrowed(slice));
            }

            if (!self._EOLNormalized and buffer.charCodeAt(lineStarts[pieceEndLine] + piece.end.column - 1) == '\r') {
                danglingCR = true;
                if (piece.end.column == 0) {
                    // The last line ended with a \r, let's undo the push, it will be pushed by next iteration
                    if (lines.pop()) |prev_line| {
                        currentLine.restore(prev_line);
                    }
                } else {
                    try currentLine.append(buffer.substr(lineStarts[pieceEndLine], piece.end.column - 1));
                }
            } else {
                try currentLine.append(buffer.substr(lineStarts[pieceEndLine], piece.end.column));
            }
        }

        if (danglingCR) {
            try lines.append(self.allocator, currentLine.finish());
        }

        try lines.append(self.allocator, currentLine.finish());
        return lines;
    }

    pub fn getLength(self: *const PieceTreeBase) usize {
        return self._length;
    }

    pub fn getLineCount(self: *const PieceTreeBase) usize {
        return self._lineCnt;
    }

    pub fn getLineContent(self: *PieceTreeBase, lineNumber: usize) !String {
        if (self._lastVisitedLine.lineNumber == lineNumber) {
            return String.initBorrowed(self._lastVisitedLine.bytes);
        }

        const endOffset = if (self._EOLNormalized and lineNumber != self._lineCnt) self._EOLLength else 0;
        var raw = try self.getLineRawContent(lineNumber, endOffset);
        if (!self._EOLNormalized and lineNumber != self._lineCnt) {
            raw.items = raw.items[0 .. raw.items.len - getEOLLength(raw.items)];
        }
        if (!raw.isOwned()) {
            self._lastVisitedLine = .{ .lineNumber = lineNumber, .bytes = raw.items };
        }
        return raw;
    }

    const BufferIndexOffset = struct {
        bufferIndex: usize,
        offset: usize,

        fn init(bufferIndex: usize, offset: usize) BufferIndexOffset {
            return BufferIndexOffset{
                .bufferIndex = bufferIndex,
                .offset = offset,
            };
        }
    };

    fn _nodePositionToBufferOffset(self: *const PieceTreeBase, nodePos: NodePosition) ?BufferIndexOffset {
        if (nodePos.remainder == nodePos.node.piece.?.length) {
            // the char we want to fetch is at the head of next node.
            const matchingNode = nodePos.node.next();
            if (matchingNode == SENTINEL) {
                return null;
            }

            const piece = matchingNode.piece.?;
            const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
            return .init(piece.bufferIndex, startOffset);
        } else {
            const piece = nodePos.node.piece.?;
            const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
            const targetOffset = startOffset + nodePos.remainder;
            return .init(piece.bufferIndex, targetOffset);
        }
    }

    fn _getCharCode(self: *const PieceTreeBase, nodePos: NodePosition) u8 {
        if (self._nodePositionToBufferOffset(nodePos)) |res| {
            const buffer = self._buffers.items[res.bufferIndex];
            return buffer.charCodeAt(res.offset);
        } else {
            return 0;
        }
    }

    fn _getCodepoint(self: *const PieceTreeBase, nodePos: NodePosition) u21 {
        if (self._nodePositionToBufferOffset(nodePos)) |res| {
            const buffer = self._buffers.items[res.bufferIndex];
            return buffer.codepointAt(res.offset);
        } else {
            return 0;
        }
    }

    fn _getCodepointRelativeRange(self: *const PieceTreeBase, nodePos: NodePosition) [2]isize {
        if (self._nodePositionToBufferOffset(nodePos)) |res| {
            const buffer = self._buffers.items[res.bufferIndex];
            return buffer.codepointRelativeRange(res.offset);
        } else {
            return [2]isize{ 0, 0 };
        }
    }

    pub fn getLineCharCode(self: *const PieceTreeBase, lineNumber: usize, index: usize) u8 {
        const nodePos = self.nodeAtPosition(lineNumber, index + 1).?;
        return self._getCharCode(nodePos);
    }

    pub fn getLineCodepoint(self: *const PieceTreeBase, lineNumber: usize, index: usize) u21 {
        const nodePos = self.nodeAtPosition(lineNumber, index + 1).?;
        return self._getCodepoint(nodePos);
    }

    pub fn getLineCodepointRange(self: *const PieceTreeBase, lineNumber: usize, index: usize) [2]usize {
        // At or past the end of the line there is no codepoint to expand.
        // Returning [index, index + 1] here used to turn a valid line-end
        // position into an invalid column one past the end.
        if (index >= self.getLineLength(lineNumber)) {
            return [2]usize{ index, index };
        }
        const nodePos = self.nodeAtPosition(lineNumber, index + 1).?;
        const range = self._getCodepointRelativeRange(nodePos);
        return [2]usize{ usizeAdd(index, range[0]), usizeAdd(index, range[1]) };
    }

    pub fn getLineLength(self: *const PieceTreeBase, lineNumber: usize) usize {
        const lineCnt = self.getLineCount();
        if (lineNumber > lineCnt) {
            return 0;
        }

        if (lineNumber == lineCnt) {
            const startOffset = self.getOffsetAt(lineNumber, 1);
            return self.getLength() - startOffset;
        }
        return self.getOffsetAt(lineNumber + 1, 1) - self.getOffsetAt(lineNumber, 1) - self._EOLLength;
    }

    pub fn getCharCode(self: *const PieceTreeBase, offset: usize) u8 {
        const nodePos = self.nodeAt(offset) orelse return 0;
        return self._getCharCode(nodePos);
    }

    pub fn getNearestChunk(self: *const PieceTreeBase, offset: usize) []const u8 {
        const nodePos = self.nodeAt(offset) orelse return "";
        if (nodePos.remainder == nodePos.node.piece.?.length) {
            // the offset is at the head of next node.
            const matchingNode = nodePos.node.next();
            if (matchingNode == SENTINEL) {
                return "";
            }

            const piece = matchingNode.piece.?;
            const buffer = self._buffers.items[piece.bufferIndex];
            const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
            return buffer.substring(startOffset, startOffset + piece.length);
        } else {
            const piece = nodePos.node.piece.?;
            const buffer = self._buffers.items[piece.bufferIndex];
            const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
            const targetOffset = startOffset + nodePos.remainder;
            const targetEnd = startOffset + piece.length;
            return buffer.substring(targetOffset, targetEnd);
        }
    }

    pub fn findMatchesInNode(
        self: *const PieceTreeBase,
        node: *TreeNode,
        startLineNumber: usize,
        startColumn: usize,
        startCursor: BufferCursor,
        endCursor: BufferCursor,
        searchData: SearchData,
        captureMatches: bool,
        limitResultCount: usize,
        result: *std.ArrayList(FindMatch),
    ) !void {
        const piece = node.piece.?;
        const buffer = self._buffers.items[piece.bufferIndex];
        const startOffsetInBuffer = self.offsetInBuffer(piece.bufferIndex, piece.start);
        const start = self.offsetInBuffer(piece.bufferIndex, startCursor);
        const end = self.offsetInBuffer(piece.bufferIndex, endCursor);

        // Reset regex to search from the beginning
        var offsetInBufferBase: usize = 0;

        var searcher = Searcher.init(searchData.wordSeparators, &searchData.regex, undefined, 0);
        if (searcher.wordSeparators != null) {
            offsetInBufferBase = start;
            searcher.reset(buffer.substring(start, end), 0);
        } else {
            offsetInBufferBase = 0;
            searcher.reset(buffer.buffer.items, start);
        }

        while (searcher.next()) |m| {
            const index = m.index();
            if (offsetInBufferBase + index >= end) {
                break;
            }
            const mLength = m.length();
            const cursor = self.positionInBuffer(node, offsetInBufferBase + index - startOffsetInBuffer);
            const lineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, startCursor, cursor);
            const retStartColumn = if (cursor.line == startCursor.line) cursor.column + startColumn - startCursor.column else cursor.column + 1;
            const retEndColumn = retStartColumn + mLength;
            const range = Range.init(startLineNumber + lineFeedCnt, retStartColumn, startLineNumber + lineFeedCnt, retEndColumn);
            try result.ensureUnusedCapacity(self.allocator, 1);
            result.appendAssumeCapacity(try createFindMatch(self.allocator, range, m, captureMatches));

            if (offsetInBufferBase + index + mLength >= end) {
                break;
            }
            if (result.items.len >= limitResultCount) {
                break;
            }
        }
    }

    pub fn findMatchesLineByLine(self: *PieceTreeBase, searchRange: Range, searchData: SearchData, captureMatches: bool, limitResultCount: usize) !std.ArrayList(FindMatch) {
        var result: std.ArrayList(FindMatch) = .empty;
        errdefer FindMatch.freeList(&result, self.allocator);

        const startPosition_ = self.nodeAtPosition(searchRange.startLineNumber, searchRange.startColumn);
        if (startPosition_ == null) {
            return result;
        }
        const endPosition_ = self.nodeAtPosition(searchRange.endLineNumber, searchRange.endColumn);
        if (endPosition_ == null) {
            return result;
        }
        var startPosition = startPosition_.?;
        const endPosition = endPosition_.?;
        var start = self.positionInBuffer(startPosition.node, startPosition.remainder);
        const end = self.positionInBuffer(endPosition.node, endPosition.remainder);

        if (startPosition.node == endPosition.node) {
            try self.findMatchesInNode(startPosition.node, searchRange.startLineNumber, searchRange.startColumn, start, end, searchData, captureMatches, limitResultCount, &result);
            return result;
        }

        var startLineNumber = searchRange.startLineNumber;

        var currentNode = startPosition.node;
        while (currentNode != endPosition.node) {
            const piece = currentNode.piece.?;
            const lineBreakCnt = self.getLineFeedCnt(piece.bufferIndex, start, piece.end);

            if (lineBreakCnt >= 1) {
                // last line break position
                const lineStarts = self._buffers.items[piece.bufferIndex].lineStarts;
                const startOffsetInBuffer = self.offsetInBuffer(piece.bufferIndex, piece.start);
                const nextLineStartOffset = lineStarts.items[start.line + lineBreakCnt];
                const startColumn = if (startLineNumber == searchRange.startLineNumber) searchRange.startColumn else 1;
                try self.findMatchesInNode(currentNode, startLineNumber, startColumn, start, self.positionInBuffer(currentNode, nextLineStartOffset - startOffsetInBuffer), searchData, captureMatches, limitResultCount, &result);

                if (result.items.len >= limitResultCount) {
                    return result;
                }

                startLineNumber += lineBreakCnt;
            }

            const startColumn = if (startLineNumber == searchRange.startLineNumber) searchRange.startColumn - 1 else 0;
            // search for the remaining content
            if (startLineNumber == searchRange.endLineNumber) {
                const lineContent = try self.getLineContent(startLineNumber);
                defer lineContent.deinit();
                const text = jsSubstring(lineContent.items, startColumn, searchRange.endColumn -| 1);
                try _findMatchesInLine(self.allocator, searchData, text, searchRange.endLineNumber, startColumn, &result, captureMatches, limitResultCount);
                return result;
            }

            const lineContent = try self.getLineContent(startLineNumber);
            defer lineContent.deinit();
            const text = jsSubstring(lineContent.items, startColumn, lineContent.items.len);
            try _findMatchesInLine(self.allocator, searchData, text, startLineNumber, startColumn, &result, captureMatches, limitResultCount);

            if (result.items.len >= limitResultCount) {
                return result;
            }

            startLineNumber += 1;
            startPosition = self.nodeAtPosition(startLineNumber, 1).?;
            currentNode = startPosition.node;
            start = self.positionInBuffer(startPosition.node, startPosition.remainder);
        }

        if (startLineNumber == searchRange.endLineNumber) {
            const startColumn = if (startLineNumber == searchRange.startLineNumber) searchRange.startColumn - 1 else 0;
            const lineContent = try self.getLineContent(startLineNumber);
            defer lineContent.deinit();
            const text = jsSubstring(lineContent.items, startColumn, searchRange.endColumn -| 1);
            try _findMatchesInLine(self.allocator, searchData, text, searchRange.endLineNumber, startColumn, &result, captureMatches, limitResultCount);
            return result;
        }

        const startColumn = if (startLineNumber == searchRange.startLineNumber) searchRange.startColumn else 1;
        try self.findMatchesInNode(endPosition.node, startLineNumber, startColumn, start, end, searchData, captureMatches, limitResultCount, &result);
        return result;
    }

    fn _findMatchesInLine(allocator: Allocator, searchData: SearchData, text: []const u8, lineNumber: usize, deltaOffset: usize, result: *std.ArrayList(FindMatch), captureMatches: bool, limitResultCount: usize) !void {
        if (!captureMatches) {
            if (searchData.simpleSearch) |searchString| {
                const searchStringLen = searchString.len;
                const textLength = text.len;

                var lastMatchIndex: usize = 0;
                while (true) {
                    if (std.mem.indexOf(u8, text[lastMatchIndex..], searchString)) |index| {
                        lastMatchIndex = lastMatchIndex + index + searchStringLen;
                    } else {
                        break;
                    }

                    if (searchData.wordSeparators == null or isValidMatch(searchData.wordSeparators.?, text, textLength, lastMatchIndex - searchStringLen, searchStringLen)) {
                        try result.append(allocator, FindMatch.init(Range.init(lineNumber, lastMatchIndex - searchStringLen + 1 + deltaOffset, lineNumber, lastMatchIndex + 1 + deltaOffset), null));
                        if (result.items.len >= limitResultCount) {
                            return;
                        }
                    }
                }
                return;
            }
        }

        var searcher = Searcher.init(searchData.wordSeparators, &searchData.regex, text, 0);

        while (searcher.next()) |m| {
            const index = m.index();
            const mLength = m.length();
            try result.ensureUnusedCapacity(allocator, 1);
            result.appendAssumeCapacity(try createFindMatch(allocator, Range.init(lineNumber, index + 1 + deltaOffset, lineNumber, index + 1 + mLength + deltaOffset), m, captureMatches));
            if (result.items.len >= limitResultCount) {
                return;
            }
        }
        return;
    }

    // #region Piece Table
    pub fn insert(self: *PieceTreeBase, offset: usize, value: []const u8, eolNormalized: bool) !void {
        if (self._logger != null) {
            const escaped = try strings.escapeNewLine(value, self.allocator);
            defer self.allocator.free(escaped);
            self.log("insert({d}, \"{s}\", {s})\n", .{ offset, escaped, if (eolNormalized) "true" else "false" });
        }

        self._EOLNormalized = self._EOLNormalized and eolNormalized;
        self._lastVisitedLine.reset();
        // Search-cache entries hold raw node pointers. Unlike the upstream
        // garbage-collected port, deleting a node frees it, so invalidate the
        // cache around every structural edit.
        try self._searchCache.reset();
        defer self._searchCache.reset() catch {};

        if (self.root != SENTINEL) {
            const n = self.nodeAt(offset) orelse return error.InvalidOffset;
            const node = n.node;
            const remainder = n.remainder;
            const nodeStartOffset = n.nodeStartOffset;
            const piece = node.piece.?;

            const bufferIndex = piece.bufferIndex;
            const insertPosInBuffer = self.positionInBuffer(node, remainder);
            const active_change_buf = &self._buffers.items[self._changeBufferIndex];
            if (piece.bufferIndex == self._changeBufferIndex and
                piece.end.line == self._lastChangeBufferPos.line and
                piece.end.column == self._lastChangeBufferPos.column and
                (nodeStartOffset + piece.length == offset) and
                value.len < AverageBufferSize and
                active_change_buf.length() + value.len + 1 <= active_change_buf.buffer.capacity)
            {
                // changed buffer
                try self.appendToNode(node, value);
                self.computeBufferMetadata();
                return;
            }

            if (nodeStartOffset == offset) {
                try self.insertContentToNodeLeft(value, node);
                self._searchCache.validate(offset);
            } else if (nodeStartOffset + node.piece.?.length > offset) {
                var appendLF = false;
                var prependCR = false;

                // we are inserting into the middle of a node.
                var node_to_del: ?*TreeNode = null;

                var newRightPiece: Piece = .{
                    .bufferIndex = piece.bufferIndex,
                    .start = insertPosInBuffer,
                    .end = piece.end,
                    .lineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, insertPosInBuffer, piece.end),
                    .length = self.offsetInBuffer(bufferIndex, piece.end) - self.offsetInBuffer(bufferIndex, insertPosInBuffer),
                };

                if (self.shouldCheckCRLF() and strEndWithCR(value)) {
                    const headOfRight = self.nodeCharCodeAt(node, remainder);

                    if (headOfRight == '\n') { // \n
                        const newStart: BufferCursor = .{ .line = newRightPiece.start.line + 1, .column = 0 };
                        newRightPiece = .{
                            .bufferIndex = newRightPiece.bufferIndex,
                            .start = newStart,
                            .end = newRightPiece.end,
                            .lineFeedCnt = self.getLineFeedCnt(newRightPiece.bufferIndex, newStart, newRightPiece.end),
                            .length = newRightPiece.length - 1,
                        };

                        appendLF = true;
                    }
                }

                // reuse node for content before insertion point.
                if (self.shouldCheckCRLF() and strStartWithLF(value)) {
                    const tailOfLeft = self.nodeCharCodeAt(node, remainder - 1);
                    if (tailOfLeft == '\r') {
                        const previousPos = self.positionInBuffer(node, remainder - 1);
                        self.deleteNodeTail(node, previousPos);

                        prependCR = true;

                        if (node.piece.?.length == 0) {
                            node_to_del = node;
                        }
                    } else {
                        self.deleteNodeTail(node, insertPosInBuffer);
                    }
                } else {
                    self.deleteNodeTail(node, insertPosInBuffer);
                }

                var val = value;
                if (prependCR or appendLF) {
                    const val_len: usize = value.len + (if (prependCR) @as(usize, 1) else 0) + (if (appendLF) @as(usize, 1) else 0);
                    var tmp = try self.allocator.alloc(u8, val_len);
                    if (prependCR) {
                        tmp[0] = '\r';
                    }
                    std.mem.copyForwards(u8, tmp[if (prependCR) 1 else 0..], value);
                    if (appendLF) {
                        tmp[val_len - 1] = '\n';
                    }
                    val = tmp;
                }
                defer {
                    if (prependCR or appendLF) {
                        self.allocator.free(val);
                    }
                }

                if (newRightPiece.length > 0) {
                    _ = try self.rbInsertRight(node, newRightPiece);
                }

                if (val.len <= AverageBufferSize) {
                    const newPiece = try self.createNewPiece(val);
                    _ = try self.rbInsertRight(node, newPiece);
                } else {
                    var newPieces: ArrayList(Piece) = try self.createNewPieces(val);
                    defer newPieces.deinit(self.allocator);

                    var tmpNode = node;
                    for (0..newPieces.items.len) |k| {
                        tmpNode = try self.rbInsertRight(tmpNode, newPieces.items[k]);
                    }
                }
                if (node_to_del) |del| self.rbDelete(del);
            } else {
                try self.insertContentToNodeRight(value, node);
            }
        } else {
            // insert new node
            if (value.len <= AverageBufferSize) {
                const piece = try self.createNewPiece(value);
                _ = try self.rbInsertLeft(null, piece);
            } else {
                var pieces = try self.createNewPieces(value);
                defer pieces.deinit(self.allocator);
                var node = try self.rbInsertLeft(null, pieces.items[0]);

                for (1..pieces.items.len) |k| {
                    node = try self.rbInsertRight(node, pieces.items[k]);
                }
            }
        }

        // todo, this is too brutal. Total line feed count should be updated the same way as lf_left.
        self.computeBufferMetadata();
    }

    pub fn delete(self: *PieceTreeBase, offset: usize, cnt: usize) !void {
        self.log("delete({d}, {d})\n", .{ offset, cnt });

        self._lastVisitedLine.reset();
        try self._searchCache.reset();
        defer self._searchCache.reset() catch {};

        if (cnt <= 0 or self.root == SENTINEL) {
            return;
        }

        const startPosition = self.nodeAt(offset) orelse return error.InvalidOffset;
        const endPosition = self.nodeAt(offset + cnt) orelse return error.InvalidOffset;
        const startNode = startPosition.node;
        const endNode = endPosition.node;

        if (startNode == endNode) {
            const startSplitPosInBuffer = self.positionInBuffer(startNode, startPosition.remainder);
            const endSplitPosInBuffer = self.positionInBuffer(startNode, endPosition.remainder);

            if (startPosition.nodeStartOffset == offset) {
                if (cnt == startNode.piece.?.length) { // delete node
                    const next = startNode.next();
                    self.rbDelete(startNode);
                    try self.validateCRLFWithPrevNode(next);
                    self.computeBufferMetadata();
                    return;
                }
                self.deleteNodeHead(startNode, endSplitPosInBuffer);
                self._searchCache.validate(offset);
                try self.validateCRLFWithPrevNode(startNode);
                self.computeBufferMetadata();
                return;
            }

            if (startPosition.nodeStartOffset + startNode.piece.?.length == offset + cnt) {
                self.deleteNodeTail(startNode, startSplitPosInBuffer);
                try self.validateCRLFWithNextNode(startNode);
                self.computeBufferMetadata();
                return;
            }

            // delete content in the middle, self node will be splitted to nodes
            try self.shrinkNode(startNode, startSplitPosInBuffer, endSplitPosInBuffer);
            self.computeBufferMetadata();
            return;
        }

        var nodesToDel: ArrayList(*TreeNode) = .empty;
        defer nodesToDel.deinit(self.allocator);

        const startSplitPosInBuffer = self.positionInBuffer(startNode, startPosition.remainder);
        self.deleteNodeTail(startNode, startSplitPosInBuffer);
        self._searchCache.validate(offset);
        if (startNode.piece.?.length == 0) {
            try nodesToDel.append(self.allocator, startNode);
        }

        // update last touched node
        const endSplitPosInBuffer = self.positionInBuffer(endNode, endPosition.remainder);
        self.deleteNodeHead(endNode, endSplitPosInBuffer);
        if (endNode.piece.?.length == 0) {
            try nodesToDel.append(self.allocator, endNode);
        }

        // delete nodes in between
        var node = startNode.next();
        while (node != SENTINEL and node != endNode) {
            try nodesToDel.append(self.allocator, node);
            node = node.next();
        }

        const prev = if (startNode.piece.?.length == 0) startNode.prev() else startNode;
        self.deleteNodes(nodesToDel.items);
        try self.validateCRLFWithNextNode(prev);
        self.computeBufferMetadata();
    }

    fn insertContentToNodeLeft(self: *PieceTreeBase, value: []const u8, node: *TreeNode) !void {
        // we are inserting content to the beginning of node
        var node_to_del: ?*TreeNode = null;
        var owned_val: std.ArrayList(u8) = .empty;
        defer owned_val.deinit(self.allocator);
        var val: []const u8 = value;

        if (self.shouldCheckCRLF() and strEndWithCR(value) and self.startWithLF(node)) {
            // move `\n` to new node.
            const piece = node.piece.?;
            const newStart: BufferCursor = .{ .line = piece.start.line + 1, .column = 0 };
            const nPiece: Piece = .{
                .bufferIndex = piece.bufferIndex,
                .start = newStart,
                .end = piece.end,
                .lineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, newStart, piece.end),
                .length = piece.length - 1,
            };

            node.piece = nPiece;

            try owned_val.ensureTotalCapacityPrecise(self.allocator, value.len + 1);
            owned_val.appendSliceAssumeCapacity(value);
            owned_val.appendAssumeCapacity('\n');
            val = owned_val.items;
            self.updateTreeMetadata(node, -1, -1);

            if (node.piece.?.length == 0) {
                node_to_del = node;
            }
        }

        var newNode: *TreeNode = undefined;
        if (val.len <= AverageBufferSize) {
            const newPiece = try self.createNewPiece(val);
            newNode = try self.rbInsertLeft(node, newPiece);
        } else {
            var newPieces = try self.createNewPieces(val);
            defer newPieces.deinit(self.allocator);

            newNode = try self.rbInsertLeft(node, newPieces.items[newPieces.items.len - 1]);
            if (newPieces.items.len >= 2) {
                for (0..newPieces.items.len - 1) |i| {
                    const k = newPieces.items.len - 1 - i - 1;
                    newNode = try self.rbInsertLeft(newNode, newPieces.items[k]);
                }
            }
        }
        try self.validateCRLFWithPrevNode(newNode);
        if (node_to_del) |del| self.rbDelete(del);
    }

    fn insertContentToNodeRight(self: *PieceTreeBase, value: []const u8, node: *TreeNode) !void {
        var owned_val: std.ArrayList(u8) = .empty;
        defer owned_val.deinit(self.allocator);
        var val: []const u8 = value;

        // we are inserting to the right of this node.
        if (self.adjustCarriageReturnFromNext(value, node)) {
            // move \n to the new node.
            try owned_val.ensureTotalCapacityPrecise(self.allocator, value.len + 1);
            owned_val.appendSliceAssumeCapacity(value);
            owned_val.appendAssumeCapacity('\n');
            val = owned_val.items;
        }

        var newNode: *TreeNode = undefined;
        if (val.len <= AverageBufferSize) {
            const newPiece = try self.createNewPiece(val);
            newNode = try self.rbInsertRight(node, newPiece);
        } else {
            var newPieces = try self.createNewPieces(val);
            defer newPieces.deinit(self.allocator);

            newNode = try self.rbInsertRight(node, newPieces.items[0]);
            var tmpNode = newNode;

            for (1..newPieces.items.len) |k| {
                tmpNode = try self.rbInsertRight(tmpNode, newPieces.items[k]);
            }
        }

        try self.validateCRLFWithPrevNode(newNode);
    }

    fn positionInBuffer(self: *const PieceTreeBase, node: *const TreeNode, remainder: usize) BufferCursor {
        const piece = node.piece.?;
        const bufferIndex = piece.bufferIndex;
        const lineStarts = self._buffers.items[bufferIndex].lineStarts.items;

        const startOffset = lineStarts[piece.start.line] + piece.start.column;

        const offset = startOffset + remainder;

        // binary search offset between startOffset and endOffset
        var low = piece.start.line;
        var high = piece.end.line;

        var mid: usize = 0;
        var midStop: usize = 0;
        var midStart: usize = 0;

        while (low <= high) {
            mid = low + ((high - low) / 2);
            midStart = lineStarts[mid];

            if (mid == high) {
                break;
            }

            midStop = lineStarts[mid + 1];

            if (offset < midStart) {
                high = mid - 1;
            } else if (offset >= midStop) {
                low = mid + 1;
            } else {
                break;
            }
        }

        return .{
            .line = mid,
            .column = offset - midStart,
        };
    }

    fn getLineFeedCnt(self: *const PieceTreeBase, bufferIndex: usize, start: BufferCursor, end: BufferCursor) usize {
        // we don't need to worry about start: abc\r|\n, or abc|\r, or abc|\n, or abc|\r\n doesn't change the fact that, there is one line break after start.
        // now let's take care of end: abc\r|\n, if end is in between \r and \n, we need to add line feed count by 1
        if (end.column == 0) {
            return end.line - start.line;
        }

        const lineStarts = self._buffers.items[bufferIndex].lineStarts.items;
        if (end.line == lineStarts.len - 1) { // it means, there is no \n after end, otherwise, there will be one more lineStart.
            return end.line - start.line;
        }

        const nextLineStartOffset = lineStarts[end.line + 1];
        const endOffset = lineStarts[end.line] + end.column;
        if (nextLineStartOffset > endOffset + 1) { // there are more than 1 character after end, which means it can't be \n
            return end.line - start.line;
        }
        // endOffset + 1 == nextLineStartOffset
        // character at endOffset is \n, so we check the character before first
        // if character at endOffset is \r, end.column is 0 and we can't get here.
        const previousCharOffset = endOffset - 1; // end.column > 0 so it's okay.
        const buffer = self._buffers.items[bufferIndex].buffer;

        if (buffer.items[previousCharOffset] == '\r') {
            return end.line - start.line + 1;
        } else {
            return end.line - start.line;
        }
    }

    fn offsetInBuffer(self: *const PieceTreeBase, bufferIndex: usize, cursor: BufferCursor) usize {
        const lineStarts = self._buffers.items[bufferIndex].lineStarts.items;
        return lineStarts[cursor.line] + cursor.column;
    }

    fn deleteNodes(self: *PieceTreeBase, nodes: []const *TreeNode) void {
        for (nodes) |node| {
            self.rbDelete(node);
        }
    }

    fn createNewPieces(self: *PieceTreeBase, text: []const u8) !ArrayList(Piece) {
        if (text.len > AverageBufferSize) {
            // the content is large, operations like substring, charCode becomes slow
            // so here we split it into smaller chunks, just like what we did for CR/LF normalization
            var newPieces: ArrayList(Piece) = .empty;
            var txt = text;
            while (txt.len > AverageBufferSize) {
                // Upstream inspects the character at the split boundary, not
                // the last character of the whole remaining text: a CRLF (or
                // a multibyte character) must not be split across buffers.
                var splitLength = safeUtf8Prefix(txt, AverageBufferSize).len;
                if (splitLength == AverageBufferSize and txt[AverageBufferSize - 1] == '\r') {
                    splitLength = safeUtf8Prefix(txt, AverageBufferSize - 1).len;
                }
                const splitText = txt[0..splitLength];
                txt = txt[splitText.len..];

                const buf = try StringBuffer.init(self.allocator, splitText);
                const lineStarts = buf.lineStarts.items;
                try newPieces.append(self.allocator, .{
                    .bufferIndex = self._buffers.items.len,
                    .start = .{ .line = 0, .column = 0 },
                    .end = .{ .line = lineStarts.len - 1, .column = splitText.len - lineStarts[lineStarts.len - 1] },
                    .lineFeedCnt = lineStarts.len - 1,
                    .length = splitText.len,
                });
                try self._buffers.append(self.allocator, buf);
            }

            const buf = try StringBuffer.init(self.allocator, txt);
            const lineStarts = buf.lineStarts.items;
            try newPieces.append(self.allocator, .{
                .bufferIndex = self._buffers.items.len,
                .start = .{ .line = 0, .column = 0 },
                .end = .{ .line = lineStarts.len - 1, .column = txt.len - lineStarts[lineStarts.len - 1] },
                .lineFeedCnt = lineStarts.len - 1,
                .length = txt.len,
            });
            try self._buffers.append(self.allocator, buf);
            return newPieces;
        }

        var newPieces: ArrayList(Piece) = .empty;
        try newPieces.append(self.allocator, try self.createNewPiece(text));
        return newPieces;
    }

    fn ensureChangeBufferSpace(self: *PieceTreeBase, needed: usize) !usize {
        const current = &self._buffers.items[self._changeBufferIndex];
        if (current.buffer.capacity == 0) {
            // First write to this empty change buffer: reserve fixed chunk capacity
            // so future appends never reallocate existing slices.
            try current.buffer.ensureTotalCapacityPrecise(current.allocator, @max(AverageBufferSize, needed));
            return self._changeBufferIndex;
        }
        if (current.length() + needed <= current.buffer.capacity) {
            return self._changeBufferIndex;
        }
        var next_buf = try StringBuffer.initCapacity(self.allocator, @max(AverageBufferSize, needed));
        errdefer next_buf.deinit();
        try self._buffers.append(self.allocator, next_buf);
        self._changeBufferIndex = self._buffers.items.len - 1;
        self._lastChangeBufferPos = .{ .line = 0, .column = 0 };
        return self._changeBufferIndex;
    }

    fn createNewPiece(self: *PieceTreeBase, text: []const u8) !Piece {
        const buf_idx = try self.ensureChangeBufferSpace(text.len + 1);
        const buf = &self._buffers.items[buf_idx];
        var startOffset = buf.length();

        var start = self._lastChangeBufferPos;
        if (buf.lineStarts.items[buf.lineStarts.items.len - 1] == startOffset and startOffset != 0 and strStartWithLF(text) and strEndWithCR(buf.buffer.items)) {
            self._lastChangeBufferPos = .{ .line = self._lastChangeBufferPos.line, .column = self._lastChangeBufferPos.column + 1 };
            start = self._lastChangeBufferPos;

            try appendLineStarts(buf.allocator, &buf.lineStarts, text, startOffset + 1);
            buf.buffer.appendSliceAssumeCapacity("_");
            buf.buffer.appendSliceAssumeCapacity(text);
            startOffset += 1;
        } else {
            try appendLineStarts(buf.allocator, &buf.lineStarts, text, startOffset);
            buf.buffer.appendSliceAssumeCapacity(text);
        }

        const endOffset = buf.length();
        const endIndex = buf.lineStarts.items.len - 1;
        const endColumn = endOffset - buf.lineStarts.items[endIndex];
        const endPos: BufferCursor = .{ .line = endIndex, .column = endColumn };
        const newPiece: Piece = .{
            .bufferIndex = buf_idx,
            .start = start,
            .end = endPos,
            .lineFeedCnt = self.getLineFeedCnt(buf_idx, start, endPos),
            .length = endOffset - startOffset,
        };
        self._lastChangeBufferPos = endPos;

        return newPiece;
    }

    fn getLinesRawContent(self: *PieceTreeBase) !std.ArrayList(u8) {
        return try self.getContentOfSubTree(self.root);
    }

    fn getLineRawContent(self: *PieceTreeBase, lineNumber: usize, endOffset: usize) !String {
        var x = self.root;
        var first_slice: []const u8 = "";

        const cache_ = self._searchCache.get2(lineNumber);
        if (cache_ != null) {
            const cache = cache_.?;
            x = cache.node;
            const piece = x.piece.?;
            const nodeStartLineNumber = cache.nodeStartLineNumber.?;
            const prevAccumulatedValue = if (lineNumber < nodeStartLineNumber + 1) 0 else self.getAccumulatedValue(x, lineNumber - nodeStartLineNumber - 1);
            const buffer = self._buffers.items[piece.bufferIndex];
            const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
            if (nodeStartLineNumber + piece.lineFeedCnt == lineNumber) {
                first_slice = buffer.substring(startOffset + prevAccumulatedValue, startOffset + piece.length);
            } else {
                const accumulatedValue = if (lineNumber < nodeStartLineNumber) 0 else self.getAccumulatedValue(x, lineNumber - nodeStartLineNumber);
                return String.initBorrowed(buffer.substring(startOffset + prevAccumulatedValue, startOffset + accumulatedValue - endOffset));
            }
        } else {
            var nodeStartOffset: usize = 0;
            const originalLineNumber = lineNumber;
            var line = lineNumber;
            while (x != SENTINEL) {
                const piece = x.piece.?;
                if (x.left != SENTINEL and x.lf_left >= line - 1) {
                    x = x.left;
                } else if (x.lf_left + piece.lineFeedCnt > line - 1) {
                    const prevAccumulatedValue = if (line < x.lf_left + 2) 0 else self.getAccumulatedValue(x, line - x.lf_left - 2);
                    const accumulatedValue = if (line < x.lf_left + 1) 0 else self.getAccumulatedValue(x, line - x.lf_left - 1);
                    const buffer = self._buffers.items[piece.bufferIndex];
                    const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
                    nodeStartOffset += x.size_left;
                    try self._searchCache.set(.{
                        .node = x,
                        .nodeStartOffset = nodeStartOffset,
                        .nodeStartLineNumber = originalLineNumber - (line - 1 - x.lf_left),
                    });

                    return String.initBorrowed(buffer.substring(startOffset + prevAccumulatedValue, startOffset + accumulatedValue - endOffset));
                } else if (x.lf_left + piece.lineFeedCnt == line - 1) {
                    const prevAccumulatedValue = if (line < x.lf_left + 2) 0 else self.getAccumulatedValue(x, line - x.lf_left - 2);
                    const buffer = self._buffers.items[piece.bufferIndex];
                    const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);

                    first_slice = buffer.substring(startOffset + prevAccumulatedValue, startOffset + piece.length);
                    break;
                } else {
                    line -= x.lf_left + piece.lineFeedCnt;
                    nodeStartOffset += x.size_left + piece.length;
                    x = x.right;
                }
            }
        }

        // search in order, to find the node containing end column
        x = x.next();
        if (x == SENTINEL) {
            return String.initBorrowed(first_slice);
        }

        // Only allocate when bytes come from 2+ pieces.
        var scratch: std.ArrayList(u8) = .empty;
        errdefer scratch.deinit(self.allocator);
        var pending: ?[]const u8 = if (first_slice.len > 0) first_slice else null;

        while (x != SENTINEL) {
            const piece = x.piece.?;
            const buffer = self._buffers.items[piece.bufferIndex];

            if (piece.lineFeedCnt > 0) {
                const accumulatedValue = self.getAccumulatedValue(x, 0);
                const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
                const tail = buffer.substring(startOffset, startOffset + accumulatedValue - endOffset);
                if (scratch.items.len == 0) {
                    if (pending) |prev| {
                        if (tail.len == 0) return String.initBorrowed(prev);
                        try scratch.ensureTotalCapacityPrecise(self.allocator, prev.len + tail.len);
                        scratch.appendSliceAssumeCapacity(prev);
                        scratch.appendSliceAssumeCapacity(tail);
                        return String.initOwned(self.allocator, scratch);
                    } else {
                        return String.initBorrowed(tail);
                    }
                }
                try scratch.appendSlice(self.allocator, tail);
                return String.initOwned(self.allocator, scratch);
            } else {
                const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
                const chunk = buffer.substr(startOffset, piece.length);
                if (chunk.len > 0) {
                    if (scratch.items.len > 0) {
                        try scratch.appendSlice(self.allocator, chunk);
                    } else if (pending) |prev| {
                        try scratch.ensureTotalCapacity(self.allocator, prev.len + chunk.len);
                        scratch.appendSliceAssumeCapacity(prev);
                        scratch.appendSliceAssumeCapacity(chunk);
                        pending = null;
                    } else {
                        pending = chunk;
                    }
                }
            }

            x = x.next();
        }

        if (scratch.items.len > 0) {
            return String.initOwned(self.allocator, scratch);
        }
        return String.initBorrowed(pending orelse "");
    }

    fn computeBufferMetadata(self: *PieceTreeBase) void {
        var x = self.root;

        var lfCnt: usize = 1;
        var len: usize = 0;

        while (x != SENTINEL) {
            lfCnt += x.lf_left + x.piece.?.lineFeedCnt;
            len += x.size_left + x.piece.?.length;
            x = x.right;
        }

        self._lineCnt = lfCnt;
        self._length = len;
        self._searchCache.validate(len);
    }

    fn getIndexOf(self: *const PieceTreeBase, node: *const TreeNode, accumulatedValue: usize) struct { index: usize, remainder: usize } {
        const piece = node.piece.?;
        const pos = self.positionInBuffer(node, accumulatedValue);
        const lineCnt = pos.line - piece.start.line;

        if (self.offsetInBuffer(piece.bufferIndex, piece.end) - self.offsetInBuffer(piece.bufferIndex, piece.start) == accumulatedValue) {
            // we are checking the end of this node, so a CRLF check is necessary.
            const realLineCnt = self.getLineFeedCnt(piece.bufferIndex, piece.start, pos);
            if (realLineCnt != lineCnt) {
                // aha yes, CRLF
                return .{ .index = realLineCnt, .remainder = 0 };
            }
        }

        return .{ .index = lineCnt, .remainder = pos.column };
    }

    fn getAccumulatedValue(self: *const PieceTreeBase, node: *const TreeNode, index: usize) usize {
        const piece = node.piece.?;
        const lineStarts = self._buffers.items[piece.bufferIndex].lineStarts.items;
        const expectedLineStartIndex = piece.start.line + index + 1;
        if (expectedLineStartIndex > piece.end.line) {
            return lineStarts[piece.end.line] + piece.end.column - lineStarts[piece.start.line] - piece.start.column;
        } else {
            return lineStarts[expectedLineStartIndex] - lineStarts[piece.start.line] - piece.start.column;
        }
    }

    fn deleteNodeTail(self: *PieceTreeBase, node: *TreeNode, pos: BufferCursor) void {
        const piece = node.piece.?;
        const originalLFCnt = piece.lineFeedCnt;
        const originalEndOffset = self.offsetInBuffer(piece.bufferIndex, piece.end);

        const newEnd = pos;
        const newEndOffset = self.offsetInBuffer(piece.bufferIndex, newEnd);
        const newLineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, piece.start, newEnd);

        const lf_delta = usizeSub(newLineFeedCnt, originalLFCnt);
        const size_delta = usizeSub(newEndOffset, originalEndOffset);
        const newLength: usize = @intCast(@as(isize, @intCast(piece.length)) + size_delta);

        node.piece = .{
            .bufferIndex = piece.bufferIndex,
            .start = piece.start,
            .end = newEnd,
            .lineFeedCnt = newLineFeedCnt,
            .length = newLength,
        };

        self.updateTreeMetadata(node, size_delta, lf_delta);
    }

    fn deleteNodeHead(self: *PieceTreeBase, node: *TreeNode, pos: BufferCursor) void {
        const piece = node.piece.?;
        const originalLFCnt = piece.lineFeedCnt;
        const originalStartOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);

        const newStart = pos;
        const newLineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, newStart, piece.end);
        const newStartOffset = self.offsetInBuffer(piece.bufferIndex, newStart);
        const lf_delta = usizeSub(newLineFeedCnt, originalLFCnt);
        const size_delta = usizeSub(originalStartOffset, newStartOffset);
        const newLength: usize = @intCast(@as(isize, @intCast(piece.length)) + size_delta);
        node.piece = .{
            .bufferIndex = piece.bufferIndex,
            .start = newStart,
            .end = piece.end,
            .lineFeedCnt = newLineFeedCnt,
            .length = newLength,
        };

        self.updateTreeMetadata(node, size_delta, lf_delta);
    }

    fn shrinkNode(self: *PieceTreeBase, node: *TreeNode, start: BufferCursor, end: BufferCursor) !void {
        const piece = node.piece.?;
        const originalStartPos = piece.start;
        const originalEndPos = piece.end;

        // old piece, originalStartPos, start
        const oldLength = piece.length;
        const oldLFCnt = piece.lineFeedCnt;
        const newEnd = start;
        const newLineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, piece.start, newEnd);
        const newLength = self.offsetInBuffer(piece.bufferIndex, start) - self.offsetInBuffer(piece.bufferIndex, originalStartPos);

        node.piece = .{
            .bufferIndex = piece.bufferIndex,
            .start = piece.start,
            .end = newEnd,
            .lineFeedCnt = newLineFeedCnt,
            .length = newLength,
        };

        self.updateTreeMetadata(node, @intCast(@as(isize, @intCast(newLength)) - @as(isize, @intCast(oldLength))), @intCast(@as(isize, @intCast(newLineFeedCnt)) - @as(isize, @intCast(oldLFCnt))));

        // new right piece, end, originalEndPos
        const newPiece: Piece = .{
            .bufferIndex = piece.bufferIndex,
            .start = end,
            .end = originalEndPos,
            .lineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, end, originalEndPos),
            .length = self.offsetInBuffer(piece.bufferIndex, originalEndPos) - self.offsetInBuffer(piece.bufferIndex, end),
        };

        const newNode: *TreeNode = try self.rbInsertRight(node, newPiece);
        try self.validateCRLFWithPrevNode(newNode);
    }

    fn appendToNode(self: *PieceTreeBase, node: *TreeNode, value: []const u8) !void {
        var val = value;
        defer if (val.ptr != value.ptr) self.allocator.free(val);

        if (self.adjustCarriageReturnFromNext(val, node)) {
            val = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ val, "\n" });
        }

        const buf_idx = self._changeBufferIndex;
        const buf = &self._buffers.items[buf_idx];
        const hitCRLF = self.shouldCheckCRLF() and strStartWithLF(val) and self.endWithCR(node);
        const startOffset = buf.length();
        buf.buffer.appendSliceAssumeCapacity(val);
        if (hitCRLF) {
            const prevStartOffset = buf.lineStarts.items[buf.lineStarts.items.len - 2];
            _ = buf.lineStarts.pop();
            self._lastChangeBufferPos = .{ .line = self._lastChangeBufferPos.line - 1, .column = startOffset - prevStartOffset };
        }
        try appendLineStarts(buf.allocator, &buf.lineStarts, val, startOffset);

        const endIndex = buf.lineStarts.items.len - 1;
        const endColumn = buf.length() - buf.lineStarts.items[endIndex];
        const newEnd: BufferCursor = .{ .line = endIndex, .column = endColumn };
        const piece = node.piece.?;
        const newLength = piece.length + val.len;
        const oldLineFeedCnt = piece.lineFeedCnt;
        const newLineFeedCnt = self.getLineFeedCnt(buf_idx, piece.start, newEnd);
        const lf_delta = usizeSub(newLineFeedCnt, oldLineFeedCnt);

        node.piece = .{
            .bufferIndex = piece.bufferIndex,
            .start = piece.start,
            .end = newEnd,
            .lineFeedCnt = newLineFeedCnt,
            .length = newLength,
        };

        self._lastChangeBufferPos = newEnd;
        self.updateTreeMetadata(node, @intCast(val.len), lf_delta);
    }

    fn nodeAt(self: *const PieceTreeBase, offset: usize) ?NodePosition {
        var offs = offset;
        var x = self.root;
        if (self._searchCache.get(offs)) |cache| {
            return .{
                .node = cache.node,
                .nodeStartOffset = cache.nodeStartOffset,
                .remainder = offs - cache.nodeStartOffset,
            };
        }

        var nodeStartOffset: usize = 0;

        while (x != SENTINEL) {
            if (x.size_left > offs) {
                x = x.left;
            } else if (x.size_left + x.piece.?.length >= offs) {
                nodeStartOffset += x.size_left;
                const ret: NodePosition = .{
                    .node = x,
                    .remainder = offs - x.size_left,
                    .nodeStartOffset = nodeStartOffset,
                };
                // self._searchCache.set(ret) catch {};
                return ret;
            } else {
                offs -= x.size_left + x.piece.?.length;
                nodeStartOffset += x.size_left + x.piece.?.length;
                x = x.right;
            }
        }

        return null;
    }

    fn nodeAtPosition(self: *const PieceTreeBase, lineNumber: usize, column: usize) ?NodePosition {
        var x = self.root;
        var nodeStartOffset: usize = 0;
        var col = column;
        var line = lineNumber;

        while (x != SENTINEL) {
            const piece = x.piece.?;
            if (x.left != SENTINEL and x.lf_left >= line - 1) {
                x = x.left;
            } else if (x.lf_left + piece.lineFeedCnt > line - 1) {
                const prevAccumualtedValue = if (line < x.lf_left + 2) 0 else self.getAccumulatedValue(x, line - x.lf_left - 2);
                const accumulatedValue = if (line < x.lf_left + 1) 0 else self.getAccumulatedValue(x, line - x.lf_left - 1);
                nodeStartOffset += x.size_left;

                return .{
                    .node = x,
                    .remainder = @intCast(@min(prevAccumualtedValue + col - 1, accumulatedValue)),
                    .nodeStartOffset = nodeStartOffset,
                };
            } else if (x.lf_left + piece.lineFeedCnt == line - 1) {
                const prevAccumualtedValue = if (line < x.lf_left + 2) 0 else self.getAccumulatedValue(x, line - x.lf_left - 2);
                if (prevAccumualtedValue + col - 1 <= piece.length) {
                    return .{
                        .node = x,
                        .remainder = prevAccumualtedValue + col - 1,
                        .nodeStartOffset = nodeStartOffset,
                    };
                } else {
                    col -= piece.length - prevAccumualtedValue;
                    break;
                }
            } else {
                line -= x.lf_left + piece.lineFeedCnt;
                nodeStartOffset += x.size_left + piece.length;
                x = x.right;
            }
        }

        // search in order, to find the node contains position.column
        x = x.next();
        while (x != SENTINEL) {
            const piece = x.piece.?;

            if (piece.lineFeedCnt > 0) {
                return .{
                    .node = x,
                    .remainder = @min(col - 1, self.getAccumulatedValue(x, 0)),
                    .nodeStartOffset = self.offsetOfNode(x),
                };
            } else {
                if (piece.length >= col - 1) {
                    return .{
                        .node = x,
                        .remainder = col - 1,
                        .nodeStartOffset = self.offsetOfNode(x),
                    };
                } else {
                    col -= piece.length;
                }
            }

            x = x.next();
        }

        return null;
    }

    fn nodeCharCodeAt(self: *const PieceTreeBase, node: *const TreeNode, offset: usize) u8 {
        const piece = node.piece.?;
        if (piece.lineFeedCnt < 1) {
            return 0;
        }

        const buffer = self._buffers.items[piece.bufferIndex];
        const newOffset = self.offsetInBuffer(piece.bufferIndex, piece.start) + offset;
        return buffer.charCodeAt(newOffset);
    }

    fn offsetOfNode(self: *const PieceTreeBase, node: *const TreeNode) usize {
        if (node == SENTINEL) {
            return 0;
        }

        var currentNode = node;
        var pos = node.size_left;
        while (currentNode != self.root) {
            if (currentNode.parent.right == currentNode) {
                pos += currentNode.parent.size_left + currentNode.parent.piece.?.length;
            }

            currentNode = currentNode.parent;
        }

        return pos;
    }

    fn shouldCheckCRLF(self: *const PieceTreeBase) bool {
        return !(self._EOLNormalized and self._EOL == .LF);
    }

    fn startWithLF(self: *const PieceTreeBase, val: *const TreeNode) bool {
        if (val == SENTINEL or val.piece.?.lineFeedCnt == 0) {
            return false;
        }

        const piece = val.piece.?;
        const lineStarts = self._buffers.items[piece.bufferIndex].lineStarts.items;
        const line = piece.start.line;
        const startOffset = lineStarts[line] + piece.start.column;
        if (line == lineStarts.len - 1) {
            // last line, so there is no line feed at the end of this line
            return false;
        }
        const nextLineStartOffset = lineStarts[line + 1];
        if (nextLineStartOffset > startOffset + 1) {
            return false;
        }
        return self._buffers.items[piece.bufferIndex].charCodeAt(startOffset) == '\n';
    }

    fn endWithCR(self: *const PieceTreeBase, val: *const TreeNode) bool {
        if (val == SENTINEL or val.piece.?.lineFeedCnt == 0) {
            return false;
        }

        return self.nodeCharCodeAt(val, val.piece.?.length - 1) == '\r';
    }

    fn validateCRLFWithPrevNode(self: *PieceTreeBase, nextNode: *TreeNode) !void {
        if (self.shouldCheckCRLF() and self.startWithLF(nextNode)) {
            const node = nextNode.prev();
            if (self.endWithCR(node)) {
                try self.fixCRLF(node, nextNode);
            }
        }
    }

    fn validateCRLFWithNextNode(self: *PieceTreeBase, node: *TreeNode) !void {
        if (self.shouldCheckCRLF() and self.endWithCR(node)) {
            const nextNode = node.next();
            if (self.startWithLF(nextNode)) {
                try self.fixCRLF(node, nextNode);
            }
        }
    }

    fn fixCRLF(self: *PieceTreeBase, prev: *TreeNode, next: *TreeNode) !void {
        // update node
        const prevPiece = prev.piece.?;
        const prevPieceEnd = prevPiece.end;
        const lineStarts = self._buffers.items[prevPiece.bufferIndex].lineStarts.items;

        prev.piece = .{
            .bufferIndex = prevPiece.bufferIndex,
            .start = prevPiece.start,
            .end = if (prevPieceEnd.column == 0)
                // it means, last line ends with \r, not \r\n
                .{ .line = prevPieceEnd.line - 1, .column = lineStarts[prevPieceEnd.line] - lineStarts[prevPieceEnd.line - 1] - 1 }
            else
                .{ .line = prevPieceEnd.line, .column = prevPieceEnd.column - 1 },
            .lineFeedCnt = prevPiece.lineFeedCnt - 1,
            .length = prevPiece.length - 1,
        };

        self.updateTreeMetadata(prev, -1, -1);

        // update nextNode
        const nextPiece = next.piece.?;
        const newStart = BufferCursor{ .line = nextPiece.start.line + 1, .column = 0 };
        next.piece = .{
            .bufferIndex = nextPiece.bufferIndex,
            .start = newStart,
            .end = nextPiece.end,
            .lineFeedCnt = self.getLineFeedCnt(nextPiece.bufferIndex, newStart, nextPiece.end),
            .length = nextPiece.length - 1,
        };

        self.updateTreeMetadata(next, -1, -1);

        // create new piece which contains \r\n
        const newPiece = try self.createNewPiece("\r\n");

        _ = try self.rbInsertRight(prev, newPiece);

        // delete empty nodes
        if (prev.piece.?.length == 0) {
            self.rbDelete(prev);
        }
        if (next.piece.?.length == 0) {
            self.rbDelete(next);
        }
    }

    fn adjustCarriageReturnFromNext(self: *PieceTreeBase, value: []const u8, node: *TreeNode) bool {
        if (self.shouldCheckCRLF() and strEndWithCR(value)) {
            const nextNode = node.next();
            if (self.startWithLF(nextNode)) {
                // move '\n' forward
                // value += '\n';

                const piece = nextNode.piece.?;
                if (piece.length == 1) {
                    self.rbDelete(nextNode);
                } else {
                    const newStart = BufferCursor{ .line = piece.start.line + 1, .column = 0 };
                    const newLength = piece.length - 1;
                    const newLineFeedCnt = self.getLineFeedCnt(piece.bufferIndex, newStart, piece.end);
                    nextNode.piece = .{
                        .bufferIndex = piece.bufferIndex,
                        .start = newStart,
                        .end = piece.end,
                        .lineFeedCnt = newLineFeedCnt,
                        .length = newLength,
                    };

                    self.updateTreeMetadata(nextNode, -1, -1);
                }
                return true;
            }
        }
        return false;
    }

    fn getNodeContent(self: *const PieceTreeBase, node: *const TreeNode) []const u8 {
        if (node.piece) |*piece| {
            return self.getPieceContent(piece);
        }

        return "";
    }

    fn getPieceContent(self: *const PieceTreeBase, piece: *const Piece) []const u8 {
        const buffer = self._buffers.items[piece.bufferIndex];
        const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
        const endOffset = self.offsetInBuffer(piece.bufferIndex, piece.end);
        return buffer.substring(startOffset, endOffset);
    }

    fn updateTreeMetadata(self: *PieceTreeBase, node: *TreeNode, delta: isize, lineFeedCntDelta: isize) void {
        rbt.updateTreeMetadata(self.root, node, delta, lineFeedCntDelta);
    }

    fn rbInsertRight(self: *PieceTreeBase, node: ?*TreeNode, p: Piece) !*TreeNode {
        const z = try rbt.TreeNode.create(self.allocator, p);
        self.root = rbt.insertRight(self.root, node, z);
        return z;
    }

    fn rbInsertLeft(self: *PieceTreeBase, node: ?*TreeNode, p: Piece) !*TreeNode {
        const z = try rbt.TreeNode.create(self.allocator, p);
        self.root = rbt.insertLeft(self.root, node, z);
        return z;
    }

    fn getContentOfSubTree(self: *PieceTreeBase, root: *TreeNode) !std.ArrayList(u8) {
        var str: std.ArrayList(u8) = .empty;
        var iter = root.iterator();
        while (iter.next()) |node| {
            try str.appendSlice(self.allocator, self.getNodeContent(node));
        }
        return str;
    }

    fn logPiece(self: *const PieceTreeBase, piece: *const Piece, writer: anytype) void {
        const buffer = self._buffers.items[piece.bufferIndex];
        const startOffset = self.offsetInBuffer(piece.bufferIndex, piece.start);
        const endOffset = self.offsetInBuffer(piece.bufferIndex, piece.end);
        const content = strings.escapeNewLine(buffer.substring(startOffset, endOffset), self.allocator) catch unreachable;
        defer self.allocator.free(content);

        writer.print("bufferIndex={d}; start={d},{d}; end={d},{d}; length={d}; lineFeedCnt={d}; content=\"{s}\"\n", .{
            piece.bufferIndex,
            piece.start.line,
            piece.start.column,
            piece.end.line,
            piece.end.column,
            piece.length,
            piece.lineFeedCnt,
            content,
        }) catch {};
    }

    pub fn logNodes(self: *const PieceTreeBase, writer: anytype) void {
        var iter = self.root.iterator();
        while (iter.next()) |node| {
            if (node.piece) |*piece| {
                self.logPiece(piece, writer);
            }
        }
    }
};

fn strStartWithLF(val: []const u8) bool {
    return val.len > 0 and val[0] == '\n';
}

fn strEndWithCR(val: []const u8) bool {
    return val.len > 0 and val[val.len - 1] == '\r';
}

fn toEOL(eol: []const u8) EOL {
    if (eol.len == 2 and eol[0] == '\r' and eol[1] == '\n') {
        return .CRLF;
    } else if (eol.len == 1 and eol[0] == '\r') {
        return .CR;
    } else {
        return .LF;
    }
}

fn lineFeedLen(lineFeed: EOL) usize {
    switch (lineFeed) {
        .CRLF => return 2,
        .LF => return 1,
    }
}

fn getEOLLength(str: []const u8) usize {
    if (str.len >= 2 and str[str.len - 2] == '\r' and str[str.len - 1] == '\n') {
        return 2;
    }

    if (str.len >= 1 and (str[str.len - 1] == '\r' or str[str.len - 1] == '\n')) {
        return 1;
    }

    return 0;
}

fn sliceLineFeeds(str: []const u8) []const u8 {
    const lineFeedLength = getEOLLength(str);
    if (lineFeedLength == 0) {
        return str;
    }

    return str[0 .. str.len - lineFeedLength];
}

test "replace EOL" {
    const allocator = std.testing.allocator;
    var target: std.ArrayList(u8) = .empty;
    defer target.deinit(allocator);

    const beforeReplaces = [_][]const u8{
        "Hello\r\nWorld\r\n",
        "Hello\r\nWorld\r\n",
        "Hello\r\nWorld\r\n",
        "Hello\r\r\nWorld\r\n",
        "\r\n",
    };
    const eols = [_]EOL{ .LF, .CRLF, .LF, .LF, .LF };
    const afterReplaces = [_][]const u8{
        "Hello\nWorld\n",
        "Hello\r\nWorld\r\n",
        "Hello\nWorld\n",
        "Hello\n\nWorld\n",
        "\n",
    };

    for (beforeReplaces, eols, afterReplaces) |before, eol, after| {
        try target.resize(allocator, 0);
        try target.appendSlice(allocator, before);
        try replaceEOL(allocator, &target, eol);
        try std.testing.expectEqualSlices(u8, after, target.items);
    }
}

test "create empty" {
    const allocator = std.testing.allocator;
    var tree = try PieceTreeBase.init(allocator, null, &[_]StringBuffer{}, .LF, false);
    defer tree.deinit();
}

test "create from string" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(tree.getLineCount(), 4);

    const line1 = try tree.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualSlices(u8, "First", line1.items);
    const line2 = try tree.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualSlices(u8, "Second", line2.items);
    const line3 = try tree.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3.items);
    const line4 = try tree.getLineContent(4);
    defer line4.deinit();
    try std.testing.expectEqualSlices(u8, "", line4.items);
}

test "normalize EOL" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\r\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try tree.normalizeEOL(.LF);
    var content = try tree.getLinesRawContent();
    defer content.deinit(allocator);

    try std.testing.expect(tree._EOLNormalized);
    try std.testing.expectEqualSlices(u8, "First\nSecond\nThird\n", content.items);
}

test "getLinesContent" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\r\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    var lines = try tree.getLinesContent();
    defer lines.deinit(allocator);
    defer {
        for (lines.items) |line| {
            line.deinit();
        }
    }

    try std.testing.expectEqual(4, lines.items.len);
    try std.testing.expectEqualSlices(u8, "First", lines.items[0].items);
    try std.testing.expectEqualSlices(u8, "Second", lines.items[1].items);
    try std.testing.expectEqualSlices(u8, "Third", lines.items[2].items);
    try std.testing.expectEqualSlices(u8, "", lines.items[3].items);
}

test "findMatchesInNode" {
    try re.initialize(null);
    defer re.uninitialize();

    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\r\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();
    var result: std.ArrayList(FindMatch) = .empty;
    defer result.deinit(allocator);
    var regex = try RegExp.init("Sec", .{});
    defer regex.deinit();
    const searchData = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = null };
    try tree.findMatchesInNode(tree.root, 1, 1, BufferCursor{ .line = 0, .column = 0 }, BufferCursor{ .line = 2, .column = 0 }, searchData, true, 10, &result);
    defer {
        for (result.items) |item| {
            item.free(allocator);
        }
    }
    try std.testing.expectEqual(1, result.items.len);
    try std.testing.expectEqualDeep(FindMatch.init(Range.init(2, 1, 2, 4), &[_][]const u8{"Sec"}), result.items[0]);
}

test "findMatchesLineByLine" {
    try re.initialize(null);
    defer re.uninitialize();

    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\r\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();
    var regex = try RegExp.init("i", .{});
    defer regex.deinit();
    const searchData = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = null };
    var result = try tree.findMatchesLineByLine(Range.init(1, 1, 3, 4), searchData, true, 10);
    defer {
        for (result.items) |item| {
            item.free(allocator);
        }
        result.deinit(allocator);
    }
    try std.testing.expectEqual(2, result.items.len);
    try std.testing.expectEqualDeep(FindMatch.init(Range.init(1, 2, 1, 3), &[_][]const u8{"i"}), result.items[0]);
    try std.testing.expectEqualDeep(FindMatch.init(Range.init(3, 3, 3, 4), &[_][]const u8{"i"}), result.items[1]);
}

test "_findMatchesInLine simple search" {
    try re.initialize(null);
    defer re.uninitialize();
    const allocator = std.testing.allocator;

    var regex = try RegExp.init("wor", .{});
    defer regex.deinit();
    const searchData = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = "wor" };
    var result: std.ArrayList(FindMatch) = .empty;
    defer result.deinit(allocator);
    try PieceTreeBase._findMatchesInLine(allocator, searchData, "hello world", 1, 0, &result, false, 100);
    defer {
        for (result.items) |item| {
            item.free(allocator);
        }
    }
    try std.testing.expectEqual(1, result.items.len);
    try std.testing.expectEqualDeep(FindMatch.init(Range.init(1, 7, 1, 10), null), result.items[0]);
}

test "_findMatchesInLine regex search" {
    try re.initialize(null);
    defer re.uninitialize();
    const allocator = std.testing.allocator;

    var regex = try RegExp.init("wor", .{});
    defer regex.deinit();
    const searchData = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = null };
    var result: std.ArrayList(FindMatch) = .empty;
    defer result.deinit(allocator);
    try PieceTreeBase._findMatchesInLine(allocator, searchData, "hello world", 1, 0, &result, false, 100);
    defer {
        for (result.items) |item| {
            item.free(allocator);
        }
    }
    try std.testing.expectEqual(1, result.items.len);
    try std.testing.expectEqualDeep(FindMatch.init(Range.init(1, 7, 1, 10), null), result.items[0]);
}

test "insert" {
    const Case = struct {
        source: []const u8,
        offset: usize,
        text: []const u8,
        expectedLines: []const []const u8,
    };

    const cases = [_]Case{
        .{ .source = "First\nSecond\nThird\n", .offset = 0, .text = "Hi", .expectedLines = &[_][]const u8{"HiFirst"} },
        .{ .source = "First\nSecond\nThird\n", .offset = 1, .text = "Hi", .expectedLines = &[_][]const u8{"FHiirst"} },
        .{ .source = "First\nSecond\nThird\n", .offset = 10, .text = "Hi", .expectedLines = &[_][]const u8{ "First", "SecoHind" } },
        .{ .source = "First\nSecond\nThird\n", .offset = "First\nSecond\nThird\n".len, .text = "Hi", .expectedLines = &[_][]const u8{ "First", "Second", "Third", "Hi" } },
    };

    for (cases) |c| {
        const allocator = std.testing.allocator;
        var buffers = [_]StringBuffer{
            try StringBuffer.init(allocator, c.source),
        };
        var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
        defer tree.deinit();

        try tree.insert(c.offset, c.text, false);
        for (c.expectedLines, 1..) |expectedLine, lineNumber| {
            const line = try tree.getLineContent(lineNumber);
            defer line.deinit();
            try std.testing.expectEqualSlices(u8, expectedLine, line.items);
        }
    }
}

test "multiple inserts" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try tree.insert(0, "a", false);
    const line1 = try tree.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualSlices(u8, "aFirst", line1.items);
    const line2 = try tree.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualSlices(u8, "Second", line2.items);
    const line3 = try tree.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3.items);

    try tree.insert(1, "a", false);
    const line1_2 = try tree.getLineContent(1);
    defer line1_2.deinit();
    try std.testing.expectEqualSlices(u8, "aaFirst", line1_2.items);
    const line2_2 = try tree.getLineContent(2);
    defer line2_2.deinit();
    try std.testing.expectEqualSlices(u8, "Second", line2_2.items);
    const line3_2 = try tree.getLineContent(3);
    defer line3_2.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3_2.items);

    try tree.insert(1, "b", false);
    const line1_3 = try tree.getLineContent(1);
    defer line1_3.deinit();
    try std.testing.expectEqualSlices(u8, "abaFirst", line1_3.items);
    const line2_3 = try tree.getLineContent(2);
    defer line2_3.deinit();
    try std.testing.expectEqualSlices(u8, "Second", line2_3.items);
    const line3_3 = try tree.getLineContent(3);
    defer line3_3.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3_3.items);

    try tree.insert(16, "World", false);
    const line1_4 = try tree.getLineContent(1);
    defer line1_4.deinit();
    try std.testing.expectEqualSlices(u8, "abaFirst", line1_4.items);
    const line2_4 = try tree.getLineContent(2);
    defer line2_4.deinit();
    try std.testing.expectEqualSlices(u8, "Second", line2_4.items);
    const line3_4 = try tree.getLineContent(3);
    defer line3_4.deinit();
    try std.testing.expectEqualSlices(u8, "WorldThird", line3_4.items);
}

test "delete" {
    const Case = struct {
        source: []const u8,
        offset: usize,
        count: usize,
        expectedLines: []const []const u8,
    };

    const cases = [_]Case{
        .{ .source = "First\nSecond\nThird\n", .offset = 6, .count = 1, .expectedLines = &[_][]const u8{ "First", "econd", "Third" } },
        .{ .source = "First\nSecond\nThird\n", .offset = 0, .count = 1, .expectedLines = &[_][]const u8{"irst"} },
    };

    const allocator = std.testing.allocator;
    for (cases) |c| {
        var buffers = [_]StringBuffer{
            try StringBuffer.init(allocator, c.source),
        };
        var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
        defer tree.deinit();

        try tree.delete(c.offset, c.count);
        for (c.expectedLines, 1..) |expectedLine, lineNumber| {
            const line = try tree.getLineContent(lineNumber);
            defer line.deinit();
            try std.testing.expectEqualSlices(u8, expectedLine, line.items);
        }
    }
}

test "insert then delete" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try tree.insert(6, "a", false);
    const line1 = try tree.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualSlices(u8, "First", line1.items);
    const line2 = try tree.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualSlices(u8, "aSecond", line2.items);
    const line3 = try tree.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3.items);

    try tree.insert(7, "a", false);
    const line1_2 = try tree.getLineContent(1);
    defer line1_2.deinit();
    try std.testing.expectEqualSlices(u8, "First", line1_2.items);
    const line2_2 = try tree.getLineContent(2);
    defer line2_2.deinit();
    try std.testing.expectEqualSlices(u8, "aaSecond", line2_2.items);
    const line3_2 = try tree.getLineContent(3);
    defer line3_2.deinit();
    try std.testing.expectEqualSlices(u8, "Third", line3_2.items);

    try tree.delete(7, 1);
    const line2_3 = try tree.getLineContent(2);
    defer line2_3.deinit();
    try std.testing.expectEqualSlices(u8, "aSecond", line2_3.items);
}

test "insert enter then delete" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    // tree._logger = std.io.getStdErr().writer();
    defer tree.deinit();
    const line1 = try tree.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualStrings("First", line1.items);
    try tree.insert(5, "\n", false);

    const line1_2 = try tree.getLineContent(1);
    defer line1_2.deinit();
    try std.testing.expectEqualStrings("First", line1_2.items);
    const line2 = try tree.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("", line2.items);

    try tree.delete(5, 1);
    const line1_3 = try tree.getLineContent(1);
    defer line1_3.deinit();
    try std.testing.expectEqualStrings("First", line1_3.items);

    try tree.insert(5, "\n", false);
    const line1_4 = try tree.getLineContent(1);
    defer line1_4.deinit();
    try std.testing.expectEqualStrings("First", line1_4.items);
}

test "insert return" {
    // std.debug.print("\n", .{});

    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    // tree._logger = std.io.getStdErr().writer();
    defer tree.deinit();

    // tree.logNodes(std.io.getStdErr().writer());
    // std.debug.print("\n", .{});

    try tree.insert(5, "\r", false);
    // tree.logNodes(std.io.getStdErr().writer());
    // std.debug.print("\n", .{});
    try std.testing.expectEqual(2, tree.getLineCount());
}

test "equal" {
    const allocator = std.testing.allocator;
    var buffers1 = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree1 = try PieceTreeBase.init(allocator, null, &buffers1, .LF, false);
    defer tree1.deinit();

    var buffers2 = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree2 = try PieceTreeBase.init(allocator, null, &buffers2, .LF, false);
    defer tree2.deinit();

    try std.testing.expect(try tree1.equal(&tree2));
}

test "getOffsetAt" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(0, tree.getOffsetAt(1, 1));
    try std.testing.expectEqual(6, tree.getOffsetAt(2, 1));
    try std.testing.expectEqual(7, tree.getOffsetAt(2, 2));
}

test "getLineLength" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(5, tree.getLineLength(1));
    try std.testing.expectEqual(0, tree.getLineLength(100));
}

test "getNearestChunk" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
        try StringBuffer.init(allocator, "Fourth\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    const chunk = tree.getNearestChunk(buffers[0].length());
    try std.testing.expectEqualSlices(u8, "Fourth\n", chunk);
}

test "create snapshot" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
        try StringBuffer.init(allocator, "Fourth\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    var snapshot = try tree.createSnapshot("");
    defer snapshot.deinit();

    try std.testing.expectEqualSlices(u8, "First\nSecond\nThird\n", snapshot.read().?);
    try std.testing.expectEqualSlices(u8, "Fourth\n", snapshot.read().?);
    try std.testing.expectEqual(null, snapshot.read());
}

test "getPositionAt" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First\nSecond\nThird\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(Position{ .lineNumber = 1, .column = 1 }, tree.getPositionAt(0));
    try std.testing.expectEqual(Position{ .lineNumber = 1, .column = 2 }, tree.getPositionAt(1));
    try std.testing.expectEqual(Position{ .lineNumber = 2, .column = 5 }, tree.getPositionAt(10));
}

test "no eol" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "First"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(1, tree.getLineCount());
    const line = try tree.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualSlices(u8, "First", line.items);
}

test "createLineStarts" {
    const allocator = std.testing.allocator;
    var lineStarts = try createLineStarts(allocator, "First\nSecond\nThird\n");
    defer lineStarts.deinit(allocator);

    try std.testing.expectEqualSlices(usize, &[_]usize{ 0, 6, 13, 19 }, lineStarts.lineStarts.items);
    try std.testing.expect(lineStarts.isBasicASCII);
}

test "createLineStarts unicode" {
    const allocator = std.testing.allocator;
    var lineStarts = try createLineStarts(allocator, "第一\n第二\n第三\n");
    defer lineStarts.deinit(allocator);

    try std.testing.expectEqualSlices(usize, &[_]usize{ 0, 7, 14, 21 }, lineStarts.lineStarts.items);
    try std.testing.expect(!lineStarts.isBasicASCII);
}

test "search cache is invalidated by structural edits" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "aaa\nbbb\nccc\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    // Populate the node/line search cache.
    const cached = try tree.getLineContent(2);
    defer cached.deinit();
    try std.testing.expectEqualStrings("bbb", cached.items);

    // Delete the first node, then insert at the same offset. A stale cached
    // node pointer would be freed and reused here.
    try tree.delete(0, 4);
    try tree.insert(0, "xxx\n", false);

    const line1 = try tree.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualStrings("xxx", line1.items);
    const line2 = try tree.getLineContent(2);
    defer line2.deinit();
    try std.testing.expectEqualStrings("bbb", line2.items);
    const line3 = try tree.getLineContent(3);
    defer line3.deinit();
    try std.testing.expectEqualStrings("ccc", line3.items);
}

test "random insert/delete keeps piece tree content consistent" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "hello\nworld\n"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    try expected.appendSlice(allocator, "hello\nworld\n");

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var step: usize = 0;
    while (step < 3000) : (step += 1) {
        if (expected.items.len == 0 or random.boolean()) {
            const offset = random.uintLessThan(usize, expected.items.len + 1);
            var bytes: [8]u8 = undefined;
            const len = random.uintLessThan(usize, bytes.len + 1);
            for (bytes[0..len]) |*b| {
                b.* = if (random.boolean()) '\n' else 'a' + random.uintLessThan(u8, 26);
            }
            try tree.insert(offset, bytes[0..len], false);
            try expected.insertSlice(allocator, offset, bytes[0..len]);
        } else {
            const offset = random.uintLessThan(usize, expected.items.len);
            const cnt = @min(random.uintLessThan(usize, 8), expected.items.len - offset);
            try tree.delete(offset, cnt);
            expected.replaceRange(allocator, offset, cnt, "") catch unreachable;
        }

        if (step % 10 == 0) {
            var raw = try tree.getLinesRawContent();
            defer raw.deinit(allocator);
            try std.testing.expectEqualSlices(u8, expected.items, raw.items);
        }
    }
}

test "getLineCodepointRange at the end of an empty line" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "a\n\nb"),
    };
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    const empty = tree.getLineCodepointRange(2, 0);
    try std.testing.expectEqual([2]usize{ 0, 0 }, empty);
    const end = tree.getLineCodepointRange(1, 1);
    try std.testing.expectEqual([2]usize{ 1, 1 }, end);
}

test "getLinesContent: dangling CR at the end of a piece does not double free" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "")};
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try tree.insert(0, "a\r\nb", false);
    try tree.insert(2, "X", false);

    var lines = try tree.getLinesContent();
    defer {
        for (lines.items) |line| line.deinit();
        lines.deinit(allocator);
    }
    try std.testing.expect(lines.items.len > 0);
}

test "insert: a large insert keeps CRLF at buffer boundaries intact" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "")};
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    var text = try allocator.alloc(u8, 65537);
    defer allocator.free(text);
    @memset(text[0..65534], 'a');
    text[65534] = '\r';
    text[65535] = '\n';
    text[65536] = 'b';

    try tree.insert(0, text, false);

    try std.testing.expectEqual(@as(usize, 2), tree.getLineCount());
    var second = try tree.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("b", second.items);
}

test "StringBuffer.substring clamps and swaps like JS" {
    const allocator = std.testing.allocator;
    var buffer = try StringBuffer.init(allocator, "abc");
    defer buffer.deinit();

    try std.testing.expectEqualStrings("bc", buffer.substring(1, 99));
    try std.testing.expectEqualStrings("abc", buffer.substring(3, 0));
    try std.testing.expectEqualStrings("", buffer.substr(10, 5));
    try std.testing.expectEqualStrings("bc", buffer.substr(1, 2));
}

test "getLineContent borrows contiguous lines and owns joined edited lines across mixed EOLs" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "alpha\r\nbravo\nlast")};
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();
    const first = try tree.getLineContent(1);
    defer first.deinit();
    try std.testing.expectEqualStrings("alpha", first.items);
    try std.testing.expect(!first.isOwned());
    const first_again = try tree.getLineContent(1);
    defer first_again.deinit();
    try std.testing.expectEqual(first.items.ptr, first_again.items.ptr);

    try tree.insert(9, "XX", false);
    const edited = try tree.getLineContent(2);
    defer edited.deinit();
    try std.testing.expectEqualStrings("brXXavo", edited.items);
    try std.testing.expect(edited.isOwned());

    const last = try tree.getLineContent(3);
    defer last.deinit();
    try std.testing.expectEqualStrings("last", last.items);
    try std.testing.expect(!last.isOwned());
    // Concurrent reads stay valid: reading line 3 did not invalidate line 1 or line 2.
    try std.testing.expectEqualStrings("alpha", first.items);
    try std.testing.expectEqualStrings("brXXavo", edited.items);
}

test "change buffer rolls over without invalidating borrowed slices from earlier edits" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "seed\n")};
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, true);
    defer tree.deinit();

    // Insert a whole line into the change buffer and borrow it.
    try tree.insert(5, "first_edited_line\n", true);
    const borrowed = try tree.getLineContent(2);
    defer borrowed.deinit();
    try std.testing.expect(!borrowed.isOwned());
    try std.testing.expectEqualStrings("first_edited_line", borrowed.items);

    // Push past AverageBufferSize (65535) to force a change-buffer chunk rollover.
    const filler: [4096]u8 = @splat('x');
    for (0..20) |_| {
        try tree.insert(tree.getLength(), &filler, true);
    }

    // Earlier borrowed slice into the first change-buffer chunk remains valid.
    try std.testing.expectEqualStrings("first_edited_line", borrowed.items);
    try std.testing.expect(tree._buffers.items.len >= 3);
}

test "piece tree: out-of-range offsets are safe" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{try StringBuffer.init(allocator, "abc")};
    var tree = try PieceTreeBase.init(allocator, null, &buffers, .LF, false);
    defer tree.deinit();

    try std.testing.expectEqual(@as(u8, 0), tree.getCharCode(10));
    try std.testing.expectEqualStrings("", tree.getNearestChunk(10));
    try std.testing.expectError(error.InvalidOffset, tree.insert(10, "x", false));
    try std.testing.expectError(error.InvalidOffset, tree.delete(10, 1));
    var content = try tree.getLineContent(1);
    defer content.deinit();
    try std.testing.expectEqualStrings("abc", content.items);
}
