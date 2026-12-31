//! Text flow over the derived box tree: white-space processing, UAX #14 line
//! breaking, line boxes and fragments.
//!
//! This is the layout.zig counterpart of TermDOM's inline text pipeline
//! (`processWhitespace`, `findBreakPoints`, `buildLines`, `getNodesInRange`
//! and `placeOnLine`). Keeping it in its own file keeps the box-model solver
//! out of the line-breaking business: layout.zig collects leaves and places
//! atomic inline boxes, this module turns them into lines and text fragments.
//! Row-based views can supply measured leaves without a DOM. The same line
//! breaker and baseline placement return the source leaf for each fragment.
//!
//! The engine works in UTF-8 byte offsets and whole terminal cells. It has no
//! bidi reordering or grapheme segmentation (documented POC limits); cell
//! widths come from the document's width callback. Line fragments borrow their
//! text from the layout pass arena, which lives until the next solve.
//!
//! VS Code's `MonospaceLineBreaksComputer` is the editor-side reference for
//! the terminal width arithmetic, unbreakable-word fallback and the test
//! vectors (tabs, wide cells, CJK/Kinsoku, punctuation and `keepAll`). The
//! editor-only wrapping features stay in the ported view model; this module
//! implements the CSS/TermDOM contract used by the generic UI.

const std = @import("std");
const box = @import("box.zig");
const dom = @import("../dom/dom.zig");
const linebreak = @import("linebreak.zig");
const style = @import("../style/style.zig");
const text_engine = @import("../text/engine.zig");
const terminal_width = @import("../text_width.zig");

const Unit = style.LayoutUnit;

pub const Error = std.mem.Allocator.Error;

pub const EdgeSide = enum { start, end };

pub const Leaf = union(enum) {
    text: TextLeaf,
    atomic: AtomicLeaf,
    edge: EdgeLeaf,
};

pub const TextLeaf = struct {
    box: ?*box.LayoutBox = null,
    data: []const u8,
    text_style: style.TextStyle,
    font: text_engine.FontDesc = .{},
};

/// An inline-block/inline-flex item measured by layout.zig before line
/// breaking. `width` is the margin-box advance; the painted segment is the
/// border box inset by the margins.
pub const AtomicLeaf = struct {
    box: ?*box.LayoutBox = null,
    width: Unit,
    height: Unit,
    baseline: Unit,
    margin_left: Unit = Unit.zero,
    margin_right: Unit = Unit.zero,
};

/// A start/end edge of a non-atomic inline element. It contributes its
/// horizontal margin/padding/border to the line and lets layout.zig build the
/// element's per-line fragments.
pub const EdgeLeaf = struct {
    box: ?*box.LayoutBox = null,
    margin: Unit = Unit.zero,
    border: Unit = Unit.zero,
    padding: Unit = Unit.zero,
    side: EdgeSide,

    pub fn width(self: EdgeLeaf) Unit {
        return self.margin.add(self.border).add(self.padding).max(Unit.zero);
    }
};

pub const SegmentKind = enum { text, atomic, edge };

pub const Segment = struct {
    kind: SegmentKind,
    box: ?*box.LayoutBox,
    /// Index in the input run, including when a text leaf spans several lines.
    leaf_index: usize = 0,
    /// Painted bytes for a text segment, a slice of the processed run.
    text: []const u8 = "",
    /// Absolute cell position.
    x: Unit = Unit.zero,
    y: Unit = Unit.zero,
    width: Unit = Unit.zero,
    height: Unit = Unit.one,
    dy: Unit = Unit.zero,
    edge_side: EdgeSide = .start,
    /// Text advance before hanging-space trim, or margin-box advance.
    advance: Unit = Unit.zero,
    margin_left: Unit = Unit.zero,
};

pub const Line = struct {
    segments: []Segment,
    /// Top of the line box (absolute).
    y: Unit,
    /// Width of the line's content, excluding hanging spaces.
    width: Unit,
    /// Rows this line occupies.
    height: Unit,
    /// Row of the line's text from its top.
    text_top: Unit = Unit.zero,
    /// A soft wrap dropped a separator that text selection should restore.
    trailing_space: bool = false,
};

pub const Wrapped = struct {
    lines: []Line,
    max_line_width: Unit,
    height: Unit,
    wrapped: bool,
};

/// CSS text-overflow is a display operation, not a line-breaking operation.
/// Like WebKit's InlineDisplayLineBuilder, derive a marker and a visible end
/// from the completed line, without changing the line's text or geometry.
/// The terminal has only horizontal, logical left-to-right cell coordinates.
/// Atomic inline items are kept whole when making room for the marker.
pub fn lineEllipses(
    allocator: std.mem.Allocator,
    doc: *const dom.Document,
    wrapped: Wrapped,
    x: Unit,
    width: Unit,
) Error![]box.LineEllipsis {
    var records: std.ArrayList(box.LineEllipsis) = .empty;
    for (wrapped.lines) |line| {
        if (line.width.raw <= width.raw) continue;
        const right = x.add(width);
        const limit = right.sub(Unit.one); // U+2026 takes one terminal cell.
        var marker_x = x;
        var has_content = false;
        if (width.raw >= Unit.scale) for (line.segments) |segment| {
            const start = if (segment.kind == .atomic) segment.x.sub(segment.margin_left) else segment.x;
            const advance = if (segment.kind == .atomic) segment.advance else segment.width;
            const end = start.add(advance);
            if (end.raw <= limit.raw) {
                marker_x = end;
                if (segment.kind != .edge and advance.raw > 0) has_content = true;
                continue;
            }
            if (segment.kind == .text and start.raw < limit.raw) {
                // Layout has already processed whitespace, including expanding
                // tabs. Preserve complete Unicode graphemes at the cut.
                var clusters = terminal_width.iterator(segment.text);
                defer clusters.deinit();
                var fitted: Unit = Unit.zero;
                while (clusters.next()) |cluster| {
                    const columns = Unit.fromUsize(if (doc.measure_width == dom.defaultMeasureWidth)
                        @as(usize, cluster.columns)
                    else
                        doc.measureText(cluster.bytes));
                    if (start.add(fitted).add(columns).raw > limit.raw) break;
                    fitted = fitted.add(columns);
                }
                marker_x = start.add(fitted);
                has_content = has_content or fitted.raw > 0;
            }
            break;
        };
        try records.append(allocator, .{
            .x = if (has_content) x.max(marker_x) else right,
            .y = line.y,
            .height = line.height,
            .text_y = line.y.add(line.text_top),
            .marker = has_content,
        });
    }
    return records.toOwnedSlice(allocator);
}

const MeasureWidth = *const fn (u21) u2;

pub const Options = struct {
    allocator: std.mem.Allocator,
    doc: ?*const dom.Document = null,
    tables: *const linebreak.LineBreakTables,
    text_style: style.TextStyle,
    text_align: style.TextAlign,
    font: text_engine.FontDesc = .{},
    max_width: Unit,
    tab_size: usize,
    origin_x: Unit,
    origin_y: Unit,

    fn measureWidth(self: Options) MeasureWidth {
        return if (self.doc) |doc| doc.measure_width else dom.defaultMeasureWidth;
    }

    fn customEngine(self: Options) ?text_engine.TextEngine {
        const doc = self.doc orelse return null;
        const engine = doc.customTextEngine() orelse return null;
        return if (engine.is_cell_based) null else engine;
    }
};

const ItemKind = enum { text, atomic, edge, newline };

const Item = struct {
    kind: ItemKind,
    leaf_index: usize,
    start: usize = 0,
    end: usize = 0,
    width: Unit = Unit.zero,
};

const Processed = struct {
    text: []u8,
    /// Per-byte cell widths captured while rendering, parallel to `text`.
    /// Continuation bytes, control bytes and newlines are 0; a decoded
    /// codepoint is measured once at its lead byte. `widths` is a view into
    /// the run's layout-arena allocation, trimmed together with `text` by
    /// `trimRunEdges`, so it stays valid until the next solve. Like `text` it
    /// is not freed by `layoutRun`: segments borrow both.
    widths: []u8,
    items: []Item,
    prefix: []style.LayoutUnit,
    keeps_end_spaces: bool,
    has_newline: bool,
    has_non_text_items: bool,
    has_edge_items: bool,
    all_suppress_wrap: bool,
    any_suppresses_wrap: bool,
    any_break_anywhere: bool,

    fn measure(self: *const Processed, start: usize, end: usize) Unit {
        std.debug.assert(start <= end and end <= self.text.len);
        return self.prefix[end].sub(self.prefix[start]);
    }
};

const Processing = struct {
    text: std.ArrayList(u8) = .empty,
    /// Parallel per-byte widths, filled by `renderLeaf` while the rendered
    /// bytes are appended. `buildPrefix` consumes these directly, so the run
    /// is never decoded or measured a second time.
    widths: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Item) = .empty,
    column: Unit = Unit.zero,
};

