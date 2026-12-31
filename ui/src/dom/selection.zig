//! Read-only text selection for cell-row projections of browser text.
//! Positions are cell boundaries; selected text is copied from the original
//! UTF-8 runs, never from terminal escape sequences or painted decorations.
//! For retained inline content, the layout fragments map the pointer back to
//! text columns across wraps and images. Projected rows supply cell ranges.
//! A pointer press with click detail 2 expands to a word and detail >= 3 to a
//! paragraph, following Chrome/WebKit; a sentence granularity is available to
//! callers but is not the default triple-click unit. A drag keeps the
//! granularity it started with.
const std = @import("std");
const SelectionFlash = @import("selection_flash.zig").SelectionFlash;
const dom = @import("dom.zig");
const style = @import("../style/style.zig");
const width = @import("../text_width.zig");

pub const Position = struct {
    row: usize,
    column: usize,

    fn less(a: Position, b: Position) bool {
        return a.row < b.row or (a.row == b.row and a.column < b.column);
    }
};

/// What a multi-click selects and what the following drag extends by.
/// `sentence` is available to callers but is not the default triple-click
/// granularity; Chrome/WebKit use `paragraph` there.
pub const Granularity = enum { word, sentence, paragraph };

/// A byte range in one UTF-8 run.
pub const TextRange = struct {
    start: usize,
    end: usize,
};

/// A selection span across rows. The row indices match the selection's row
/// order, so `anchor`/`head` use the same `Position` contract as `Selection`.
pub const UnitRange = struct {
    anchor: Position,
    head: Position,
};

pub const UnitSelection = struct {
    granularity: Granularity,
    /// Where the unit was first selected. A drag extends relative to it.
    press: Position,
    range: UnitRange,
};

pub const Range = struct {
    start: usize,
    end: usize,
};

/// A visual wrap does not necessarily introduce a newline in copied text.
pub const Join = enum {
    newline,
    space,
    contiguous,

    fn text(self: Join) []const u8 {
        return switch (self) {
            .newline => "\n",
            .space => " ",
            .contiguous => "",
        };
    }
};

pub const RowInfo = struct {
    join: Join = .newline,
    synthetic_prefix: usize = 0,
    inline_flow: bool = false,
    /// A layout-only row with no selectable text, such as a table rule line.
    decorative: bool = false,
};

pub const Paint = struct {
    range: Range,
    background: style.Color = .{ .r = 38, .g = 79, .b = 120 },
    foreground: ?style.Color = null,
};

pub const Selection = struct {
    anchor: ?Position = null,
    head: ?Position = null,
    dragging: bool = false,
    /// Set while a word/paragraph gesture is active. The drag then extends
    /// whole units instead of by character, as browsers do.
    unit: ?UnitSelection = null,
    /// Whether the pointer moved during the current gesture. A multi-click
    /// that did not drag must not consume the following click.
    moved: bool = false,

    pub fn begin(self: *Selection, position: Position, extend: bool) void {
        if (!extend or self.anchor == null) self.anchor = position;
        self.head = position;
        self.dragging = true;
        self.unit = null;
        self.moved = false;
    }

    pub fn update(self: *Selection, position: Position) void {
        if (self.dragging) {
            if (self.head == null or !std.meta.eql(self.head.?, position)) self.moved = true;
            self.head = position;
        }
    }

    /// Extends a word/paragraph gesture one unit at a time, from the range
    /// selected on the initial press to the unit under `focus`. This mirrors
    /// selection expansion in Blink/TermDOM: forward drags grow from the
    /// original start, backward drags shrink from the original end.
    pub fn extendUnit(self: *Selection, focus: Position, focus_range: UnitRange) void {
        const unit = self.unit orelse return;
        if (!std.meta.eql(focus, unit.press)) self.moved = true;
        if (!Position.less(focus, unit.press)) {
            self.anchor = unit.range.anchor;
            self.head = if (Position.less(focus_range.head, unit.range.head)) unit.range.head else focus_range.head;
        } else {
            self.anchor = unit.range.head;
            self.head = if (Position.less(focus_range.anchor, unit.range.anchor)) focus_range.anchor else unit.range.anchor;
        }
    }

    pub fn clear(self: *Selection) void {
        self.* = .{};
    }

    pub fn nonempty(self: Selection) bool {
        return self.anchor != null and self.head != null and !std.meta.eql(self.anchor.?, self.head.?);
    }

    pub fn rowRange(self: Selection, row: usize) ?Range {
        if (!self.nonempty()) return null;
        const a = self.anchor.?;
        const b = self.head.?;
        const start = if (a.less(b)) a else b;
        const end = if (a.less(b)) b else a;
        if (row < start.row or row > end.row) return null;
        return .{
            .start = if (row == start.row) start.column else 0,
            .end = if (row == end.row) end.column else std.math.maxInt(usize),
        };
    }

    fn copiedRowRange(self: Selection, row: usize, info: RowInfo) ?Range {
        var range = self.rowRange(row) orelse return null;
        range.start = @max(range.start, info.synthetic_prefix);
        range.end = @max(range.start, range.end);
        return range;
    }

    /// Appends one selected row, including the row boundary even if the
    /// selected row contains no printable text.
    pub fn appendRow(self: Selection, allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, text: []const u8) !void {
        return self.appendProjectedRow(allocator, out, row, text, .{});
    }

    pub fn appendProjectedRow(self: Selection, allocator: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, text: []const u8, info: RowInfo) !void {
        if (info.decorative) return;
        const range = self.copiedRowRange(row, info) orelse return;
        const a = self.anchor.?;
        const b = self.head.?;
        if (row != @min(a.row, b.row)) try out.appendSlice(allocator, info.join.text());
        try out.appendSlice(allocator, try slice(text, range));
    }
};

