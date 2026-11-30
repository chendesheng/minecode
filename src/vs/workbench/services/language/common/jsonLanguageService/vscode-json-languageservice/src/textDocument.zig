// Native UTF-8 TextDocument replacing `vscode-languageserver-textdocument`.
//
// Supports adopting an owned growable UTF-8 buffer without copying, incremental
// UTF-8 byte-delta updates, line-start indexing, and 0-based (line, byte-col)
// Position <-> byte-offset conversions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("jsonLanguageTypes.zig");
const Position = types.Position;
const Range = types.Range;
const TextEdit = types.TextEdit;

pub const ContentChange = struct {
    /// Optional 0-based (line, UTF-8 byte column) range. If null and
    /// `range_offset` is null, replaces the entire document.
    range: ?Range = null,
    /// Optional byte offset/length alternative (used directly from editor
    /// `ModelContentChangedEvent.changes`).
    range_offset: ?usize = null,
    range_length: ?usize = null,
    text: []const u8,
};

pub const TextDocument = struct {
    allocator: Allocator,
    /// Allocator that owns `content` buffer (allows adopting buffers from a
    /// thread-safe client allocator while storing line offsets in `allocator`).
    content_allocator: Allocator,
    uri: []u8,
    language_id: []u8,
    version: i64,
    content: std.ArrayListUnmanaged(u8),
    line_offsets: ?[]usize = null,

    pub fn create(allocator: Allocator, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !TextDocument {
        const uri_copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(uri_copy);
        const lang_copy = try allocator.dupe(u8, language_id);
        errdefer allocator.free(lang_copy);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, text);
        return .{
            .allocator = allocator,
            .content_allocator = allocator,
            .uri = uri_copy,
            .language_id = lang_copy,
            .version = version,
            .content = buf,
            .line_offsets = null,
        };
    }

    /// Adopts an existing owned `ArrayListUnmanaged(u8)` (for example converted
    /// from `TextModel.getValue`'s `String.toArrayList`) without copying bytes.
    pub fn fromOwnedBuffer(
        allocator: Allocator,
        uri: []const u8,
        language_id: []const u8,
        version: i64,
        content_allocator: Allocator,
        owned_buffer: std.ArrayListUnmanaged(u8),
    ) !TextDocument {
        const uri_copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(uri_copy);
        const lang_copy = try allocator.dupe(u8, language_id);
        errdefer allocator.free(lang_copy);
        return .{
            .allocator = allocator,
            .content_allocator = content_allocator,
            .uri = uri_copy,
            .language_id = lang_copy,
            .version = version,
            .content = owned_buffer,
            .line_offsets = null,
        };
    }

    pub fn deinit(self: *TextDocument) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.language_id);
        self.content.deinit(self.content_allocator);
        if (self.line_offsets) |lo| self.allocator.free(lo);
        self.* = undefined;
    }

    pub fn clone(self: *const TextDocument, allocator: Allocator) !TextDocument {
        return create(allocator, self.uri, self.language_id, self.version, self.content.items);
    }

    pub fn replaceOwnedBuffer(self: *TextDocument, version: i64, content_allocator: Allocator, owned_buffer: std.ArrayListUnmanaged(u8)) void {
        self.content.deinit(self.content_allocator);
        self.content_allocator = content_allocator;
        self.content = owned_buffer;
        self.version = version;
        self.invalidateLineOffsets();
    }

    pub fn getText(self: *const TextDocument) []const u8 {
        return self.content.items;
    }

    pub fn getTextRange(self: *TextDocument, range: Range) []const u8 {
        const start = self.offsetAt(range.start);
        const end = self.offsetAt(range.end);
        const s = @min(start, self.content.items.len);
        const e = @min(@max(end, s), self.content.items.len);
        return self.content.items[s..e];
    }

    pub fn lineCount(self: *TextDocument) u32 {
        return @intCast(self.getLineOffsets().len);
    }

    pub fn update(self: *TextDocument, changes: []const ContentChange, version: i64) !void {
        for (changes) |change| {
            if (change.range_offset != null and change.range_length != null) {
                const start_offset = @min(change.range_offset.?, self.content.items.len);
                const end_offset = @min(start_offset + change.range_length.?, self.content.items.len);
                try self.content.replaceRange(self.content_allocator, start_offset, end_offset - start_offset, change.text);
                self.invalidateLineOffsets();
            } else if (change.range) |raw_range| {
                const range = getWellformedRange(raw_range);
                const start_offset = self.offsetAt(range.start);
                const end_offset = self.offsetAt(range.end);
                try self.content.replaceRange(self.content_allocator, start_offset, end_offset - start_offset, change.text);
                self.invalidateLineOffsets();
            } else {
                self.content.clearRetainingCapacity();
                try self.content.appendSlice(self.content_allocator, change.text);
                self.invalidateLineOffsets();
            }
        }
        self.version = version;
    }

    pub fn positionAt(self: *TextDocument, offset_in: usize) Position {
        const offset = @min(offset_in, self.content.items.len);
        const line_offsets = self.getLineOffsets();
        var low: usize = 0;
        var high: usize = line_offsets.len;
        if (high == 0) return Position.create(0, @intCast(offset));
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (line_offsets[mid] > offset) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        const line = low - 1;
        return Position.create(@intCast(line), @intCast(offset - line_offsets[line]));
    }

    pub fn offsetAt(self: *TextDocument, position: Position) usize {
        const line_offsets = self.getLineOffsets();
        if (position.line >= line_offsets.len) {
            return self.content.items.len;
        }
        const line_offset = line_offsets[position.line];
        const next_line_offset = if (position.line + 1 < line_offsets.len)
            line_offsets[position.line + 1]
        else
            self.content.items.len;
        return @min(line_offset + position.character, next_line_offset);
    }

    pub fn applyEdits(allocator: Allocator, doc: *TextDocument, edits: []const TextEdit) ![]u8 {
        const IndexedEdit = struct {
            start: usize,
            end: usize,
            new_text: []const u8,
            order: usize,
        };
        var indexed = try allocator.alloc(IndexedEdit, edits.len);
        defer allocator.free(indexed);
        for (edits, 0..) |e, i| {
            const r = getWellformedRange(e.range);
            indexed[i] = .{
                .start = doc.offsetAt(r.start),
                .end = doc.offsetAt(r.end),
                .new_text = e.new_text,
                .order = i,
            };
        }
        std.mem.sort(IndexedEdit, indexed, {}, struct {
            fn lessThan(_: void, a: IndexedEdit, b: IndexedEdit) bool {
                if (a.start != b.start) return a.start < b.start;
                if (a.end != b.end) return a.end < b.end;
                return a.order < b.order;
            }
        }.lessThan);

        const text = doc.getText();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var last_offset: usize = 0;
        for (indexed) |e| {
            if (e.start < last_offset) return error.OverlappingEdit;
            try out.appendSlice(allocator, text[last_offset..e.start]);
            try out.appendSlice(allocator, e.new_text);
            last_offset = e.end;
        }
        try out.appendSlice(allocator, text[last_offset..]);
        return out.toOwnedSlice(allocator);
    }

    fn invalidateLineOffsets(self: *TextDocument) void {
        if (self.line_offsets) |lo| {
            self.allocator.free(lo);
            self.line_offsets = null;
        }
    }

    fn getLineOffsets(self: *TextDocument) []const usize {
        if (self.line_offsets) |lo| return lo;
        const computed = computeLineOffsets(self.allocator, self.content.items) catch return &.{0};
        self.line_offsets = computed;
        return computed;
    }
};

fn computeLineOffsets(allocator: Allocator, text: []const u8) ![]usize {
    var result: std.ArrayListUnmanaged(usize) = .empty;
    errdefer result.deinit(allocator);
    try result.append(allocator, 0);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '\r' or ch == '\n') {
            if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
                i += 1;
            }
            try result.append(allocator, i + 1);
        }
    }
    return result.toOwnedSlice(allocator);
}

fn getWellformedRange(range: Range) Range {
    const start = range.start;
    const end = range.end;
    if (start.line > end.line or (start.line == end.line and start.character > end.character)) {
        return Range.create(end, start);
    }
    return range;
}