pub fn layoutRun(options: Options, leaves: []const Leaf) Error!Wrapped {
    if (options.customEngine()) |engine| {
        return layoutRunWithEngine(options, engine, leaves);
    }
    const allocator = options.allocator;
    if (leaves.len == 1) {
        if (leaves[0] == .text) {
            if (try tryFastSingleAsciiLeaf(options, leaves[0].text)) |wrapped| {
                return wrapped;
            }
        }
    }

    var processed = try processWhitespace(options, leaves);
    // Every segment borrows `processed.text`; `text`/`widths` are views of the
    // caller's layout arena and stay valid until the next solve. Only the
    // lists that are rebuilt per run are freed here.
    defer allocator.free(processed.items);

    // A suppressed-wrap run with no hard newline, or any run with no hard
    // breaks whose measured width already fits on one line, skips the width
    // prefix, UAX #14 break list and fitting search.
    if ((!processed.has_newline and processed.all_suppress_wrap) or
        fitsSingleLine(options, &processed, leaves))
    {
        return buildSingleLine(options, &processed, leaves);
    }

    processed.prefix = try buildPrefix(allocator, processed.text.len, processed.widths, processed.items, processed.has_non_text_items);
    defer allocator.free(processed.prefix);

    var breaks: std.ArrayList(linebreak.Break) = .empty;
    defer breaks.deinit(allocator);
    var emergency_breaks: std.ArrayList(usize) = .empty;
    defer emergency_breaks.deinit(allocator);
    const has_required_break = try findBreaks(options, &processed, leaves, &breaks, &emergency_breaks);

    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);
    const result = try buildLines(options, &processed, breaks.items, emergency_breaks.items, leaves, has_required_break, &lines);
    return .{
        .lines = try lines.toOwnedSlice(allocator),
        .max_line_width = result.max_line_width,
        .height = result.height,
        .wrapped = result.wrapped,
    };
}

fn tryFastSingleAsciiLeaf(options: Options, text_leaf: TextLeaf) Error!?Wrapped {
    const data = text_leaf.data;
    if (data.len == 0) {
        return .{ .lines = &.{}, .max_line_width = Unit.zero, .height = Unit.zero, .wrapped = false };
    }
    if (options.measureWidth() != dom.defaultMeasureWidth) return null;
    if (data[0] == ' ' or data[data.len - 1] == ' ') return null;

    const width = Unit.fromUsize(data.len);
    const wraps = text_leaf.text_style.white_space != .nowrap and text_leaf.text_style.white_space != .pre;
    if (wraps and width.raw > options.max_width.raw) return null;

    const preserves_spaces = text_leaf.text_style.preservesSpaces();
    var prev_space = false;
    for (data) |byte| {
        if (byte < 0x20 or byte >= 0x7f) return null;
        if (!preserves_spaces) {
            if (byte == ' ') {
                if (prev_space) return null;
                prev_space = true;
            } else {
                prev_space = false;
            }
        }
    }

    const allocator = options.allocator;
    const text_copy = try allocator.dupe(u8, data);
    const segments = try allocator.alloc(Segment, 1);
    const offset = alignOffset(options.text_align, options.max_width, width);
    segments[0] = .{
        .kind = .text,
        .box = text_leaf.box,
        .text = text_copy,
        .x = options.origin_x.add(offset),
        .y = options.origin_y,
        .width = width,
        .advance = width,
    };
    const lines = try allocator.alloc(Line, 1);
    lines[0] = .{
        .segments = segments,
        .y = options.origin_y,
        .width = width,
        .height = Unit.one,
        .text_top = Unit.zero,
    };
    return .{
        .lines = lines,
        .max_line_width = width,
        .height = Unit.one,
        .wrapped = false,
    };
}

fn hasUax14HardBreak(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const b = text[i];
        if (b == '\n' or b == '\r' or b == 0x0b or b == 0x0c) return true;
        if (b == 0xc2 and i + 1 < text.len and text[i + 1] == 0x85) return true; // NEL
        if (b == 0xe2 and i + 2 < text.len and text[i + 1] == 0x80 and
            (text[i + 2] == 0xa8 or text[i + 2] == 0xa9)) return true; // LS / PS
    }
    return false;
}

fn fitsSingleLine(options: Options, processed: *const Processed, leaves: []const Leaf) bool {
    if (processed.has_newline) return false;
    const text_len = processed.text.len;
    if (text_len == 0) return true;
    const hang = hangingSpaces(processed, leaves, 0, text_len, 0);
    const limit = text_len - hang;
    const max_raw = options.max_width.raw;
    var total_raw: i32 = 0;
    if (!processed.has_non_text_items) {
        for (processed.widths[0..limit]) |w| {
            total_raw += @as(i32, w) * Unit.one.raw;
            if (total_raw > max_raw) return false;
        }
    } else {
        for (processed.items) |item| {
            if (item.start >= limit) break;
            const end = @min(item.end, limit);
            if (item.start >= end) continue;
            switch (item.kind) {
                .text => {
                    for (processed.widths[item.start..end]) |w| {
                        total_raw += @as(i32, w) * Unit.one.raw;
                        if (total_raw > max_raw) return false;
                    }
                },
                .atomic, .edge => {
                    total_raw += item.width.raw;
                    if (total_raw > max_raw) return false;
                },
                .newline => {},
            }
        }
    }
    return !hasUax14HardBreak(processed.text);
}

fn processWhitespace(options: Options, leaves: []const Leaf) Error!Processed {
    const allocator = options.allocator;
    var processing = Processing{};
    errdefer processing.text.deinit(allocator);
    errdefer processing.widths.deinit(allocator);
    defer processing.items.deinit(allocator);

    // Collapsing only ever shrinks a leaf, so its raw bytes bound the usual
    // output; tab expansion and invalid-UTF-8 re-encoding may grow past it,
    // and the lists then grow amortized.
    const capacity = processedCapacity(leaves);
    try processing.text.ensureTotalCapacity(allocator, capacity);
    try processing.widths.ensureTotalCapacity(allocator, capacity);
    try processing.items.ensureTotalCapacityPrecise(allocator, leaves.len);

    var keeps_end_spaces = false;
    var has_newline = false;
    var has_non_text_items = false;
    var has_edge_items = false;
    var all_suppress_wrap = options.text_style.suppressesWrap();
    var any_suppresses_wrap = false;
    var any_break_anywhere = false;

    for (leaves, 0..) |leaf, leaf_index| {
        switch (leaf) {
            .text => |text_leaf| {
                const ts = text_leaf.text_style;
                if (ts.white_space == .pre or ts.white_space == .break_spaces) keeps_end_spaces = true;
                if (ts.suppressesWrap()) {
                    any_suppresses_wrap = true;
                } else {
                    all_suppress_wrap = false;
                }
                if (!any_break_anywhere and leafAllowsBreakAnywhere(ts, options.max_width)) {
                    any_break_anywhere = true;
                }
                const start = processing.text.items.len;
                // Boundary whitespace collapses only where this leaf's
                // white-space collapses at all (css-text-3 §4.1.1). The drop
                // is applied after rendering, once the leaf's first rendered
                // byte is known.
                const drop_leading_space = !ts.preservesSpaces() and
                    start > 0 and processing.text.items[start - 1] == ' ';
                try renderLeaf(
                    allocator,
                    options.measureWidth(),
                    text_leaf.data,
                    ts,
                    options.tab_size,
                    &processing,
                );
                if (drop_leading_space and processing.text.items.len > start and
                    processing.text.items[start] == ' ')
                {
                    // The dropped byte was measured into `column` above, so
                    // the tab-stop column stays exactly as before.
                    removeByte(&processing.text, start);
                    removeByte(&processing.widths, start);
                }
                const end = processing.text.items.len;
                if (!has_newline and (ts.preservesSpaces() or ts.white_space == .pre_line)) {
                    if (std.mem.indexOfScalar(u8, processing.text.items[start..end], '\n') != null) {
                        has_newline = true;
                    }
                }
                processing.items.appendAssumeCapacity(.{
                    .kind = .text,
                    .leaf_index = leaf_index,
                    .start = start,
                    .end = end,
                });
            },
            .atomic => |atomic| {
                has_non_text_items = true;
                const start = processing.text.items.len;
                try processing.text.appendSlice(allocator, "\u{fffc}");
                try processing.widths.appendNTimes(allocator, 0, 3);
                processing.items.appendAssumeCapacity(.{
                    .kind = .atomic,
                    .leaf_index = leaf_index,
                    .start = start,
                    .end = processing.text.items.len,
                    .width = atomic.width.max(Unit.zero),
                });
                processing.column = processing.column.add(atomic.width);
            },
            .edge => |edge| {
                has_non_text_items = true;
                has_edge_items = true;
                const start = processing.text.items.len;
                try processing.text.appendSlice(allocator, "\u{fffc}");
                try processing.widths.appendNTimes(allocator, 0, 3);
                processing.items.appendAssumeCapacity(.{
                    .kind = .edge,
                    .leaf_index = leaf_index,
                    .start = start,
                    .end = processing.text.items.len,
                    .width = edge.width(),
                });
                processing.column = processing.column.add(edge.width());
            },
        }
    }

    // `text` and `widths` live in the caller's scratch arena; returning their
    // slices directly avoids `toOwnedSlice` copies when `len < capacity`.
    var text = processing.text.items;
    var widths = processing.widths.items;
    const items = try processing.items.toOwnedSlice(allocator);

    const trimmed = trimRunEdges(leaves, text, widths, items);
    text = trimmed.text;
    widths = trimmed.widths;
    // `text`/`widths` are views of the arena allocations above; the item
    // offsets rewritten by `trimRunEdges` are in the same trimmed space.
    return .{
        .text = text,
        .widths = widths,
        .items = items,
        .prefix = &.{},
        .keeps_end_spaces = keeps_end_spaces,
        .has_newline = has_newline,
        .has_non_text_items = has_non_text_items,
        .has_edge_items = has_edge_items,
        .all_suppress_wrap = all_suppress_wrap,
        .any_suppresses_wrap = any_suppresses_wrap,
        .any_break_anywhere = any_break_anywhere,
    };
}