/// Clamp a terminal caret to the beginning of its grapheme, including wide
/// glyphs and combining sequences.
pub fn boundary(text: []const u8, column: usize) !usize {
    var it = width.iterator(text);
    defer it.deinit();
    var col: usize = 0;
    while (it.next()) |cluster| {
        if (col + cluster.columns > column) break;
        col += cluster.columns;
    }
    return col;
}

pub fn slice(text: []const u8, range: Range) ![]const u8 {
    var it = width.iterator(text);
    defer it.deinit();
    var col: usize = 0;
    var start: usize = 0;
    var end: usize = 0;
    while (it.next()) |cluster| {
        const next = col + cluster.columns;
        if (next <= range.start) start += cluster.bytes.len;
        if (col < range.end) end += cluster.bytes.len;
        col = next;
    }
    return text[start..@max(start, end)];
}

const ClusterClass = enum { whitespace, word, separator };

const ClusterInfo = struct {
    start: usize,
    end: usize,
    columns: usize,
    class: ClusterClass,
    first: u21,
};

fn firstCodepoint(text: []const u8) u21 {
    return dom.decodeAt(text, 0).cp;
}

fn classify(cp: u21) ClusterClass {
    if (isSpace(cp)) return .whitespace;
    if (isWordCharacter(cp)) return .word;
    return .separator;
}

fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
        0x00a0, 0x1680, 0x202f, 0x205f, 0x3000 => true,
        else => cp >= 0x2000 and cp <= 0x200a,
    };
}

fn isWordCharacter(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_';
    return switch (cp) {
        0x3001, 0x3002, 0x300c, 0x300d, 0x3008, 0x3009, 0x3010, 0x3011 => false,
        0xff08, 0xff09, 0xff0c, 0xff1a, 0xff1b, 0xff01, 0xff1f => false,
        else => true,
    };
}

/// An apostrophe or hyphen between two word characters belongs to the word.
fn isWordJoiner(cp: u21) bool {
    return cp == '\'' or cp == '-';
}

fn isSentenceTerminator(cp: u21) bool {
    return cp == '.' or cp == '!' or cp == '?' or cp == 0x3002 or cp == 0xff01 or cp == 0xff1f;
}

fn isCjkTerminator(cp: u21) bool {
    return cp == 0x3002 or cp == 0xff01 or cp == 0xff1f;
}

fn isSentenceCloser(cp: u21) bool {
    return cp == '"' or cp == '\'' or cp == ')' or cp == ']' or cp == '}' or
        cp == 0x201d or cp == 0x2019 or cp == 0xff09 or cp == 0x3011 or cp == 0x300d;
}

fn collectClusters(allocator: std.mem.Allocator, text: []const u8) ![]ClusterInfo {
    var list: std.ArrayList(ClusterInfo) = .empty;
    errdefer list.deinit(allocator);
    var it = width.iterator(text);
    defer it.deinit();
    var byte: usize = 0;
    while (it.next()) |cluster| {
        const cp = firstCodepoint(cluster.bytes);
        try list.append(allocator, .{
            .start = byte,
            .end = byte + cluster.bytes.len,
            .columns = cluster.columns,
            .class = classify(cp),
            .first = cp,
        });
        byte += cluster.bytes.len;
    }
    return list.toOwnedSlice(allocator);
}

fn clusterIndexAt(clusters: []const ClusterInfo, byte: usize) usize {
    for (clusters, 0..) |cluster, index| {
        if (byte < cluster.end) return index;
    }
    return clusters.len -| 1;
}

fn byteAtColumn(text: []const u8, column: usize) !usize {
    var it = width.iterator(text);
    defer it.deinit();
    var byte: usize = 0;
    var col: usize = 0;
    while (it.next()) |cluster| {
        if (col + cluster.columns > column) return byte;
        col += cluster.columns;
        byte += cluster.bytes.len;
        if (col == column) return byte;
    }
    return text.len;
}

fn columnAtByte(text: []const u8, byte: usize) !usize {
    var it = width.iterator(text);
    defer it.deinit();
    var col: usize = 0;
    var at: usize = 0;
    while (it.next()) |cluster| {
        if (at >= byte) break;
        col += cluster.columns;
        at += cluster.bytes.len;
    }
    return col;
}

/// The byte range a word, sentence or paragraph occupies in one UTF-8 run.
/// `byte_index` is clamped and snapped to a grapheme boundary. Sentence
/// granularity is a small punctuation heuristic, not Unicode sentence
/// segmentation.
pub fn textUnitBounds(
    allocator: std.mem.Allocator,
    text: []const u8,
    byte_index: usize,
    granularity: Granularity,
) !TextRange {
    if (text.len == 0) return .{ .start = 0, .end = 0 };
    const index = @min(byte_index, text.len);
    if (granularity == .paragraph) return paragraphRange(text, index);
    const clusters = try collectClusters(allocator, text);
    defer allocator.free(clusters);
    if (clusters.len == 0) return .{ .start = 0, .end = 0 };
    return switch (granularity) {
        .word => wordRange(clusters, index),
        .sentence => sentenceRange(clusters, text, index),
        .paragraph => unreachable,
    };
}

fn paragraphRange(text: []const u8, index: usize) TextRange {
    const at = @min(index, text.len);
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |newline| newline + 1 else 0;
    const end = if (std.mem.indexOfScalar(u8, text[at..], '\n')) |newline| at + newline else text.len;
    return .{ .start = start, .end = @max(start, end) };
}

