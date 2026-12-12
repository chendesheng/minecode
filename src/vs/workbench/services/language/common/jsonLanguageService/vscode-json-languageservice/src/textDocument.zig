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
    line_offsets: ?std.ArrayListUnmanaged(usize) = null,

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
        if (self.line_offsets) |*lo| lo.deinit(self.allocator);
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
                try self.applyRangeChange(start_offset, end_offset, change.text);
            } else if (change.range) |raw_range| {
                const range = getWellformedRange(raw_range);
                const start_offset = self.offsetAt(range.start);
                const end_offset = self.offsetAt(range.end);
                try self.applyRangeChange(start_offset, end_offset, change.text);
            } else {
                self.content.clearRetainingCapacity();
                try self.content.appendSlice(self.content_allocator, change.text);
                self.invalidateLineOffsets();
            }
        }
        self.version = version;
    }

    fn applyRangeChange(self: *TextDocument, start_offset: usize, end_offset: usize, new_text: []const u8) !void {
        const old_len = end_offset - start_offset;
        const old_prev_cr = start_offset > 0 and self.content.items[start_offset - 1] == '\r';
        const old_next_lf = end_offset < self.content.items.len and self.content.items[end_offset] == '\n';
        const old_first_lf = start_offset < end_offset and self.content.items[start_offset] == '\n';
        const old_last_cr = start_offset < end_offset and self.content.items[end_offset - 1] == '\r';

        try self.content.replaceRange(self.content_allocator, start_offset, old_len, new_text);

        if (self.line_offsets) |*lo| {
            const new_first_lf = new_text.len > 0 and new_text[0] == '\n';
            const new_last_cr = new_text.len > 0 and new_text[new_text.len - 1] == '\r';
            // If CRLF pairing at either boundary could change, fall back to full recompute.
            const crlf_boundary = (old_prev_cr and (old_first_lf or new_first_lf or (new_text.len == 0 and old_next_lf))) or
                (old_next_lf and (old_last_cr or new_last_cr));
            if (crlf_boundary) {
                self.invalidateLineOffsets();
                return;
            }

            const start_line = findLineForOffset(lo.items, start_offset);
            const end_line = if (end_offset == start_offset) start_line else findLineForOffset(lo.items, end_offset);
            const has_new_nl = std.mem.indexOfAny(u8, new_text, "\r\n") != null;

            if (!has_new_nl and start_line == end_line) {
                if (new_text.len != old_len) {
                    const tail = lo.items[start_line + 1 ..];
                    if (new_text.len > old_len) {
                        const add = new_text.len - old_len;
                        for (tail) |*off| off.* += add;
                    } else {
                        const sub = old_len - new_text.len;
                        for (tail) |*off| off.* -= sub;
                    }
                }
                return;
            }

            // General incremental update: compute line starts inside `new_text`, splice into `lo`, shift tail.
            var added: std.ArrayListUnmanaged(usize) = .empty;
            defer added.deinit(self.allocator);
            if (has_new_nl) {
                var i: usize = 0;
                while (std.mem.indexOfAnyPos(u8, new_text, i, "\r\n")) |nl_pos| {
                    var next = nl_pos + 1;
                    if (new_text[nl_pos] == '\r' and next < new_text.len and new_text[next] == '\n') {
                        next += 1;
                    }
                    try added.append(self.allocator, start_offset + next);
                    i = next;
                }
            }
            const remove_start = start_line + 1;
            const remove_count = end_line - start_line;
            try lo.replaceRange(self.allocator, remove_start, remove_count, added.items);
            if (new_text.len != old_len) {
                const tail = lo.items[remove_start + added.items.len ..];
                if (new_text.len > old_len) {
                    const add = new_text.len - old_len;
                    for (tail) |*off| off.* += add;
                } else {
                    const sub = old_len - new_text.len;
                    for (tail) |*off| off.* -= sub;
                }
            }
        }
    }

    pub fn positionAt(self: *TextDocument, offset_in: usize) Position {
        const offset = @min(offset_in, self.content.items.len);
        const line_offsets = self.getLineOffsets();
        if (line_offsets.len == 0) return Position.create(0, @intCast(offset));
        const line = findLineForOffset(line_offsets, offset);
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
        std.mem.sortUnstable(IndexedEdit, indexed, {}, struct {
            fn lessThan(_: void, a: IndexedEdit, b: IndexedEdit) bool {
                if (a.start != b.start) return a.start < b.start;
                if (a.end != b.end) return a.end < b.end;
                return a.order < b.order;
            }
        }.lessThan);

        const text = doc.getText();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, text.len);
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
        if (self.line_offsets) |*lo| {
            lo.deinit(self.allocator);
            self.line_offsets = null;
        }
    }

    fn getLineOffsets(self: *TextDocument) []const usize {
        if (self.line_offsets) |*lo| return lo.items;
        const computed = computeLineOffsets(self.allocator, self.content.items) catch return &.{0};
        self.line_offsets = computed;
        return self.line_offsets.?.items;
    }
};

fn findLineForOffset(line_offsets: []const usize, offset: usize) usize {
    var low: usize = 0;
    var high: usize = line_offsets.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (line_offsets[mid] > offset) {
            high = mid;
        } else {
            low = mid + 1;
        }
    }
    return low - 1;
}

fn computeLineOffsets(allocator: Allocator, text: []const u8) !std.ArrayListUnmanaged(usize) {
    var result: std.ArrayListUnmanaged(usize) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, @max(@as(usize, 16), text.len / 32 + 1));
    result.appendAssumeCapacity(0);
    var i: usize = 0;
    while (std.mem.indexOfAnyPos(u8, text, i, "\r\n")) |nl_pos| {
        var next = nl_pos + 1;
        if (text[nl_pos] == '\r' and next < text.len and text[next] == '\n') {
            next += 1;
        }
        try result.append(allocator, next);
        i = next;
    }
    return result;
}

fn getWellformedRange(range: Range) Range {
    const start = range.start;
    const end = range.end;
    if (start.line > end.line or (start.line == end.line and start.character > end.character)) {
        return Range.create(end, start);
    }
    return range;
}