fn processedCapacity(leaves: []const Leaf) usize {
    var total: usize = 0;
    for (leaves) |leaf| {
        switch (leaf) {
            .text => |text_leaf| total += text_leaf.data.len,
            .atomic, .edge => total += 3, // U+FFFC placeholder
        }
    }
    return total;
}

fn removeByte(list: *std.ArrayList(u8), index: usize) void {
    const len = list.items.len;
    std.debug.assert(index < len);
    std.mem.copyForwards(u8, list.items[index .. len - 1], list.items[index + 1 ..]);
    list.shrinkRetainingCapacity(len - 1);
}

/// Default-measure counterpart of the loop below for runs containing non-ASCII
/// text. One measured grapheme cluster is appended at a time; its columns are
/// recorded on the cluster's first byte and zero on the remaining bytes, so
/// the per-byte width prefix keeps summing terminal cells.
fn renderLeafUnicode(
    allocator: std.mem.Allocator,
    measure_width: MeasureWidth,
    data: []const u8,
    text_style: style.TextStyle,
    tab_size: usize,
    processing: *Processing,
) Error!void {
    const preserving = text_style.preservesSpaces();
    const pre_line = text_style.white_space == .pre_line;
    const space_width: u8 = @intCast(measure_width(' '));

    var iterator = terminal_width.iterator(data);
    defer iterator.deinit();

    var collapsed = false;
    while (true) {
        const run = iterator.takeAsciiRun();
        if (run.len > 0) {
            if (preserving or ((!collapsed or run[0] != ' ') and std.mem.indexOf(u8, run, "  ") == null)) {
                try processing.text.appendSlice(allocator, run);
                try processing.widths.appendNTimes(allocator, 1, run.len);
                processing.column = processing.column.add(Unit.fromUsize(run.len));
                collapsed = !preserving and run[run.len - 1] == ' ';
            } else {
                for (run) |byte| {
                    if (byte == ' ' and collapsed) continue;
                    try appendByte(processing, allocator, byte, 1);
                    processing.column = processing.column.add(Unit.one);
                    collapsed = byte == ' ';
                }
            }
            continue;
        }
        const cluster = iterator.next() orelse break;
        const bytes = cluster.bytes;
        if (bytes.len == 1 and bytes[0] < 0x80) {
            const byte = bytes[0];
            if (byte == '\n') {
                if (preserving or pre_line) {
                    try appendByte(processing, allocator, '\n', 0);
                    processing.column = Unit.zero;
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            if (byte == '\t') {
                if (preserving) {
                    const column: usize = @intCast(@max(0, processing.column.floor()));
                    const next = dom.nextTabStop(column, tab_size);
                    const cells = @max(1, next - column);
                    try appendSpaces(processing, allocator, cells, space_width);
                    processing.column = processing.column.add(Unit.fromUsize(cells));
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            if (byte == ' ' or byte == '\r' or byte == 0x0c) {
                if (preserving) {
                    try appendByte(processing, allocator, byte, if (byte == ' ') space_width else 0);
                    processing.column = processing.column.add(Unit.one);
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            if (byte < 0x20 or byte == 0x7f) {
                try appendByte(processing, allocator, byte, 0);
                processing.column = processing.column.add(Unit.one);
                collapsed = false;
                continue;
            }
            try appendByte(processing, allocator, byte, 1);
            processing.column = processing.column.add(Unit.one);
            collapsed = false;
            continue;
        }

        try processing.text.appendSlice(allocator, bytes);
        try processing.widths.append(allocator, cluster.columns);
        if (bytes.len > 1) try processing.widths.appendNTimes(allocator, 0, bytes.len - 1);
        processing.column = processing.column.add(Unit.fromUsize(cluster.columns));
        collapsed = false;
    }
}

fn renderLeaf(
    allocator: std.mem.Allocator,
    measure_width: MeasureWidth,
    data: []const u8,
    text_style: style.TextStyle,
    tab_size: usize,
    processing: *Processing,
) Error!void {
    // Non-ASCII runs measured by the default terminal policy go through the
    // grapheme-cluster path so a two-column CJK glyph, a combining sequence or
    // an emoji ZWJ sequence contributes exactly its terminal width. Custom
    // measurers keep the historical per-codepoint path below.
    if (measure_width == dom.defaultMeasureWidth and terminal_width.hasNonAscii(data)) {
        return renderLeafUnicode(allocator, measure_width, data, text_style, tab_size, processing);
    }

    const preserving = text_style.preservesSpaces();
    const pre_line = text_style.white_space == .pre_line;
    const space_width: u8 = @intCast(measure_width(' '));

    // Verbatim fast path: a preserving, single-line, pure-ASCII leaf whose
    // document measures every codepoint as one cell. Every byte is then one
    // codepoint, re-encoding is the identity, and the width is 1 (0 for
    // control bytes) — exactly what the decoder loop below produces.
    if (preserving and measure_width == dom.defaultMeasureWidth and
        isPlainSingleLineAscii(data))
    {
        const base = processing.widths.items.len;
        try processing.text.appendSlice(allocator, data);
        try processing.widths.resize(allocator, base + data.len);
        for (data, 0..) |byte, index| {
            processing.widths.items[base + index] = if (byte < 0x20 or byte == 0x7f) 0 else 1;
        }
        processing.column = processing.column.add(Unit.fromUsize(data.len));
        return;
    }

    const default_width = measure_width == dom.defaultMeasureWidth;
    var offset: usize = 0;
    var collapsed = false;
    while (offset < data.len) {
        const byte = data[offset];
        if (byte < 0x80) {
            // Fast path for contiguous printable non-space ASCII runs: no
            // UTF-8 decoding, re-encoding, or indirect width calls.
            if (byte >= 0x21 and byte < 0x7f) {
                const run_start = offset;
                offset += 1;
                while (offset < data.len and data[offset] >= 0x21 and data[offset] < 0x7f) : (offset += 1) {}
                const run = data[run_start..offset];
                const base = processing.widths.items.len;
                try processing.text.appendSlice(allocator, run);
                try processing.widths.resize(allocator, base + run.len);
                if (default_width) {
                    @memset(processing.widths.items[base .. base + run.len], 1);
                    processing.column = processing.column.add(Unit.fromUsize(run.len));
                } else {
                    var total_w: usize = 0;
                    for (run, 0..) |ch, idx| {
                        const w = measure_width(ch);
                        processing.widths.items[base + idx] = @intCast(w);
                        total_w += w;
                    }
                    processing.column = processing.column.add(Unit.fromUsize(total_w));
                }
                collapsed = false;
                continue;
            }
            offset += 1;
            if (byte == '\n') {
                if (preserving or pre_line) {
                    try appendByte(processing, allocator, '\n', 0);
                    processing.column = Unit.zero;
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            if (byte == '\t') {
                if (preserving) {
                    const column: usize = @intCast(@max(0, processing.column.floor()));
                    const next = dom.nextTabStop(column, tab_size);
                    const cells = @max(1, next - column);
                    try appendSpaces(processing, allocator, cells, space_width);
                    processing.column = processing.column.add(Unit.fromUsize(cells));
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            if (byte == ' ' or byte == '\r' or byte == 0x0c) {
                if (preserving) {
                    try appendByte(processing, allocator, byte, if (byte == ' ') space_width else 0);
                    processing.column = processing.column.add(Unit.fromUsize(if (default_width) @as(u2, 1) else measure_width(byte)));
                    collapsed = false;
                } else {
                    if (!collapsed) {
                        try appendByte(processing, allocator, ' ', space_width);
                        processing.column = processing.column.add(Unit.one);
                    }
                    collapsed = true;
                }
                continue;
            }
            // Control ASCII byte (< 0x20 or 0x7f).
            try appendByte(processing, allocator, byte, 0);
            processing.column = processing.column.add(Unit.fromUsize(if (default_width) @as(u2, 1) else measure_width(byte)));
            collapsed = false;
            continue;
        }

        const start = offset;
        const decoded = dom.decodeAt(data, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;
        const cp = decoded.cp;
        const width: u8 = @intCast(if (default_width) @as(u2, 1) else measure_width(cp));
        if (decoded.len > 1) {
            // `decodeAt` already validated the multi-byte UTF-8 sequence;
            // copy the source bytes directly instead of re-encoding.
            try processing.text.appendSlice(allocator, data[start..offset]);
            try processing.widths.append(allocator, width);
            try processing.widths.appendNTimes(allocator, 0, decoded.len - 1);
        } else {
            try appendCodepoint(processing, allocator, measure_width, cp, width);
        }
        processing.column = processing.column.add(Unit.fromUsize(width));
        collapsed = false;
    }
}

fn isPlainSingleLineAscii(data: []const u8) bool {
    for (data) |byte| {
        if (byte >= 0x80) return false;
        switch (byte) {
            '\n', '\t', '\r', 0x0c => return false,
            else => {},
        }
    }
    return true;
}

fn appendByte(
    processing: *Processing,
    allocator: std.mem.Allocator,
    byte: u8,
    width: u8,
) Error!void {
    try processing.text.append(allocator, byte);
    try processing.widths.append(allocator, width);
}

fn appendSpaces(
    processing: *Processing,
    allocator: std.mem.Allocator,
    count: usize,
    width: u8,
) Error!void {
    try processing.text.appendNTimes(allocator, ' ', count);
    try processing.widths.appendNTimes(allocator, width, count);
}

fn appendCodepoint(
    processing: *Processing,
    allocator: std.mem.Allocator,
    measure_width: MeasureWidth,
    cp: u21,
    width: u8,
) Error!void {
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(cp, &buffer) catch {
        // `decodeAt` yields either a valid scalar value or a raw byte, so this
        // fallback is defensive; keep the historical `?` substitution.
        try appendByte(processing, allocator, '?', @intCast(measure_width('?')));
        return;
    };
    try processing.text.appendSlice(allocator, buffer[0..length]);
    try processing.widths.append(allocator, width);
    try processing.widths.appendNTimes(allocator, 0, length - 1);
}

fn trimRunEdges(leaves: []const Leaf, text: []u8, widths: []u8, items: []Item) struct {
    text: []u8,
    widths: []u8,
} {
    std.debug.assert(text.len == widths.len);
    if (text.len == 0 or (text[0] != ' ' and text[text.len - 1] != ' ')) {
        return .{ .text = text, .widths = widths };
    }
    var guard_start: usize = text.len;
    var guard_end: usize = 0;
    for (items) |item| {
        if (item.kind != .text) continue;
        const leaf = switch (leaves[item.leaf_index]) {
            .text => |text_leaf| text_leaf,
            else => continue,
        };
        if (leaf.text_style.preservesSpaces()) {
            guard_start = @min(guard_start, item.start);
            guard_end = @max(guard_end, item.end);
        }
    }

    var trim_start: usize = 0;
    while (trim_start < text.len and text[trim_start] == ' ' and
        trim_start < guard_start) : (trim_start += 1)
    {}
    var trim_end: usize = text.len;
    while (trim_end > trim_start and text[trim_end - 1] == ' ' and
        trim_end > guard_end) : (trim_end -= 1)
    {}

    if (trim_start == 0 and trim_end == text.len) return .{ .text = text, .widths = widths };

    for (items) |*item| {
        item.start = clamp(item.start, trim_start, trim_end) - trim_start;
        item.end = clamp(item.end, trim_start, trim_end) - trim_start;
    }
    return .{ .text = text[trim_start..trim_end], .widths = widths[trim_start..trim_end] };
}

fn clamp(value: usize, low: usize, high: usize) usize {
    return @max(low, @min(value, high));
}

/// Builds the cumulative cell-width prefix from the widths `renderLeaf`
/// captured, adding each atomic/edge item's margin-box width at its first
/// byte. This replaces re-decoding and re-measuring the run: one pass, no
/// width-callback invocations, and no side index buffer.
fn buildPrefix(
    allocator: std.mem.Allocator,
    text_len: usize,
    widths: []const u8,
    items: []const Item,
    has_non_text_items: bool,
) Error![]style.LayoutUnit {
    std.debug.assert(widths.len == text_len);
    const prefix = try allocator.alloc(style.LayoutUnit, text_len + 1);
    prefix[0] = style.LayoutUnit.zero;
    if (!has_non_text_items) {
        var acc: i32 = 0;
        for (widths, 0..) |width, index| {
            acc += @as(i32, width) * Unit.one.raw;
            prefix[index + 1] = .{ .raw = acc };
        }
        return prefix;
    }
    var item_index: usize = 0;
    for (widths, 0..) |width, index| {
        const step = if (takeItemWidth(items, &item_index, index)) |item_width|
            item_width
        else
            Unit.fromUsize(width);
        prefix[index + 1] = prefix[index].add(step);
    }
    return prefix;
}

/// Returns the width an atomic/edge item contributes at `position` and
/// consumes it; `null` for text items and positions without an item boundary.
fn takeItemWidth(items: []const Item, index: *usize, position: usize) ?Unit {
    while (index.* < items.len and items[index.*].end <= position) index.* += 1;
    if (index.* >= items.len or items[index.*].start != position) return null;
    const item = items[index.*];
    return switch (item.kind) {
        .atomic, .edge => item.width,
        else => null,
    };
}

fn findBreaks(
    options: Options,
    processed: *const Processed,
    leaves: []const Leaf,
    breaks: *std.ArrayList(linebreak.Break),
    emergency_breaks: *std.ArrayList(usize),
) Error!bool {
    const allocator = options.allocator;

    if (processed.all_suppress_wrap) {
        // Preserving leaves are the only ones that leave '\n' in the run;
        // `layoutRun` sends the newline-free runs through the fast path.
        var has_required = false;
        if (processed.has_newline) {
            try appendForcedNewlines(allocator, breaks, processed.text);
            has_required = breaks.items.len > 0;
        }
        if (breaks.items.len == 0 or breaks.items[breaks.items.len - 1].position != processed.text.len) {
            try breaks.append(allocator, .{ .position = processed.text.len, .required = false });
        }
        return has_required;
    }

    // Reserve approximate word-break capacity once to avoid repeated arena
    // growth copies while UAX #14 collects break opportunities.
    try breaks.ensureTotalCapacity(allocator, @max(@as(usize, 8), processed.text.len / 6));

    // `stripEdges` borrows the run when there are no inline edges, so the
    // common paragraph has no text or map copy before UAX #14.
    const stripped = try stripEdges(allocator, processed);
    defer stripped.deinit(allocator);
    try linebreak.collect(allocator, options.tables, stripped.text, breaks);
    var needs_sort = false;
    if (stripped.map) |map| {
        for (breaks.items) |*item| {
            item.position = if (item.position >= map.len) processed.text.len else map[item.position];
        }
        needs_sort = true;
    }
    if (processed.has_newline) {
        const before_newlines = breaks.items.len;
        try appendForcedNewlines(allocator, breaks, processed.text);
        if (breaks.items.len != before_newlines) needs_sort = true;
    }

    // CSS Text §5.4: overflow-wrap adds emergency break opportunities,
    // used only when no ordinary opportunity fits. word-break: break-all
    // instead adds ordinary opportunities. Keep the two lists separate so
    // an intact word moves to the next line rather than splitting to fill
    // the remaining space.
    if (processed.any_break_anywhere) {
        const before_anywhere = breaks.items.len;
        for (processed.items) |item| {
            if (item.kind != .text) continue;
            const leaf = switch (leaves[item.leaf_index]) {
                .text => |text_leaf| text_leaf,
                else => continue,
            };
            if (!leafAllowsBreakAnywhere(leaf.text_style, options.max_width)) continue;
            var at = item.start;
            while (at < item.end) {
                const decoded = dom.decodeAt(processed.text, at);
                if (decoded.len == 0) break;
                at += decoded.len;
                if (at >= processed.text.len) continue;
                if (leaf.text_style.word_break == .break_all) {
                    if (at < item.end) try breaks.append(allocator, .{ .position = at, .required = false });
                } else {
                    try emergency_breaks.append(allocator, at);
                }
            }
        }
        if (breaks.items.len != before_anywhere) needs_sort = true;
    }

    // `white-space: nowrap` applies to the text it styles, not the whole line;
    // when no leaf suppresses wrapping the filter cannot drop anything.
    if (processed.any_suppresses_wrap) {
        var write: usize = 0;
        for (breaks.items) |item| {
            if (!item.required and breakInsideNoWrap(processed.items, leaves, item.position)) continue;
            breaks.items[write] = item;
            write += 1;
        }
        breaks.shrinkRetainingCapacity(write);
    }

    if (breaks.items.len == 0 or breaks.items[breaks.items.len - 1].position != processed.text.len) {
        try breaks.append(allocator, .{ .position = processed.text.len, .required = false });
        if (breaks.items.len > 1 and breaks.items[breaks.items.len - 2].position > processed.text.len) {
            needs_sort = true;
        }
    }
    if (needs_sort) {
        sortBreaks(breaks.items);
        dedupeBreaksInPlace(breaks);
    }
    var has_required = false;
    for (breaks.items) |item| {
        if (item.required) {
            has_required = true;
            break;
        }
    }
    return has_required;
}

fn appendForcedNewlines(
    allocator: std.mem.Allocator,
    breaks: *std.ArrayList(linebreak.Break),
    text: []const u8,
) Error!void {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '\n')) |index| {
        try breaks.append(allocator, .{ .position = index + 1, .required = true });
        at = index + 1;
    }
}

const Stripped = struct {
    /// Text the UAX #14 pass runs over. Borrowed from `Processed.text` when
    /// the run has no inline edges.
    text: []u8,
    /// Maps a stripped byte offset back to `Processed.text`; null means the
    /// identity mapping (no inline edges).
    map: ?[]usize,
    borrowed: bool,

    fn deinit(self: Stripped, allocator: std.mem.Allocator) void {
        if (!self.borrowed) allocator.free(self.text);
        if (self.map) |map| allocator.free(map);
    }
};

fn stripEdges(allocator: std.mem.Allocator, processed: *const Processed) Error!Stripped {
    if (!processed.has_edge_items) {
        return .{ .text = processed.text, .map = null, .borrowed = true };
    }
    var text: std.ArrayList(u8) = .empty;
    var map: std.ArrayList(usize) = .empty;
    defer text.deinit(allocator);
    defer map.deinit(allocator);
    try text.ensureTotalCapacity(allocator, processed.text.len);
    try map.ensureTotalCapacity(allocator, processed.text.len + 1);
    var item_index: usize = 0;
    for (processed.text, 0..) |byte, index| {
        while (item_index < processed.items.len and
            processed.items[item_index].end <= index)
        {
            item_index += 1;
        }
        if (item_index < processed.items.len) {
            const item = processed.items[item_index];
            if (item.kind == .edge and item.start <= index) continue;
        }
        text.appendAssumeCapacity(byte);
        map.appendAssumeCapacity(index);
    }
    map.appendAssumeCapacity(processed.text.len);
    const stripped_text = try text.toOwnedSlice(allocator);
    errdefer allocator.free(stripped_text);
    return .{
        .text = stripped_text,
        .map = try map.toOwnedSlice(allocator),
        .borrowed = false,
    };
}

fn breakInsideNoWrap(items: []const Item, leaves: []const Leaf, position: usize) bool {
    for (items) |item| {
        if (item.kind != .text) continue;
        if (position <= item.start or position >= item.end) continue;
        const leaf = switch (leaves[item.leaf_index]) {
            .text => |text_leaf| text_leaf,
            else => continue,
        };
        if (leaf.text_style.suppressesWrap()) return true;
    }
    return false;
}

fn sortBreaks(breaks: []linebreak.Break) void {
    std.mem.sort(linebreak.Break, breaks, {}, lessBreak);
}

fn lessBreak(_: void, a: linebreak.Break, b: linebreak.Break) bool {
    if (a.position != b.position) return a.position < b.position;
    return @intFromBool(a.required) > @intFromBool(b.required);
}

/// Deduplicates in place (the break list is already sorted): the first entry
/// at a position wins and inherits `required` from any duplicate.
fn dedupeBreaksInPlace(breaks: *std.ArrayList(linebreak.Break)) void {
    var write: usize = 0;
    for (breaks.items) |item| {
        if (write > 0 and breaks.items[write - 1].position == item.position) {
            if (item.required) breaks.items[write - 1].required = true;
            continue;
        }
        breaks.items[write] = item;
        write += 1;
    }
    breaks.shrinkRetainingCapacity(write);
}

const RunMetrics = struct {
    max_line_width: Unit,
    height: Unit,
    wrapped: bool,
};

fn buildLines(
    options: Options,
    processed: *const Processed,
    breaks: []const linebreak.Break,
    emergency_breaks: []const usize,
    leaves: []const Leaf,
    has_required_break: bool,
    lines: *std.ArrayList(Line),
) Error!RunMetrics {
    const allocator = options.allocator;
    var max_line_width: Unit = Unit.zero;
    var current_y: Unit = Unit.zero;
    var wrapped = false;
    var line_start: usize = 0;
    var cursor: usize = 0;
    var emergency_cursor: usize = 0;
    // Monotonic hint into `processed.items`; `collectSegments` leaves it on
    // the item that crosses the next line, so a paragraph does not rescan all
    // item runs for every line (or every fitting search step).
    var item_cursor: usize = 0;

    var next_required_buf: ?[]usize = null;
    if (has_required_break) {
        const buf = try allocator.alloc(usize, breaks.len + 1);
        buf[breaks.len] = breaks.len;
        var index = breaks.len;
        while (index > 0) {
            index -= 1;
            buf[index] = if (breaks[index].required) index else buf[index + 1];
        }
        next_required_buf = buf;
    }
    defer if (next_required_buf) |buf| allocator.free(buf);

    while (line_start < processed.text.len) {
        var best_break = line_start;
        while (cursor < breaks.len and breaks[cursor].position <= line_start) cursor += 1;

        // Galloping search from `cursor` to bracket the last fitting break
        // near the start of the line before binary-searching the small range.
        var low = cursor;
        var high = breaks.len;
        if (low < high) {
            var step: usize = 8;
            while (true) {
                const probe = @min(low + step, high - 1);
                const end = breaks[probe].position;
                const hang = hangingSpaces(processed, leaves, line_start, end, item_cursor);
                if (processed.measure(line_start, end - hang).raw <= options.max_width.raw) {
                    low = probe + 1;
                    if (low >= high) break;
                    step <<= 1;
                } else {
                    high = probe;
                    break;
                }
            }
            while (low < high) {
                const mid = (low + high) >> 1;
                const end = breaks[mid].position;
                const hang = hangingSpaces(processed, leaves, line_start, end, item_cursor);
                if (processed.measure(line_start, end - hang).raw <= options.max_width.raw) {
                    low = mid + 1;
                } else {
                    high = mid;
                }
            }
        }
        const last_fitting: ?usize = if (low > cursor) low - 1 else null;

        const required = if (next_required_buf) |buf| buf[cursor] else breaks.len;
        const chosen = if (last_fitting) |fitting|
            if (required <= fitting) required else fitting
        else
            null;
        if (chosen) |slot| {
            if (slot >= cursor) best_break = breaks[slot].position;
        }

        if (best_break == line_start) {
            // Only a word that cannot fit on an empty line may use an
            // emergency break, and only where its text style allows it.
            const next_break = if (cursor < breaks.len) breaks[cursor].position else processed.text.len;
            while (emergency_cursor < emergency_breaks.len and emergency_breaks[emergency_cursor] <= line_start) emergency_cursor += 1;
            best_break = next_break;
            low = emergency_cursor;
            high = emergency_breaks.len;
            while (low < high) {
                const mid = (low + high) >> 1;
                const end = emergency_breaks[mid];
                if (end < next_break and processed.measure(line_start, end).raw <= options.max_width.raw) {
                    low = mid + 1;
                } else {
                    high = mid;
                }
            }
            if (low > emergency_cursor) {
                best_break = emergency_breaks[low - 1];
            } else if (emergency_cursor < emergency_breaks.len) {
                // A single cell-wide unit may itself overflow (e.g. a
                // two-cell glyph in a one-cell box). Still advance.
                best_break = @min(next_break, emergency_breaks[emergency_cursor]);
            }
        }

        const hang = hangingSpaces(processed, leaves, line_start, best_break, item_cursor);
        const line_width = processed.measure(line_start, best_break - hang);
        var segments: std.ArrayList(Segment) = .empty;
        errdefer segments.deinit(allocator);
        // Count only the items overlapping `[line_start, best_break)` instead
        // of reserving `leaves.len` per wrapped line (which explodes memory on
        // multi-thousand-span runs).
        const seg_count = countLineSegments(processed.items, line_start, best_break, item_cursor);
        try segments.ensureTotalCapacityPrecise(allocator, seg_count);
        try collectSegments(allocator, processed, leaves, line_start, best_break, &segments, &item_cursor);

        if (try placeLine(options, hang, line_width, current_y, &segments)) |line| {
            try lines.append(allocator, line);
            max_line_width = max_line_width.max(line.width);
            current_y = current_y.add(line.height);
        } else {
            segments.deinit(allocator);
        }

        if (best_break < processed.text.len and
            (best_break == 0 or processed.text[best_break - 1] != '\n'))
        {
            wrapped = true;
        }
        line_start = best_break;
        if (best_break == 0) break;
    }

    return .{ .max_line_width = max_line_width, .height = current_y, .wrapped = wrapped };
}

/// Places one line from its measured segments: hanging-space trim, line box
/// height from the atomic baselines, text-align offset and per-segment x/y.
/// Shared with the single-line fast path so the two cannot drift apart.
/// Returns null when the line produced no segments (for example a bare
/// forced newline), which emits no line box.
fn placeLine(
    options: Options,
    hang: usize,
    line_width: Unit,
    current_y: Unit,
    segments: *std.ArrayList(Segment),
) Error!?Line {
    if (hang > 0) {
        var segment_index = segments.items.len;
        while (segment_index > 0) {
            segment_index -= 1;
            if (segments.items[segment_index].kind != .text) continue;
            const segment = &segments.items[segment_index];
            segment.width =
                segment.width.sub(Unit.fromUsize(hang)).max(Unit.zero);
            var trim = hang;
            while (trim > 0 and segment.text.len > 0 and
                segment.text[segment.text.len - 1] == ' ')
            {
                segment.text = segment.text[0 .. segment.text.len - 1];
                trim -= 1;
            }
            break;
        }
    }
    if (segments.items.len == 0) return null;

    var above: Unit = Unit.one;
    var below: Unit = Unit.zero;
    var tallest: Unit = Unit.one;
    for (segments.items) |*segment| {
        if (segment.kind != .atomic) continue;
        above = above.max(segment.dy);
        below = below.max(segment.height.sub(segment.dy));
        tallest = tallest.max(segment.height);
    }
    const line_height = above.add(below).max(tallest);
    const text_top = above.sub(Unit.one);
    const offset = alignOffset(options.text_align, options.max_width, line_width);

    var x = options.origin_x.add(offset);
    for (segments.items) |*segment| {
        switch (segment.kind) {
            .text => {
                segment.x = x;
                segment.y = options.origin_y.add(current_y).add(text_top);
                x = x.add(segment.width);
            },
            .edge => {
                segment.x = x;
                segment.y = options.origin_y.add(current_y);
                x = x.add(segment.width);
            },
            .atomic => {
                segment.x = x.add(segment.margin_left);
                segment.y = options.origin_y.add(current_y).add(above.sub(segment.dy));
                x = x.add(segment.advance);
            },
        }
    }

    return .{
        // `segments` lives on the scratch arena with exact per-line capacity;
        // returning its slice avoids an arena `toOwnedSlice` copy.
        .segments = segments.items,
        .y = options.origin_y.add(current_y),
        .width = line_width,
        .height = line_height,
        .text_top = text_top,
        .trailing_space = hang > 0,
    };
}

fn countLineSegments(items: []const Item, start: usize, end: usize, from_item: usize) usize {
    var index = from_item;
    while (index < items.len and items[index].end <= start) : (index += 1) {}
    var count: usize = 0;
    while (index < items.len and items[index].start < end) : (index += 1) {
        if (items[index].end <= start) continue;
        if (@max(items[index].start, start) < @min(items[index].end, end)) count += 1;
    }
    return count;
}

/// Single-line fast path for a suppressed-wrap run with no hard newline:
/// one line, one segment per item, measured from the captured widths. It uses
/// no break list, no width prefix and no fitting search.
fn buildSingleLine(
    options: Options,
    processed: *const Processed,
    leaves: []const Leaf,
) Error!Wrapped {
    const allocator = options.allocator;
    const text_len = processed.text.len;
    if (text_len == 0) {
        return .{ .lines = &.{}, .max_line_width = Unit.zero, .height = Unit.zero, .wrapped = false };
    }

    const hang = hangingSpaces(processed, leaves, 0, text_len, 0);
    var segments: std.ArrayList(Segment) = .empty;
    errdefer segments.deinit(allocator);
    try segments.ensureTotalCapacityPrecise(allocator, leaves.len);
    var line_width: Unit = Unit.zero;
    try collectWholeRunSegments(allocator, processed, leaves, &segments, &line_width);
    // Hanging spaces are the run's trailing bytes; removing their widths is
    // exactly what `Processed.measure(0, len - hang)` subtracts.
    line_width = line_width.sub(sumWidths(processed.widths[text_len - hang ..]));

    const line = (try placeLine(options, hang, line_width, Unit.zero, &segments)) orelse {
        segments.deinit(allocator);
        return .{ .lines = &.{}, .max_line_width = Unit.zero, .height = Unit.zero, .wrapped = false };
    };
    const lines = try allocator.alloc(Line, 1);
    lines[0] = line;
    return .{
        .lines = lines,
        .max_line_width = line.width,
        .height = line.height,
        .wrapped = false,
    };
}

fn collectWholeRunSegments(
    allocator: std.mem.Allocator,
    processed: *const Processed,
    leaves: []const Leaf,
    out: *std.ArrayList(Segment),
    line_width: *Unit,
) Error!void {
    for (processed.items) |item| {
        if (item.start >= item.end) continue;
        const width: Unit = switch (item.kind) {
            .text => sumWidths(processed.widths[item.start..item.end]),
            .atomic, .edge => item.width,
            .newline => Unit.zero,
        };
        line_width.* = line_width.*.add(width);
        try appendItemSegment(allocator, out, processed, leaves, item, item.start, item.end, width);
    }
}

fn sumWidths(widths: []const u8) Unit {
    var total: usize = 0;
    for (widths) |width| total +|= width;
    return Unit.fromUsize(total);
}

fn appendItemSegment(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Segment),
    processed: *const Processed,
    leaves: []const Leaf,
    item: Item,
    start: usize,
    end: usize,
    text_width: Unit,
) Error!void {
    switch (leaves[item.leaf_index]) {
        .text => |text_leaf| {
            var portion = processed.text[start..end];
            while (portion.len > 0 and portion[portion.len - 1] == '\n') {
                portion = portion[0 .. portion.len - 1];
            }
            try out.append(allocator, .{
                .kind = .text,
                .leaf_index = item.leaf_index,
                .box = text_leaf.box,
                .text = portion,
                .width = text_width,
                .advance = text_width,
            });
        },
        .atomic => |atomic| {
            try out.append(allocator, .{
                .kind = .atomic,
                .leaf_index = item.leaf_index,
                .box = atomic.box,
                .width = atomic.width.sub(atomic.margin_left).sub(atomic.margin_right).max(Unit.zero),
                .height = atomic.height.max(Unit.one),
                .dy = atomic.baseline.max(Unit.one),
                .advance = atomic.width.max(Unit.zero),
                .margin_left = atomic.margin_left.max(Unit.zero),
            });
        },
        .edge => |edge| {
            try out.append(allocator, .{
                .kind = .edge,
                .leaf_index = item.leaf_index,
                .box = edge.box,
                .width = edge.width(),
                .advance = edge.width(),
                .edge_side = edge.side,
            });
        },
    }
}

/// Emits a line's segments using a monotonic item cursor. The cursor is left
/// on the item that may still cross into the next line, so consecutive lines
/// visit their own items plus that single boundary item instead of all items.
fn collectSegments(
    allocator: std.mem.Allocator,
    processed: *const Processed,
    leaves: []const Leaf,
    start: usize,
    end: usize,
    out: *std.ArrayList(Segment),
    item_cursor: *usize,
) Error!void {
    const items = processed.items;
    while (item_cursor.* < items.len and items[item_cursor.*].end <= start) item_cursor.* += 1;
    var index = item_cursor.*;
    while (index < items.len and items[index].start < end) : (index += 1) {
        const item = items[index];
        if (item.end <= start) continue;
        const item_start = @max(item.start, start);
        const item_end = @min(item.end, end);
        if (item_start >= item_end) continue;
        try appendItemSegment(
            allocator,
            out,
            processed,
            leaves,
            item,
            item_start,
            item_end,
            processed.measure(item_start, item_end),
        );
    }
    if (index > 0 and items[index - 1].end > end) index -= 1;
    item_cursor.* = index;
}

fn hangingSpaces(
    processed: *const Processed,
    leaves: []const Leaf,
    start: usize,
    end: usize,
    from_item: usize,
) usize {
    var count: usize = 0;
    while (end - count > start + 1 and processed.text[end - count - 1] == ' ') {
        count += 1;
    }
    if (count == 0 or !processed.keeps_end_spaces) return count;
    // No item before `from_item` reaches into [end - count, end), so the scan
    // starts at the line's item cursor.
    var index = from_item;
    while (index < processed.items.len and processed.items[index].start < end) : (index += 1) {
        const item = processed.items[index];
        if (item.kind != .text) continue;
        if (item.start < end and item.end > end - count) {
            const leaf = switch (leaves[item.leaf_index]) {
                .text => |text_leaf| text_leaf,
                else => continue,
            };
            // A preserving leaf keeps its own end spaces.
            if (leaf.text_style.white_space == .pre or
                leaf.text_style.white_space == .break_spaces) return 0;
        }
    }
    return count;
}

fn leafAllowsBreakAnywhere(text_style: style.TextStyle, max_width: Unit) bool {
    if (text_style.suppressesWrap()) return false;
    return switch (text_style.word_break) {
        .break_all, .break_word => true,
        .keep_all, .normal => switch (text_style.overflow_wrap) {
            .anywhere => true,
            .break_word => max_width.raw > 0,
            .normal => false,
        },
    };
}

fn alignOffset(alignment: style.TextAlign, container_width: Unit, content_width: Unit) Unit {
    if (content_width.raw > container_width.raw) return Unit.zero;
    return switch (alignment) {
        .left => Unit.zero,
        .center => container_width.sub(content_width).divInt(2).max(Unit.zero),
        .right => container_width.sub(content_width).max(Unit.zero),
    };
}

/// Max-content width of a text node after white-space processing.
pub fn maxContentWidth(
    doc: *const dom.Document,
    data: []const u8,
    text_style: style.TextStyle,
    tab_size: usize,
) Unit {
    return maxContentWidthWithFont(doc, .{}, data, text_style, tab_size);
}

pub fn maxContentWidthWithFont(
    doc: *const dom.Document,
    font: text_engine.FontDesc,
    data: []const u8,
    text_style: style.TextStyle,
    tab_size: usize,
) Unit {
    if (doc.customTextEngine()) |engine| {
        if (!engine.is_cell_based) {
            return maxContentWidthEngine(engine, font, data, text_style, tab_size);
        }
    }
    const preserving = text_style.preservesSpaces();
    const default_width = doc.measure_width == dom.defaultMeasureWidth;
    var width: Unit = Unit.zero;
    var widest: Unit = Unit.zero;
    var column: Unit = Unit.zero;
    var collapsed = false;
    var offset: usize = 0;
    while (offset < data.len) {
        const b0 = data[offset];
        if (b0 < 0x80) {
            if (default_width and b0 >= 0x21 and b0 < 0x7f) {
                const run_start = offset;
                offset += 1;
                while (offset < data.len and data[offset] >= 0x21 and data[offset] < 0x7f) : (offset += 1) {}
                const run_w = Unit.fromUsize(offset - run_start);
                width = width.add(run_w);
                column = column.add(run_w);
                collapsed = false;
                continue;
            }
            offset += 1;
            if (b0 == '\n') {
                if (preserving or text_style.white_space == .pre_line) {
                    widest = widest.max(width);
                    width = Unit.zero;
                    column = Unit.zero;
                    collapsed = true;
                } else if (!collapsed) {
                    width = width.add(Unit.one);
                    column = column.add(Unit.one);
                    collapsed = true;
                }
                continue;
            }
            if (b0 == '\t') {
                if (preserving) {
                    const col: usize = @intCast(@max(0, column.floor()));
                    const next = dom.nextTabStop(col, tab_size);
                    const cells = @max(1, next - col);
                    width = width.add(Unit.fromUsize(cells));
                    column = column.add(Unit.fromUsize(cells));
                    collapsed = false;
                } else if (!collapsed) {
                    width = width.add(Unit.one);
                    column = column.add(Unit.one);
                }
                collapsed = true;
                continue;
            }
            if (b0 == ' ' or b0 == '\r' or b0 == 0x0c) {
                if (preserving) {
                    width = width.add(Unit.one);
                    column = column.add(Unit.one);
                    collapsed = false;
                } else if (!collapsed) {
                    width = width.add(Unit.one);
                    column = column.add(Unit.one);
                }
                collapsed = true;
                continue;
            }
            const cells = if (b0 < 0x20 or b0 == 0x7f) 0 else doc.measure_width(b0);
            width = width.add(Unit.fromUsize(cells));
            column = column.add(Unit.fromUsize(cells));
            collapsed = false;
            continue;
        }
        const decoded = dom.decodeAt(data, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;
        const cells = doc.measure_width(decoded.cp);
        width = width.add(Unit.fromUsize(cells));
        column = column.add(Unit.fromUsize(cells));
        collapsed = false;
    }
    return widest.max(width);
}

fn maxContentWidthEngine(
    engine: text_engine.TextEngine,
    font: text_engine.FontDesc,
    data: []const u8,
    text_style: style.TextStyle,
    tab_size: usize,
) Unit {
    if (data.len == 0) return Unit.zero;
    const preserving = text_style.preservesSpaces();
    const preserves_newlines = text_style.preservesNewlines();
    if (!preserves_newlines and preserving and std.mem.indexOfAny(u8, data, "\t\r\n") == null) {
        return engine.measureSpan(font, data);
    }
    var widest = Unit.zero;
    var current = Unit.zero;
    var collapsed = false;
    const space_w = engine.measureSpan(font, " ");
    var i: usize = 0;
    while (i < data.len) {
        const ch = data[i];
        if (ch == '\n') {
            i += 1;
            if (preserves_newlines) {
                widest = widest.max(current);
                current = Unit.zero;
                collapsed = true;
            } else if (!collapsed) {
                current = current.add(space_w);
                collapsed = true;
            }
            continue;
        }
        if (ch == '\t') {
            i += 1;
            if (preserving) {
                current = current.add(space_w.mulUsize(@max(tab_size, 1)));
                collapsed = false;
            } else if (!collapsed) {
                current = current.add(space_w);
                collapsed = true;
            }
            continue;
        }
        if (ch == ' ' or ch == '\r' or ch == 0x0c) {
            i += 1;
            if (preserving) {
                current = current.add(space_w);
                collapsed = false;
            } else if (!collapsed) {
                current = current.add(space_w);
                collapsed = true;
            }
            continue;
        }
        const run_start = i;
        while (i < data.len and data[i] != ' ' and data[i] != '\t' and data[i] != '\n' and data[i] != '\r' and data[i] != 0x0c) {
            i += 1;
        }
        current = current.add(engine.measureSpan(font, data[run_start..i]));
        collapsed = false;
    }
    return widest.max(current);
}

/// Non-cell (GUI / proportional) inline layout pass driven by `TextEngine`.
/// Shares whitespace collapsing, UAX #14 line breaking, atomic inline boxes,
/// inline edges, and horizontal alignment with the TUI pass while measuring
/// spans and vertical line metrics through `engine`.
fn layoutRunWithEngine(options: Options, engine: text_engine.TextEngine, leaves: []const Leaf) Error!Wrapped {
    const allocator = options.allocator;
    var processed = try processWhitespace(options, leaves);
    defer allocator.free(processed.items);

    if (processed.items.len == 0) {
        return .{ .lines = &.{}, .max_line_width = Unit.zero, .height = Unit.zero, .wrapped = false };
    }

    const EnginePiece = struct {
        kind: SegmentKind,
        leaf_index: usize,
        box: ?*box.LayoutBox,
        text: []const u8 = "",
        width: Unit = Unit.zero,
        height: Unit = Unit.one,
        ascent: Unit = Unit.one,
        descent: Unit = Unit.zero,
        advance: Unit = Unit.zero,
        margin_left: Unit = Unit.zero,
        edge_side: EdgeSide = .start,
        hard_break: bool = false,
        can_break_before: bool = false,
    };

    var pieces: std.ArrayList(EnginePiece) = .empty;
    defer pieces.deinit(allocator);

    var breaks: std.ArrayList(linebreak.Break) = .empty;
    defer breaks.deinit(allocator);

    for (processed.items) |item| {
        switch (item.kind) {
            .newline => {
                const fm = engine.fontMetrics(options.font);
                try pieces.append(allocator, .{
                    .kind = .text,
                    .leaf_index = item.leaf_index,
                    .box = null,
                    .height = fm.line_height,
                    .ascent = fm.ascent,
                    .descent = fm.descent,
                    .hard_break = true,
                });
            },
            .atomic => {
                const atomic = leaves[item.leaf_index].atomic;
                try pieces.append(allocator, .{
                    .kind = .atomic,
                    .leaf_index = item.leaf_index,
                    .box = atomic.box,
                    .width = atomic.width.sub(atomic.margin_left).sub(atomic.margin_right).max(Unit.zero),
                    .advance = atomic.width,
                    .height = atomic.height,
                    .ascent = atomic.baseline,
                    .descent = atomic.height.sub(atomic.baseline).max(Unit.zero),
                    .margin_left = atomic.margin_left,
                    .can_break_before = true,
                });
            },
            .edge => {
                const edge = leaves[item.leaf_index].edge;
                const w = edge.width();
                try pieces.append(allocator, .{
                    .kind = .edge,
                    .leaf_index = item.leaf_index,
                    .box = edge.box,
                    .width = w,
                    .advance = w,
                    .height = Unit.zero,
                    .ascent = Unit.zero,
                    .descent = Unit.zero,
                    .edge_side = edge.side,
                });
            },
            .text => {
                const leaf = leaves[item.leaf_index].text;
                const slice = processed.text[item.start..item.end];
                if (slice.len == 0) continue;
                const fm = engine.fontMetrics(leaf.font);
                // Split on explicit line feeds (`\n`) first so preserved newlines
                // in `<pre>` / `white-space: pre-wrap` always produce hard breaks.
                var line_start: usize = 0;
                while (line_start <= slice.len) {
                    const nl_pos = std.mem.indexOfScalarPos(u8, slice, line_start, '\n');
                    const seg_end = nl_pos orelse slice.len;
                    const seg = slice[line_start..seg_end];
                    if (seg.len > 0) {
                        if (leaf.text_style.suppressesWrap()) {
                            const w = engine.measureSpan(leaf.font, seg);
                            try pieces.append(allocator, .{
                                .kind = .text,
                                .leaf_index = item.leaf_index,
                                .box = leaf.box,
                                .text = seg,
                                .width = w,
                                .advance = w,
                                .height = fm.line_height,
                                .ascent = fm.ascent,
                                .descent = fm.descent,
                            });
                        } else {
                            breaks.clearRetainingCapacity();
                            try linebreak.collect(allocator, options.tables, seg, &breaks);
                            var pos: usize = 0;
                            for (breaks.items) |brk| {
                                const end = @min(brk.position, seg.len);
                                if (end <= pos) continue;
                                const sub = seg[pos..end];
                                const w = engine.measureSpan(leaf.font, sub);
                                try pieces.append(allocator, .{
                                    .kind = .text,
                                    .leaf_index = item.leaf_index,
                                    .box = leaf.box,
                                    .text = sub,
                                    .width = w,
                                    .advance = w,
                                    .height = fm.line_height,
                                    .ascent = fm.ascent,
                                    .descent = fm.descent,
                                    .can_break_before = pos > 0,
                                });
                                if (brk.required and end < seg.len) {
                                    try pieces.append(allocator, .{
                                        .kind = .text,
                                        .leaf_index = item.leaf_index,
                                        .box = null,
                                        .height = fm.line_height,
                                        .ascent = fm.ascent,
                                        .descent = fm.descent,
                                        .hard_break = true,
                                    });
                                }
                                pos = end;
                            }
                            if (pos < seg.len) {
                                const sub = seg[pos..];
                                const w = engine.measureSpan(leaf.font, sub);
                                try pieces.append(allocator, .{
                                    .kind = .text,
                                    .leaf_index = item.leaf_index,
                                    .box = leaf.box,
                                    .text = sub,
                                    .width = w,
                                    .advance = w,
                                    .height = fm.line_height,
                                    .ascent = fm.ascent,
                                    .descent = fm.descent,
                                    .can_break_before = pos > 0,
                                });
                            }
                        }
                    }
                    if (nl_pos) |nl| {
                        try pieces.append(allocator, .{
                            .kind = .text,
                            .leaf_index = item.leaf_index,
                            .box = null,
                            .height = fm.line_height,
                            .ascent = fm.ascent,
                            .descent = fm.descent,
                            .hard_break = true,
                        });
                        line_start = nl + 1;
                    } else {
                        break;
                    }
                }
            },
        }
    }

    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);
    var cur_segs: std.ArrayList(Segment) = .empty;
    defer cur_segs.deinit(allocator);

    var cursor_y = options.origin_y;
    var max_line_width = Unit.zero;
    var wrapped_any = false;
    var line_x = Unit.zero;
    var line_ascent = Unit.zero;
    var line_descent = Unit.zero;
    var line_height = Unit.zero;

    const default_ascent = engine.fontMetrics(options.font).ascent;

    const flushLine = struct {
        fn run(
            alloc: std.mem.Allocator,
            opts: Options,
            fallback_ascent: Unit,
            out_lines: *std.ArrayList(Line),
            segs: *std.ArrayList(Segment),
            y: *Unit,
            max_w: *Unit,
            lx: *Unit,
            ascent: *Unit,
            descent: *Unit,
            lh: *Unit,
            force_empty: bool,
        ) Error!void {
            if (segs.items.len == 0 and !force_empty) return;
            const computed_h = lh.*.max(ascent.*.add(descent.*));
            const final_h = if (computed_h.raw > 0) computed_h else Unit.one;
            const offset_x = alignOffset(opts.text_align, opts.max_width, lx.*);
            const built = try alloc.alloc(Segment, segs.items.len);
            var text_top = Unit.zero;
            var have_text_top = false;
            for (segs.items, 0..) |seg, idx| {
                var placed = seg;
                placed.x = opts.origin_x.add(offset_x).add(seg.x);
                const dy = switch (seg.kind) {
                    .text, .atomic => ascent.*.sub(seg.dy).max(Unit.zero),
                    .edge => Unit.zero,
                };
                placed.y = y.*.add(dy);
                placed.dy = dy;
                if (seg.kind == .text) {
                    const remaining = final_h.sub(dy).max(Unit.one);
                    placed.height = placed.height.min(remaining);
                    if (!have_text_top) {
                        text_top = dy;
                        have_text_top = true;
                    }
                }
                built[idx] = placed;
            }
            if (!have_text_top) {
                text_top = ascent.*.sub(fallback_ascent).max(Unit.zero);
            }
            try out_lines.append(alloc, .{
                .segments = built,
                .y = y.*,
                .width = lx.*,
                .height = final_h,
                .text_top = text_top,
            });
            max_w.* = max_w.*.max(lx.*);
            y.* = y.*.add(final_h);
            segs.clearRetainingCapacity();
            lx.* = Unit.zero;
            ascent.* = Unit.zero;
            descent.* = Unit.zero;
            lh.* = Unit.zero;
        }
    }.run;

    for (pieces.items) |piece| {
        if (piece.hard_break) {
            line_height = line_height.max(piece.height);
            line_ascent = line_ascent.max(piece.ascent);
            line_descent = line_descent.max(piece.descent);
            try flushLine(allocator, options, default_ascent, &lines, &cur_segs, &cursor_y, &max_line_width, &line_x, &line_ascent, &line_descent, &line_height, true);
            wrapped_any = true;
            continue;
        }

        const would_overflow = options.max_width.raw > 0 and
            cur_segs.items.len > 0 and
            piece.can_break_before and
            line_x.add(piece.advance).raw > options.max_width.raw;
        if (would_overflow) {
            try flushLine(allocator, options, default_ascent, &lines, &cur_segs, &cursor_y, &max_line_width, &line_x, &line_ascent, &line_descent, &line_height, false);
            wrapped_any = true;
        }

        // Merge consecutive text pieces from the same TextLayoutBox on the same line.
        if (piece.kind == .text and cur_segs.items.len > 0) {
            const prev = &cur_segs.items[cur_segs.items.len - 1];
            if (prev.kind == .text and prev.box == piece.box and prev.leaf_index == piece.leaf_index and
                prev.text.ptr + prev.text.len == piece.text.ptr)
            {
                const combined = prev.text.ptr[0 .. prev.text.len + piece.text.len];
                const leaf = leaves[piece.leaf_index].text;
                const new_w = engine.measureSpan(leaf.font, combined);
                const delta = new_w.sub(prev.width);
                prev.text = combined;
                prev.width = new_w;
                prev.advance = new_w;
                line_x = line_x.add(delta);
                line_height = line_height.max(piece.height);
                line_ascent = line_ascent.max(piece.ascent);
                line_descent = line_descent.max(piece.descent);
                continue;
            }
        }

        try cur_segs.append(allocator, .{
            .kind = piece.kind,
            .box = piece.box,
            .leaf_index = piece.leaf_index,
            .text = piece.text,
            .x = line_x.add(piece.margin_left),
            .y = Unit.zero,
            .width = piece.width,
            .height = piece.height,
            .dy = piece.ascent,
            .edge_side = piece.edge_side,
            .advance = piece.advance,
            .margin_left = piece.margin_left,
        });
        line_x = line_x.add(piece.advance);
        line_height = line_height.max(piece.height);
        line_ascent = line_ascent.max(piece.ascent);
        line_descent = line_descent.max(piece.descent);
    }

    try flushLine(allocator, options, default_ascent, &lines, &cur_segs, &cursor_y, &max_line_width, &line_x, &line_ascent, &line_descent, &line_height, false);

    return .{
        .lines = try lines.toOwnedSlice(allocator),
        .max_line_width = max_line_width,
        .height = cursor_y.sub(options.origin_y),
        .wrapped = wrapped_any,
    };
}