fn wordPart(clusters: []const ClusterInfo, index: usize) bool {
    if (index >= clusters.len) return false;
    const cluster = clusters[index];
    if (cluster.class == .word) return true;
    if (!isWordJoiner(cluster.first)) return false;
    if (index == 0 or index + 1 >= clusters.len) return false;
    return clusters[index - 1].class == .word and clusters[index + 1].class == .word;
}

fn wordRange(clusters: []const ClusterInfo, index: usize) TextRange {
    const at = clusterIndexAt(clusters, index);
    if (wordPart(clusters, at)) {
        var start = at;
        while (start > 0 and wordPart(clusters, start - 1)) start -= 1;
        var end = at;
        while (end + 1 < clusters.len and wordPart(clusters, end + 1)) end += 1;
        return .{ .start = clusters[start].start, .end = clusters[end].end };
    }

    const class = clusters[at].class;
    var start = at;
    while (start > 0 and clusters[start - 1].class == class) start -= 1;
    var end = at;
    while (end + 1 < clusters.len and clusters[end + 1].class == class) end += 1;
    return .{ .start = clusters[start].start, .end = clusters[end].end };
}

fn sentenceBoundaryEnd(clusters: []const ClusterInfo, terminator: usize) ?usize {
    const cp = clusters[terminator].first;
    var next = terminator + 1;
    while (next < clusters.len and isSentenceCloser(clusters[next].first)) next += 1;
    const end = if (next == terminator + 1) clusters[terminator].end else clusters[next - 1].end;
    if (isCjkTerminator(cp)) return end;
    if (next == clusters.len or clusters[next].class == .whitespace) return end;
    return null;
}

fn sentenceRange(clusters: []const ClusterInfo, text: []const u8, index: usize) TextRange {
    var at = clusterIndexAt(clusters, index);
    if (clusters[at].class == .whitespace) {
        var previous: ?usize = null;
        var cursor = at;
        while (cursor > 0) {
            cursor -= 1;
            if (clusters[cursor].class != .whitespace) {
                previous = cursor;
                break;
            }
        }
        if (previous) |found| {
            at = found;
        } else {
            while (at < clusters.len and clusters[at].class == .whitespace) at += 1;
            if (at == clusters.len) return paragraphRange(text, index);
        }
    }

    var start: usize = 0;
    var terminator: usize = 0;
    while (terminator < at) : (terminator += 1) {
        if (isSentenceTerminator(clusters[terminator].first)) {
            if (sentenceBoundaryEnd(clusters, terminator)) |end| start = end;
        }
    }
    while (start < text.len and isSpace(firstCodepoint(text[start..]))) {
        const decoded = dom.decodeAt(text, start);
        if (decoded.len == 0) break;
        start += decoded.len;
    }

    var end = text.len;
    var cursor = at;
    while (cursor < clusters.len) : (cursor += 1) {
        if (isSentenceTerminator(clusters[cursor].first)) {
            if (sentenceBoundaryEnd(clusters, cursor)) |boundary_end| {
                end = boundary_end;
                break;
            }
        }
    }

    while (end > start) {
        const found = clusterIndexAt(clusters, end - 1);
        if (clusters[found].class != .whitespace) break;
        end = clusters[found].start;
    }
    if (end <= start) return paragraphRange(text, index);
    return .{ .start = start, .end = end };
}

/// The rows a `unitSelection` span covers, in joined-text byte coordinates.
const RunRow = struct {
    row: usize,
    text_start: usize,
    text_len: usize,
};

fn rowText(source: RowSource, allocator: std.mem.Allocator, index: usize) !ProjectedRow {
    return source.get(source.context, allocator, index);
}

fn positionAtRunOffset(
    source: RowSource,
    allocator: std.mem.Allocator,
    spans: []const RunRow,
    offset: usize,
    prefer_next: bool,
) !Position {
    if (spans.len == 0) return .{ .row = 0, .column = 0 };
    if (prefer_next) {
        for (spans) |span| {
            if (offset <= span.text_start) return .{ .row = span.row, .column = 0 };
            if (offset <= span.text_start + span.text_len) {
                const value = try rowText(source, allocator, span.row);
                defer allocator.free(value.text);
                return .{ .row = span.row, .column = try columnAtByte(value.text, offset - span.text_start) };
            }
        }
        return rowEnd(source, allocator, spans[spans.len - 1]);
    }

    var previous: ?RunRow = null;
    for (spans) |span| {
        if (offset < span.text_start) {
            if (previous) |value| return rowEnd(source, allocator, value);
            return .{ .row = span.row, .column = 0 };
        }
        if (offset <= span.text_start + span.text_len) {
            const value = try rowText(source, allocator, span.row);
            defer allocator.free(value.text);
            return .{ .row = span.row, .column = try columnAtByte(value.text, offset - span.text_start) };
        }
        previous = span;
    }
    return rowEnd(source, allocator, spans[spans.len - 1]);
}

fn rowEnd(source: RowSource, allocator: std.mem.Allocator, span: RunRow) !Position {
    const value = try rowText(source, allocator, span.row);
    defer allocator.free(value.text);
    return .{ .row = span.row, .column = try columnAtByte(value.text, value.text.len) };
}

/// Selects the word, sentence or paragraph around `row`/`column` across the
/// logical run of soft-wrapped rows. `RowInfo.join == .newline` starts a new
/// run, so a paragraph never crosses a hard row break. Fetched row text is
/// freed, and an invalid/empty source returns null instead of failing the
/// click.
pub fn unitSelection(
    source: RowSource,
    allocator: std.mem.Allocator,
    row: usize,
    column: usize,
    granularity: Granularity,
) !?UnitRange {
    if (source.count == 0 or row >= source.count) return null;

    var start = row;
    while (start > 0) {
        const value = try rowText(source, allocator, start);
        defer allocator.free(value.text);
        if (value.info.join == .newline) break;
        start -= 1;
    }

    var end = row;
    while (end + 1 < source.count) {
        const value = try rowText(source, allocator, end + 1);
        defer allocator.free(value.text);
        if (value.info.join == .newline) break;
        end += 1;
    }

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    var spans: std.ArrayList(RunRow) = .empty;
    defer spans.deinit(allocator);
    for (start..end + 1) |index| {
        const value = try rowText(source, allocator, index);
        defer allocator.free(value.text);
        if (index != start) try joined.appendSlice(allocator, value.info.join.text());
        const text_start = joined.items.len;
        try joined.appendSlice(allocator, value.text);
        try spans.append(allocator, .{
            .row = index,
            .text_start = text_start,
            .text_len = value.text.len,
        });
    }

    const clicked = try rowText(source, allocator, row);
    defer allocator.free(clicked.text);
    // `column` is already text-relative: both `Projection.positionAt` and the
    // retained row hit test subtract any leading indent before this call.
    const local_byte = try byteAtColumn(clicked.text, column);

    var clicked_span: ?RunRow = null;
    for (spans.items) |span| {
        if (span.row == row) {
            clicked_span = span;
            break;
        }
    }
    const origin = clicked_span orelse return null;
    const range = try textUnitBounds(allocator, joined.items, origin.text_start + local_byte, granularity);
    return .{
        .anchor = try positionAtRunOffset(source, allocator, spans.items, range.start, true),
        .head = try positionAtRunOffset(source, allocator, spans.items, range.end, false),
    };
}

/// A row is marked explicitly, so buttons, icons, and hover status actions
/// never become part of a Markdown selection. Traverse in document order.
pub fn markRow(node: *dom.Node) !void {
    try node.setSelectableTextRow(.{});
}

const Rows = struct {
    fn collect(node: *dom.Node, allocator: std.mem.Allocator, rows: *std.ArrayList(*dom.Node)) !void {
        const doc = node.ownerDocument();
        const inherited = if (node.parent) |parent| parent.computedUserSelect() else style.UserSelect.none;
        try collectWithSelect(doc, node, inherited, allocator, rows);
    }

    fn collectWithSelect(
        doc: *const dom.Document,
        node: *dom.Node,
        inherited_select: style.UserSelect,
        allocator: std.mem.Allocator,
        rows: *std.ArrayList(*dom.Node),
    ) !void {
        if (node.hiddenByDisclosure()) return;
        const user_select = node.ownUserSelect(doc) orelse inherited_select;
        if (user_select == .none) return;
        if (node.isSelectableTextRow()) {
            const info = node.selectableTextRowInfo().?;
            if (!info.decorative) try rows.append(allocator, node);
            return;
        }
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) try collectWithSelect(doc, next, user_select, allocator, rows);
    }
};

/// Apply the selection to newly built rows, or repaint the existing rows.
/// This state affects only painting, not layout or text content.
pub fn apply(root: *dom.Node, selection: Selection) void {
    var index: usize = 0;
    const doc = root.ownerDocument();
    const inherited = if (root.parent) |parent| parent.computedUserSelect() else style.UserSelect.none;
    applyRows(doc, root, inherited, selection, &index);
}

fn applyRows(doc: *const dom.Document, node: *dom.Node, inherited_select: style.UserSelect, selection: Selection, index: *usize) void {
    const user_select = node.ownUserSelect(doc) orelse inherited_select;
    if (selection.nonempty() and (node.hiddenByDisclosure() or user_select == .none)) return;
    if (node.isSelectableTextRow()) {
        const info = node.selectableTextRowInfo().?;
        if (info.decorative) {
            node.setTextSelection(null);
            return;
        }
        const background = doc.copy_support.selection_background orelse (Paint{ .range = .{ .start = 0, .end = 0 } }).background;
        node.setTextSelection(if (selection.rowRange(index.*)) |range| .{ .range = range, .background = background } else null);
        index.* += 1;
        return;
    }
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) applyRows(doc, next, user_select, selection, index);
}

/// A generated list marker belongs to the rendered selection but is absent
/// from textContent. Use the same prefix for hits, word selection and copy.
fn renderedRowText(row: *dom.Node, allocator: std.mem.Allocator) ![]u8 {
    if (row.projectedText()) |text| return allocator.dupe(u8, text);
    const value = try row.textContentAlloc(allocator);
    const marker = row.listMarker();
    if (marker.len == 0) return value;
    defer allocator.free(value);
    return std.mem.concat(allocator, u8, &.{ marker, value });
}

pub fn copy(root: *dom.Node, selection: Selection, allocator: std.mem.Allocator) ![]u8 {
    var rows: std.ArrayList(*dom.Node) = .empty;
    defer rows.deinit(allocator);
    try Rows.collect(root, allocator, &rows);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (rows.items, 0..) |row, index| {
        const info = row.selectableTextRowInfo().?;
        const range = selection.copiedRowRange(index, info) orelse continue;
        if (index != @min(selection.anchor.?.row, selection.head.?.row)) try out.appendSlice(allocator, info.join.text());
        const value = try renderedRowText(row, allocator);
        defer allocator.free(value);
        const selected = try slice(value, range);
        if (row.projectedText() != null) {
            try out.appendSlice(allocator, selected);
            continue;
        }
        const start = @intFromPtr(selected.ptr) - @intFromPtr(value.ptr);
        var offset = row.listMarker().len;
        if (start < offset) try out.appendSlice(allocator, value[start..@min(offset, start + selected.len)]);
        const doc = row.ownerDocument();
        try appendOptedText(doc, row, row.computedUserSelect(), allocator, &out, &offset, start, start + selected.len);
    }
    return out.toOwnedSlice(allocator);
}

/// The cell range includes the geometry of inline opt-out controls, but copy
/// only includes text whose used user-select value is text.
fn appendOptedText(doc: *const dom.Document, node: *dom.Node, inherited_select: style.UserSelect, allocator: std.mem.Allocator, out: *std.ArrayList(u8), offset: *usize, start: usize, end: usize) !void {
    if (node.kind() == .text) {
        const text = node.textData();
        const left = @max(offset.*, start);
        const right = @min(offset.* + text.len, end);
        if (left < right and inherited_select == .text) try out.appendSlice(allocator, text[left - offset.* .. right - offset.*]);
        offset.* += text.len;
        return;
    }
    const user_select = node.ownUserSelect(doc) orelse inherited_select;
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) try appendOptedText(doc, next, user_select, allocator, out, offset, start, end);
}

pub fn isCopyKey(event: *const dom.KeyEvent) bool {
    if (event.mods.alt or event.mods.shift) return false;
    return switch (event.key) {
        .char => |c| (event.mods.ctrl or event.mods.meta) and (c == 'c' or c == 'C'),
        .insert => event.mods.ctrl and !event.mods.meta,
        else => false,
    };
}

/// Hit-test the marked rows against laid-out geometry. Coordinates are
/// relative to the document, not the editor or scroll viewport.
const NodeRowSource = struct {
    rows: []const *dom.Node,

    fn get(context: *const anyopaque, allocator: std.mem.Allocator, index: usize) !ProjectedRow {
        const self: *const NodeRowSource = @ptrCast(@alignCast(context));
        const node = self.rows[index];
        return .{
            .text = try renderedRowText(node, allocator),
            .info = node.selectableTextRowInfo() orelse .{},
        };
    }
};

fn handleMouse(root: *dom.Node, selection: *Selection, event: *dom.MouseEvent) !bool {
    if (event.kind != .down and event.kind != .move and event.kind != .up) return false;
    if (event.kind == .down and event.button != .left) return false;
    if (event.kind != .down and !selection.dragging) return false;
    if (event.kind == .move and event.button != .left) {
        selection.dragging = false;
        return false;
    }
    const allocator = root.ownerDocument().allocator;
    var rows: std.ArrayList(*dom.Node) = .empty;
    defer rows.deinit(allocator);
    try Rows.collect(root, allocator, &rows);
    return handleMouseWithRows(root, rows.items, selection, event);
}

fn handleMouseWithRows(root: *dom.Node, rows: []const *dom.Node, selection: *Selection, event: *dom.MouseEvent) !bool {
    const doc = root.ownerDocument();
    const allocator = doc.allocator;
    const Unit = style.LayoutUnit;
    const use_logical = doc.viewport.mode == .gui and event.has_client_coords;
    const x = if (use_logical) event.logicalX() else Unit.fromUsize(event.x);
    const y = if (use_logical) event.logicalY() else Unit.fromUsize(event.y);
    var closest: ?usize = null;
    var vertical: i64 = std.math.maxInt(i64);
    var horizontal: i64 = std.math.maxInt(i64);
    for (rows, 0..) |row, index| {
        const rect = row.boundingRect();
        const dy: i64 = if (y.raw < rect.y.raw)
            @as(i64, rect.y.raw) - @as(i64, y.raw)
        else if (y.raw >= rect.bottom().raw)
            @as(i64, y.raw) - @as(i64, rect.bottom().raw) + Unit.scale
        else
            0;
        // Like WebKit's RenderBox::positionForPoint, prefer a containing
        // child, then the nearest box. Keep terminal row order primary and
        // distinguish side-by-side cells even while dragging outside one.
        const dx: i64 = if (x.raw < rect.x.raw)
            @as(i64, rect.x.raw) - @as(i64, x.raw)
        else if (x.raw >= rect.right().raw)
            @as(i64, x.raw) - @as(i64, rect.right().raw) + Unit.scale
        else
            0;
        if (event.kind == .down and (dy != 0 or dx != 0)) continue;
        if (dy < vertical or (dy == vertical and dx < horizontal)) {
            closest = index;
            vertical = dy;
            horizontal = dx;
        }
    }
    const index = closest orelse {
        if (event.kind == .down) {
            selection.clear();
            apply(root, selection.*);
        }
        if (event.kind == .up) selection.dragging = false;
        return false;
    };
    const row = rows[index];
    const value = try renderedRowText(row, allocator);
    defer allocator.free(value);
    const text_column = if (row.selectableTextRowInfo().?.inline_flow)
        (if (use_logical) row.textColumnAtLogical(x, y) else row.textColumnAt(event.x, event.y))
    else
        null;
    const col: usize = text_column orelse if (use_logical)
        @intCast(@max(0, x.sub(row.boundingRect().x).div(doc.viewport.cell_width).floor()))
    else
        @intCast(@max(0, x.sub(row.boundingRect().x).floor()));
    const pos: Position = .{ .row = index, .column = try boundary(value, col) };
    const had_range = selection.nonempty();
    var node_source = NodeRowSource{ .rows = rows };
    const source = RowSource{
        .context = &node_source,
        .count = rows.len,
        .get = NodeRowSource.get,
    };

    if (event.kind == .down) {
        const granularity: ?Granularity = if (event.mods.shift)
            null
        else if (event.detail >= 3)
            .paragraph
        else if (event.detail == 2)
            .word
        else
            null;
        if (granularity) |unit| {
            if (unit == .word and had_range) {
                // Blink: a double-click while a range is already selected
                // keeps that range instead of selecting a new word.
                const anchor = selection.anchor.?;
                const head = selection.head.?;
                const range_start = if (Position.less(head, anchor)) head else anchor;
                const range_end = if (Position.less(head, anchor)) anchor else head;
                selection.unit = .{
                    .granularity = unit,
                    .press = pos,
                    .range = .{ .anchor = range_start, .head = range_end },
                };
                selection.dragging = true;
                selection.moved = false;
            } else {
                selection.begin(pos, false);
                if (try unitSelection(source, allocator, index, pos.column, unit)) |unit_range| {
                    selection.anchor = unit_range.anchor;
                    selection.head = unit_range.head;
                    selection.unit = .{ .granularity = unit, .press = pos, .range = unit_range };
                }
            }
        } else {
            selection.begin(pos, event.mods.shift);
        }
    } else {
        if (event.kind == .up) {
            // A unit selection is final on the last move; releasing must not
            // re-expand it from the release cell. Plain selections still
            // follow the release position, as before.
            if (selection.unit == null) selection.update(pos);
            selection.dragging = false;
        } else if (selection.unit) |unit| {
            if (try unitSelection(source, allocator, index, pos.column, unit.granularity)) |unit_range| {
                selection.extendUnit(pos, unit_range);
            } else {
                selection.update(pos);
            }
        } else {
            selection.update(pos);
        }
        if (selection.nonempty() and (selection.unit == null or selection.moved)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }
    apply(root, selection.*);
    return true;
}

/// Window capabilities borrowed by documents and directly hosted inputs.
pub const CopySupport = struct {
    clipboard: ?Clipboard = null,
    feedback: ?SelectionFlash.Feedback = null,
    selection_background: ?style.Color = null,
};

pub const Clipboard = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
    read: ?*const fn (*anyopaque, std.mem.Allocator) anyerror!?[]u8 = null,
};

fn within(node: *const dom.Node, root: *const dom.Node) bool {
    var current: ?*const dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate == root) return true;
    }
    return false;
}

/// Both retained DOM and virtual rows paint the same snapshot. Each visible
/// row or span supplies its logical offset and clips to the cells it owns.
const RowFlash = struct {
    effect: SelectionFlash = .{},
    selection: Selection = .{},
    colors: SelectionFlash.Colors = .{},

    pub fn start(self: *RowFlash, selection: Selection, feedback: ?SelectionFlash.Feedback, changed: ?SelectionFlash.Callback) void {
        const options = feedback orelse return;
        self.selection = selection;
        self.colors = options.colors;
        self.effect.start(options.host, changed);
    }

    fn paint(self: *const RowFlash, row: usize, info: RowInfo, offset: usize, cells: usize) ?Paint {
        if (!self.effect.active()) return null;
        if (info.decorative) return null;
        const range = self.selection.copiedRowRange(row, info) orelse return null;
        const left = range.start -| offset;
        const right = @min(range.end -| offset, cells);
        if (left >= right) return null;
        return .{ .range = .{ .start = left, .end = right }, .background = self.colors.background, .foreground = self.colors.foreground };
    }

    pub fn cancel(self: *RowFlash) void {
        self.effect.cancel();
    }
};

/// Browser-like selection is owned by Document, not individual widgets.
/// Scope identity follows the retained element. Row annotations preserve
/// logical soft-wrap separators for views that pre-project their text.
pub const Controller = struct {
    flash: RowFlash = .{},
    scope: ?*dom.Node = null,
    selection: Selection = .{},
    suppress_click: bool = false,

    pub fn clear(self: *Controller) void {
        self.flash.cancel();
        if (self.scope) |root| apply(root, .{});
        self.* = .{};
    }

    pub fn detach(self: *Controller, subtree: *dom.Node) void {
        if (self.scope) |root| if (within(root, subtree)) self.clear();
    }

    pub fn focusChanged(self: *Controller, focused: *dom.Node) void {
        if (self.scope) |root| {
            if (!within(focused, root) or focused.computedUserSelect() == .none) self.clear();
        }
    }

    pub fn hasSelectionWithin(self: *const Controller, root: *const dom.Node) bool {
        return self.selection.nonempty() and if (self.scope) |scope| within(scope, root) else false;
    }

    pub fn refreshPaint(self: *Controller) void {
        if (self.scope) |root| {
            if (root.computedUserSelect() == .none) {
                self.clear();
                return;
            }
            if (self.selection.nonempty()) {
                var rows: std.ArrayList(*dom.Node) = .empty;
                defer rows.deinit(root.ownerDocument().allocator);
                Rows.collect(root, root.ownerDocument().allocator, &rows) catch return;
                if (rows.items.len == 0) markImplicitRows(root) catch return;
            }
            apply(root, self.selection);
            if (self.flash.effect.active()) self.refreshFlash();
        }
    }

    fn refreshFlash(self: *Controller) void {
        const root = self.scope orelse return;
        var index: usize = 0;
        const doc = root.ownerDocument();
        const inherited = if (root.parent) |parent| parent.computedUserSelect() else style.UserSelect.none;
        self.applyFlashRows(doc, root, inherited, &index);
    }

    fn applyFlashRows(self: *Controller, doc: *const dom.Document, node: *dom.Node, inherited_select: style.UserSelect, index: *usize) void {
        const user_select = node.ownUserSelect(doc) orelse inherited_select;
        if (self.flash.effect.active() and (node.hiddenByDisclosure() or user_select == .none)) return;
        if (node.selectableTextRowInfo()) |info| {
            if (info.decorative) {
                node.setTextFlash(null);
                return;
            }
            node.setTextFlash(self.flash.paint(index.*, info, 0, std.math.maxInt(usize)));
            index.* += 1;
            return;
        }
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) self.applyFlashRows(doc, next, user_select, index);
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.refreshFlash();
    }

    /// Resolves the outermost contiguous `user-select: text` ancestor of `hit`
    /// in a single O(depth) upward walk.
    fn scopeAt(hit: *dom.Node) ?*dom.Node {
        const start = if (hit.isElement()) hit else hit.parent orelse return null;
        const doc = start.ownerDocument();
        var top: ?*dom.Node = null;
        var cur: ?*dom.Node = start;
        while (cur) |node| : (cur = node.parent) {
            if (node.ownUserSelect(doc)) |explicit| {
                if (explicit == .none) {
                    // Any element at or below this explicit `.none` that hasn't
                    // already declared `.text` inherits `.none`; stop ascending.
                    return top;
                }
                // Explicit `.text` makes `node` (and everything down to `start`)
                // selectable unless a deeper node already returned `.none`.
                top = node;
            }
        }
        return top;
    }

    /// Each leaf block is a logical row, even when its inline text wraps.
    fn markImplicitRows(root: *dom.Node) !void {
        const doc = root.ownerDocument();
        const inherited = if (root.parent) |parent| parent.computedUserSelect() else style.UserSelect.none;
        try markImplicitRowsWithSelect(doc, root, inherited);
    }

    fn markImplicitRowsWithSelect(doc: *const dom.Document, node: *dom.Node, inherited_select: style.UserSelect) !void {
        if (!node.isElement()) return;
        const user_select = node.ownUserSelect(doc) orelse inherited_select;
        if (user_select != .text) return;
        var has_block_child = false;
        var child = node.firstChild();
        while (child) |next| : (child = next.nextSibling()) {
            if (!next.isElement()) continue;
            const display = next.declaredDisplay();
            if (display == .block or display == .list_item or display == .table or display == .table_row_group or display == .table_row or display == .table_cell) {
                has_block_child = true;
                try markImplicitRowsWithSelect(doc, next, user_select);
            }
        }
        if (!has_block_child and node.firstChild() != null) try node.setSelectableTextRow(.{ .inline_flow = true });
    }

    pub fn mouseDown(self: *Controller, hit: *dom.Node, event: *dom.MouseEvent) void {
        if (event.kind != .down or event.button != .left) return;
        self.suppress_click = false;
        const scope = scopeAt(hit) orelse {
            self.clear();
            return;
        };
        if (self.scope != scope) {
            self.clear();
            self.scope = scope;
        }
        const allocator = scope.ownerDocument().allocator;
        var rows: std.ArrayList(*dom.Node) = .empty;
        defer rows.deinit(allocator);
        Rows.collect(scope, allocator, &rows) catch return;
        if (rows.items.len == 0) {
            markImplicitRows(scope) catch return;
            Rows.collect(scope, allocator, &rows) catch return;
        }
        _ = handleMouseWithRows(scope, rows.items, &self.selection, event) catch false;
    }

    /// A selection drag consumes the pointer gesture, not an ordinary click.
    pub fn beforeMouse(self: *Controller, target: *dom.Node, event: *dom.MouseEvent) bool {
        if (event.kind == .down and event.button == .left) {
            self.suppress_click = false;
            const doc = target.ownerDocument();
            // A modal overlay (context menu, dialog) dispatches backdrop
            // presses to the document root. They must not clear a selection
            // underneath the overlay before its capture listener runs.
            const overlay_click = doc.root == target and doc.hasModalLayer();
            if (!overlay_click and self.scope != null and scopeAt(target) != self.scope) self.clear();
        }
        if (event.kind == .click and self.suppress_click) {
            self.suppress_click = false;
            event.preventDefault();
            event.stopPropagation();
            return true;
        }
        if (event.kind != .move and event.kind != .up) return false;
        if (!self.selection.dragging) return false;
        const scope = self.scope orelse return false;
        _ = handleMouse(scope, &self.selection, event) catch false;
        if (event.kind == .up) self.suppress_click = event.default_prevented;
        return event.default_prevented;
    }

    pub fn copyTo(self: *const Controller, document: *dom.Document, clipboard: Clipboard) !bool {
        if (!self.selection.nonempty()) return false;
        const root = self.scope orelse return false;
        if (document.focusedElement()) |focused| {
            if (within(focused, root)) {
                if (focused.computedUserSelect() == .none) return false;
            } else if (!within(root, focused)) return false;
        }
        const value = try copy(root, self.selection, document.allocator);
        defer document.allocator.free(value);
        try clipboard.write(clipboard.context, value);
        return true;
    }

    /// Starts the copy highlight for the current DOM selection.
    pub fn showCopyFeedback(self: *Controller, document: *dom.Document) void {
        self.flash.start(self.selection, document.copy_support.feedback, .{ .context = self, .notify = flashChanged });
        if (self.flash.effect.active()) self.refreshFlash();
    }

    pub fn handleKey(self: *Controller, document: *dom.Document, event: *dom.KeyEvent, clipboard: Clipboard) bool {
        if (!isCopyKey(event)) return false;
        if (!(self.copyTo(document, clipboard) catch false)) return false;
        self.showCopyFeedback(document);
        event.preventDefault();
        event.stopPropagation();
        return true;
    }
};

/// A virtual document supplies off-screen rows without mounting them in DOM.
pub const RowSource = struct {
    context: *const anyopaque,
    count: usize,
    get: *const fn (*const anyopaque, std.mem.Allocator, usize) anyerror!ProjectedRow,
};

pub const ProjectedRow = struct {
    text: []u8,
    info: RowInfo = .{},
    /// Additional visual offset, not copied text.
    indent: usize = 0,
};

pub const Viewport = struct {
    left: usize = 0,
    top: usize = 0,
    width: usize,
    height: usize,
    first_row: usize,
};

pub const MouseResult = enum { ignored, changed, click };

pub const Projection = struct {
    selection: Selection = .{},
    flash: RowFlash = .{},
    repaint_rows: ?SelectionFlash.Callback = null,
    feedback: ?SelectionFlash.Feedback = null,

    pub fn clear(self: *Projection) void {
        self.flash.cancel();
        self.selection.clear();
    }

    pub fn positionAt(source: RowSource, allocator: std.mem.Allocator, row: usize, column: usize) !?Position {
        if (source.count == 0) return null;
        const index = @min(row, source.count - 1);
        const value = try source.get(source.context, allocator, index);
        defer allocator.free(value.text);
        return .{ .row = index, .column = try boundary(value.text, column -| value.indent) };
    }

    pub fn handleMouse(self: *Projection, source: RowSource, allocator: std.mem.Allocator, viewport: Viewport, event: *const dom.MouseEvent) !MouseResult {
        if (event.kind == .down) {
            if (event.button != .left or event.x < viewport.left or event.x >= viewport.left + viewport.width or
                event.y < viewport.top or event.y >= viewport.top + viewport.height) return .ignored;
        } else if (event.kind == .move or event.kind == .up) {
            if (!self.selection.dragging) return .ignored;
            if (event.kind == .move and event.button != .left) {
                self.selection.dragging = false;
                return .ignored;
            }
        } else return .ignored;
        const position = try positionAt(source, allocator, viewport.first_row + @min(event.y -| viewport.top, viewport.height -| 1), @min(event.x -| viewport.left, viewport.width)) orelse return .ignored;
        if (event.kind == .down) {
            const had_range = self.selection.nonempty();
            const granularity: ?Granularity = if (event.mods.shift)
                null
            else if (event.detail >= 3)
                .paragraph
            else if (event.detail == 2)
                .word
            else
                null;
            if (granularity) |unit| {
                if (unit == .word and had_range) {
                    const anchor = self.selection.anchor.?;
                    const head = self.selection.head.?;
                    const range_start = if (Position.less(head, anchor)) head else anchor;
                    const range_end = if (Position.less(head, anchor)) anchor else head;
                    self.selection.unit = .{
                        .granularity = unit,
                        .press = position,
                        .range = .{ .anchor = range_start, .head = range_end },
                    };
                    self.selection.dragging = true;
                    self.selection.moved = false;
                } else {
                    self.selection.begin(position, false);
                    if (try unitSelection(source, allocator, position.row, position.column, unit)) |unit_range| {
                        self.selection.anchor = unit_range.anchor;
                        self.selection.head = unit_range.head;
                        self.selection.unit = .{ .granularity = unit, .press = position, .range = unit_range };
                    }
                }
            } else {
                self.selection.begin(position, event.mods.shift);
            }
        } else {
            if (event.kind == .up) {
                if (self.selection.unit == null) self.selection.update(position);
                self.selection.dragging = false;
                if (!self.selection.nonempty()) return .click;
            } else if (self.selection.unit) |unit| {
                if (try unitSelection(source, allocator, position.row, position.column, unit.granularity)) |unit_range| {
                    self.selection.extendUnit(position, unit_range);
                } else {
                    self.selection.update(position);
                }
            } else {
                self.selection.update(position);
            }
        }
        return .changed;
    }

    pub fn copyText(self: Projection, source: RowSource, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var emitted = false;
        for (0..source.count) |index| {
            if (self.selection.rowRange(index) == null) continue;
            const value = try source.get(source.context, allocator, index);
            defer allocator.free(value.text);
            if (value.info.decorative) continue;
            const range = self.selection.copiedRowRange(index, value.info) orelse continue;
            if (emitted) try out.appendSlice(allocator, value.info.join.text());
            emitted = true;
            try out.appendSlice(allocator, try slice(value.text, range));
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn handleKey(self: *Projection, source: RowSource, allocator: std.mem.Allocator, event: *const dom.KeyEvent, clipboard: Clipboard) !bool {
        if (!isCopyKey(event) or !self.selection.nonempty()) return false;
        const value = try self.copyText(source, allocator);
        defer allocator.free(value);
        try clipboard.write(clipboard.context, value);
        self.flash.start(self.selection, self.feedback, self.repaint_rows);
        return true;
    }

    /// Flash rows copied by a view control without changing the visible
    /// selection. The visual feedback matches Ctrl+C on a row range.
    pub fn flashRows(self: *Projection, first_row: usize, last_row: usize) void {
        if (last_row < first_row) return;
        const selection = Selection{
            .anchor = .{ .row = first_row, .column = 0 },
            .head = .{ .row = last_row, .column = std.math.maxInt(usize) },
        };
        self.flash.start(selection, self.feedback, self.repaint_rows);
    }

    pub fn paintRow(self: *const Projection, node: *dom.Node, row: usize, offset: usize, cells: usize, color: style.Color) !void {
        try self.paintProjectedRow(node, row, offset, cells, color, .{});
    }

    pub fn paintProjectedRow(self: *const Projection, node: *dom.Node, row: usize, offset: usize, cells: usize, color: style.Color, info: RowInfo) !void {
        if (info.decorative) {
            node.setTextFlash(null);
            node.setTextSelection(null);
            return;
        }
        node.setTextFlash(self.flash.paint(row, info, offset, cells));
        const range = self.selection.rowRange(row) orelse return;
        const start = range.start -| offset;
        const end = @min(range.end -| offset, cells);
        if (start >= end) return;
        try markRow(node);
        node.setTextSelection(.{ .range = .{ .start = start, .end = end }, .background = color });
    }
};
