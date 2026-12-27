//! Terminal cell storage and the frame grid.
//!
//! A grid is a set of parallel planes, not an array of structs. A cell's
//! glyph is a Unicode scalar value for now; multi-codepoint graphemes will use
//! an interned reference once the renderer learns grapheme segmentation.
//!
//! `fg`/`bg` are packed as `1 << 24 | 0xRRGGBB`; `0` means "terminal default"
//! (so black is distinguishable from default). A cluster of `0` is an empty
//! cell; a wide glyph's continuation cells store `cluster = 0`, width 0.

const std = @import("std");
const cell_border = @import("cell_border.zig");
const grapheme = @import("grapheme.zig");
const style = @import("../style/style.zig");

pub const Attr = @import("attributes.zig").Attr;

pub const PaintStyle = struct {
    fg: u32 = 0,
    bg: u32 = 0,
    /// Packed SGR 58 underline color; 0 uses the cell foreground.
    underline_fg: u32 = 0,
    attrs: u16 = 0,

    pub fn eql(a: PaintStyle, b: PaintStyle) bool {
        return a.fg == b.fg and a.bg == b.bg and a.underline_fg == b.underline_fg and a.attrs == b.attrs;
    }
};

/// Cell attribute bits for an underlined text run.
pub fn underlineAttr(value: style.UnderlineStyle) u16 {
    return Attr.underline | (@as(u16, @backingInt(value)) << Attr.underline_style_shift);
}

/// The underline shape stored in `attrs`; `.single` when only the presence bit
/// is set (the default for all existing callers).
pub fn underlineStyleOf(attrs: u16) style.UnderlineStyle {
    return switch ((attrs & Attr.underline_style_mask) >> Attr.underline_style_shift) {
        1 => .double,
        2 => .curly,
        3 => .dotted,
        4 => .dashed,
        else => .single,
    };
}

pub fn packColor(color: style.Color) u32 {
    return (1 << 24) | (@as(u32, color.r) << 16) | (@as(u32, color.g) << 8) | color.b;
}

pub fn unpackColor(value: u32) style.Color {
    return .{
        .r = @intCast((value >> 16) & 0xff),
        .g = @intCast((value >> 8) & 0xff),
        .b = @intCast(value & 0xff),
    };
}

pub const ColorDepth = enum { ansi, ansi256, rgb };

/// Captures the four corner backgrounds before a popup paints over them.
pub const RoundedCellFrame = struct {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,
    backdrop: [4]u32,

    pub fn capture(grid: *const CellGrid, rect: style.Rect) ?RoundedCellFrame {
        return captureBounds(grid, rect.x.snap(), rect.y.snap(), rect.right().snap(), rect.bottom().snap());
    }

    fn captureBounds(grid: *const CellGrid, left: usize, top: usize, right: usize, bottom: usize) ?RoundedCellFrame {
        if (left >= right or top >= bottom or right > grid.cols or bottom > grid.rows) return null;
        return .{
            .left = left,
            .top = top,
            .right = right,
            .bottom = bottom,
            .backdrop = .{
                grid.bg[grid.index(left, top)],
                grid.bg[grid.index(right - 1, top)],
                grid.bg[grid.index(left, bottom - 1)],
                grid.bg[grid.index(right - 1, bottom - 1)],
            },
        };
    }

    pub fn paint(self: RoundedCellFrame, grid: *CellGrid, caps: cell_border.Capabilities, color: cell_border.ColorValue) void {
        const edge = cell_border.Segment;
        const stroke: cell_border.Stroke = .{ .width = 32, .placement = .inside, .color = color };
        grid.addBorderHorizontalSpan(self.top, self.left, self.right, edge.top, stroke);
        grid.addBorderHorizontalSpan(self.bottom - 1, self.left, self.right, edge.bottom, stroke);
        grid.addBorderVerticalSpan(self.left, self.top, self.bottom, edge.left, stroke);
        grid.addBorderVerticalSpan(self.right - 1, self.top, self.bottom, edge.right, stroke);
        const joint = cell_border.Joint;
        const xs = [4]usize{ self.left, self.right - 1, self.left, self.right - 1 };
        const ys = [4]usize{ self.top, self.top, self.bottom - 1, self.bottom - 1 };
        const joints = [4]u8{ joint.top_left, joint.top_right, joint.bottom_left, joint.bottom_right };
        for (xs, ys, joints, self.backdrop) |x, y, corner, bg| {
            grid.roundBorder(x, y, corner, .{
                .radius = if (caps.has(.radius)) 128 else null,
                .outside = if (!caps.has(.outside)) null else if (bg == 0) .terminal_background else .{ .rgb = unpackColor(bg) },
            });
        }
    }
};

const no_border: cell_border.Set = .{ .groups = undefined, .count = 0 };

pub const CellGrid = struct {
    text_cursor: ?@import("../terminal/screen.zig").TextCursor = null,
    allocator: std.mem.Allocator,
    cols: usize,
    rows: usize,
    /// Glyph scalar value. 0 = empty; continuation cells of a wide glyph are 0.
    /// For multi-codepoint clusters this is the first codepoint; the full text
    /// lives in the interned `grapheme` plane.
    cluster: []u32,
    /// Interned UTF-8 grapheme id per cell; 0 means the single `cluster`
    /// codepoint is the complete glyph.
    grapheme: []u32,
    fg: []u32,
    bg: []u32,
    /// Packed underline color per cell. 0 means the terminal derives it from
    /// the cell foreground, matching plain SGR 4.
    underline_fg: []u32,
    attrs: []u16,
    /// Interned cell-border set id per cell; 0 is no border. The ANSI writer
    /// turns a change of this plane into a border pen around the glyph.
    border: []u16,
    borders: *cell_border.Table,
    owns_borders: bool,
    graphemes: *grapheme.Table,
    owns_graphemes: bool,
    /// True once any cell in this grid has a non-zero grapheme id since the
    /// last `clear()`. Lets `clear`, `fillRect`, `putAsciiSpan`, `blitRows`
    /// and `ansi.scanRow` skip the grapheme plane when unused.
    has_graphemes: bool = false,
    /// True once any cell in this grid has a non-zero border id since the last
    /// `clear()`.
    has_borders: bool = false,

    pub fn init(allocator: std.mem.Allocator, cols: usize, rows: usize) !CellGrid {
        const table = try allocator.create(cell_border.Table);
        table.* = .{};
        errdefer allocator.destroy(table);
        const graphemes = try allocator.create(grapheme.Table);
        errdefer allocator.destroy(graphemes);
        graphemes.* = try grapheme.Table.init(allocator);
        errdefer graphemes.deinit();
        var grid = try initInternal(allocator, cols, rows, table, graphemes);
        grid.owns_borders = true;
        grid.owns_graphemes = true;
        return grid;
    }

    /// Initialises a grid on a border table owned by the caller. Double-buffered
    /// frames share one table so border ids are comparable across buffers. The
    /// grapheme table is private to this grid; use `initWithTables` when both
    /// intern tables are shared.
    pub fn initWithTable(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        table: *cell_border.Table,
    ) !CellGrid {
        const graphemes = try allocator.create(grapheme.Table);
        errdefer allocator.destroy(graphemes);
        graphemes.* = try grapheme.Table.init(allocator);
        errdefer graphemes.deinit();
        var grid = try initInternal(allocator, cols, rows, table, graphemes);
        grid.owns_graphemes = true;
        return grid;
    }

    /// Initialises a grid on tables owned by the caller. Both intern tables are
    /// shared by the two buffers of a frame.
    pub fn initWithTables(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        borders: *cell_border.Table,
        graphemes: *grapheme.Table,
    ) !CellGrid {
        return initInternal(allocator, cols, rows, borders, graphemes);
    }

    fn initInternal(
        allocator: std.mem.Allocator,
        cols: usize,
        rows: usize,
        table: *cell_border.Table,
        graphemes: *grapheme.Table,
    ) !CellGrid {
        const c = @max(cols, 1);
        const r = @max(rows, 1);
        const size = c * r;
        const cluster = try allocator.alloc(u32, size);
        errdefer allocator.free(cluster);
        const grapheme_ids = try allocator.alloc(u32, size);
        errdefer allocator.free(grapheme_ids);
        const fg = try allocator.alloc(u32, size);
        errdefer allocator.free(fg);
        const bg = try allocator.alloc(u32, size);
        errdefer allocator.free(bg);
        const underline_fg = try allocator.alloc(u32, size);
        errdefer allocator.free(underline_fg);
        const attrs = try allocator.alloc(u16, size);
        errdefer allocator.free(attrs);
        const border = try allocator.alloc(u16, size);
        errdefer allocator.free(border);

        var grid = CellGrid{
            .allocator = allocator,
            .cols = c,
            .rows = r,
            .cluster = cluster,
            .grapheme = grapheme_ids,
            .fg = fg,
            .bg = bg,
            .underline_fg = underline_fg,
            .attrs = attrs,
            .border = border,
            .borders = table,
            .owns_borders = false,
            .graphemes = graphemes,
            .owns_graphemes = false,
            // Force initial zeroing of freshly allocated planes in `clear()`.
            .has_graphemes = true,
            .has_borders = true,
        };
        grid.clear();
        return grid;
    }

    pub fn deinit(self: *CellGrid) void {
        self.allocator.free(self.cluster);
        self.allocator.free(self.grapheme);
        self.allocator.free(self.fg);
        self.allocator.free(self.bg);
        self.allocator.free(self.underline_fg);
        self.allocator.free(self.attrs);
        self.allocator.free(self.border);
        if (self.owns_borders) self.allocator.destroy(self.borders);
        if (self.owns_graphemes) {
            self.graphemes.deinit();
            self.allocator.destroy(self.graphemes);
        }
    }

    pub fn clear(self: *CellGrid) void {
        self.text_cursor = null;
        @memset(self.cluster, 0);
        if (self.has_graphemes) {
            @memset(self.grapheme, 0);
            self.has_graphemes = false;
        }
        @memset(self.fg, 0);
        @memset(self.bg, 0);
        @memset(self.underline_fg, 0);
        @memset(self.attrs, 0);
        if (self.has_borders) {
            @memset(self.border, 0);
            self.has_borders = false;
        }
    }

    pub fn index(self: *const CellGrid, col: usize, row: usize) usize {
        return row * self.cols + col;
    }

    pub fn widthAt(self: *const CellGrid, col: usize, row: usize) usize {
        return (self.attrs[self.index(col, row)] & Attr.width_mask) >> Attr.width_shift;
    }

    pub fn borderIdAt(self: *const CellGrid, col: usize, row: usize) u16 {
        if (col >= self.cols or row >= self.rows) return 0;
        return self.border[self.index(col, row)];
    }

    pub fn borderSetAt(self: *const CellGrid, col: usize, row: usize) *const cell_border.Set {
        const id = self.borderIdAt(col, row);
        if (id == 0) return &no_border;
        return self.borders.get(id);
    }

    /// Sets the border id of one cell. Painting goes through `addBorder`; this
    /// is the primitive used by compositing and tests.
    pub fn setBorderId(self: *CellGrid, col: usize, row: usize, id: u16) void {
        if (col >= self.cols or row >= self.rows) return;
        if (id != 0) self.has_borders = true;
        self.border[self.index(col, row)] = id;
    }

    /// Assigns `mask` to `stroke`, keeping any segments this cell already has
    /// from other boxes. The table returns 0 when it is full, which drops the
    /// border rather than failing the paint pass.
    pub fn addBorder(
        self: *CellGrid,
        col: usize,
        row: usize,
        mask: u12,
        stroke: cell_border.Stroke,
    ) void {
        if (col >= self.cols or row >= self.rows) return;
        const i = self.index(col, row);
        const current = if (self.border[i] == 0) cell_border.Set.empty() else self.borders.get(self.border[i]).*;
        const updated = current.with(mask, stroke);
        const id = self.borders.internPtr(&updated);
        if (id != 0) self.has_borders = true;
        self.border[i] = id;
    }

    /// Applies one border edge across `[first_col, last_col)` on `row`,
    /// caching the last `(prev_id -> next_id)` intern transition so uniform
    /// edges pay one table lookup per span instead of one per cell.
    pub fn addBorderHorizontalSpan(
        self: *CellGrid,
        row: usize,
        first_col: usize,
        last_col: usize,
        mask: u12,
        stroke: cell_border.Stroke,
    ) void {
        if (row >= self.rows or first_col >= last_col) return;
        const end_col = @min(last_col, self.cols);
        if (first_col >= end_col) return;
        const empty_set = cell_border.Set.empty().with(mask, stroke);
        const empty_id = self.borders.internPtr(&empty_set);
        if (empty_id != 0) self.has_borders = true;

        var last_in: u16 = 0;
        var last_out: u16 = empty_id;
        const row_base = row * self.cols;
        for (self.border[row_base + first_col .. row_base + end_col]) |*slot| {
            const cur = slot.*;
            if (cur == last_in) {
                slot.* = last_out;
            } else {
                const base = if (cur == 0) cell_border.Set.empty() else self.borders.get(cur).*;
                const updated = base.with(mask, stroke);
                const next = self.borders.internPtr(&updated);
                if (next != 0) self.has_borders = true;
                last_in = cur;
                last_out = next;
                slot.* = next;
            }
        }
    }

    /// Applies one border edge down `[first_row, last_row)` on `col`, caching
    /// the last `(prev_id -> next_id)` transition across consecutive cells.
    pub fn addBorderVerticalSpan(
        self: *CellGrid,
        col: usize,
        first_row: usize,
        last_row: usize,
        mask: u12,
        stroke: cell_border.Stroke,
    ) void {
        if (col >= self.cols or first_row >= last_row) return;
        const end_row = @min(last_row, self.rows);
        if (first_row >= end_row) return;
        const empty_set = cell_border.Set.empty().with(mask, stroke);
        const empty_id = self.borders.internPtr(&empty_set);
        if (empty_id != 0) self.has_borders = true;

        var last_in: u16 = 0;
        var last_out: u16 = empty_id;
        var row = first_row;
        while (row < end_row) : (row += 1) {
            const idx = row * self.cols + col;
            const cur = self.border[idx];
            if (cur == last_in) {
                self.border[idx] = last_out;
            } else {
                const base = if (cur == 0) cell_border.Set.empty() else self.borders.get(cur).*;
                const updated = base.with(mask, stroke);
                const next = self.borders.internPtr(&updated);
                if (next != 0) self.has_borders = true;
                last_in = cur;
                last_out = next;
                self.border[idx] = next;
            }
        }
    }

    pub fn roundBorder(
        self: *CellGrid,
        col: usize,
        row: usize,
        joints: u8,
        round_style: cell_border.RoundStyle,
    ) void {
        if (col >= self.cols or row >= self.rows or joints == 0) return;
        var set = self.borderSetAt(col, row).*;
        set.joints |= joints;
        set.round_style = round_style;
        const id = self.borders.internPtr(&set);
        if (id != 0) self.has_borders = true;
        self.border[self.index(col, row)] = id;
    }

    pub fn paintRoundedFrame(self: *CellGrid, rect: style.Rect, paint: PaintStyle) void {
        const left = rect.x.snap();
        const top = rect.y.snap();
        const right = rect.right().snap();
        const bottom = rect.bottom().snap();
        if (left >= right or top >= bottom) return;
        if (right - left == 1 and bottom - top == 1) {
            self.putCodepoint(left, top, '┼', 1, paint);
            return;
        }
        for (left..right) |x| {
            self.putCodepoint(x, top, '─', 1, paint);
            self.putCodepoint(x, bottom - 1, '─', 1, paint);
        }
        if (bottom - top == 1) return;
        for (top..bottom) |y| {
            self.putCodepoint(left, y, '│', 1, paint);
            self.putCodepoint(right - 1, y, '│', 1, paint);
        }
        if (right - left == 1) return;
        self.putCodepoint(left, top, '╭', 1, paint);
        self.putCodepoint(right - 1, top, '╮', 1, paint);
        self.putCodepoint(left, bottom - 1, '╰', 1, paint);
        self.putCodepoint(right - 1, bottom - 1, '╯', 1, paint);
    }

    /// True when `(col, row)` is the base cell of a two-cell glyph.
    fn isWideBase(self: *const CellGrid, col: usize, row: usize) bool {
        return self.widthAt(col, row) == 2;
    }

    /// True when `(col, row)` is the continuation cell of a two-cell glyph.
    fn isWideContinuation(self: *const CellGrid, col: usize, row: usize) bool {
        return col > 0 and self.widthAt(col, row) == 0 and self.widthAt(col - 1, row) == 2;
    }

    /// Writes one cell's glyph planes without repairing neighbors. Callers
    /// have already clipped offsets and hidden crossing wide glyphs.
    fn writeCellAt(self: *CellGrid, at: usize, cluster: u32, width: usize, paint: PaintStyle) void {
        self.cluster[at] = cluster;
        self.grapheme[at] = 0;
        self.fg[at] = paint.fg;
        self.bg[at] = paint.bg;
        self.underline_fg[at] = paint.underline_fg;
        self.attrs[at] = (paint.attrs & Attr.style_mask) |
            (@as(u16, @intCast(wordWidth(width))) << Attr.width_shift);
    }

    /// Replaces one included cell with a space, keeping its paint and border.
    /// Used when an edge cuts through a two-cell glyph and that half is
    /// outside the region being written.
    fn blankCellAt(self: *CellGrid, at: usize) void {
        self.cluster[at] = ' ';
        self.grapheme[at] = 0;
        self.attrs[at] = (self.attrs[at] & Attr.style_mask) |
            (@as(u16, 1) << Attr.width_shift);
    }

    fn blankCell(self: *CellGrid, col: usize, row: usize) void {
        if (col >= self.cols or row >= self.rows) return;
        self.blankCellAt(self.index(col, row));
    }

    /// Hides wide glyphs whose other half lies outside `[col, col + len)`.
    /// The cells inside the span are about to be overwritten by the caller.
    fn repairSpanBoundaries(self: *CellGrid, col: usize, row: usize, len: usize) void {
        if (len == 0 or col >= self.cols or row >= self.rows) return;
        const end = @min(self.cols, col + len);
        if (col > 0 and self.isWideBase(col - 1, row)) self.blankCell(col - 1, row);
        if (end < self.cols and end > col and self.isWideBase(end - 1, row)) self.blankCell(end, row);
    }

    fn put(
        self: *CellGrid,
        col: usize,
        row: usize,
        cluster: u32,
        width: usize,
        paint: PaintStyle,
    ) void {
        if (col >= self.cols or row >= self.rows) return;
        self.repairSpanBoundaries(col, row, 1);
        self.writeCellAt(self.index(col, row), cluster, width, paint);
    }

    fn wordWidth(width: usize) usize {
        return @min(width, 2);
    }

    /// Writes one complete glyph starting at flat index `at`. A two-cell glyph
    /// also writes its continuation cell, and crossing wide glyphs at either
    /// edge are hidden. Used by the paint fast paths.
    pub fn putCellAt(self: *CellGrid, at: usize, cp: u21, width: usize, paint: PaintStyle) void {
        if (at >= self.cols * self.rows or width == 0) return;
        const cells = wordWidth(width);
        const row = at / self.cols;
        const col = at - row * self.cols;
        if (cells == 2 and col + 1 >= self.cols) {
            self.repairSpanBoundaries(col, row, 1);
            self.writeCellAt(at, ' ', 1, paint);
            return;
        }
        self.repairSpanBoundaries(col, row, cells);
        self.writeCellAt(at, cp, cells, paint);
        if (cells == 2) self.writeCellAt(at + 1, 0, 0, paint);
    }

    /// Writes a clipped run of printable ASCII cells starting at flat index
    /// `start`. `keep_background` leaves the destination background plane
    /// untouched, matching `paint.keepBackground`. The caller has clipped the
    /// run into the grid.
    pub fn putAsciiSpan(
        self: *CellGrid,
        start: usize,
        text: []const u8,
        paint: PaintStyle,
        keep_background: bool,
    ) void {
        if (text.len == 0) return;
        const row = start / self.cols;
        self.repairSpanBoundaries(start - row * self.cols, row, text.len);
        const end = start + text.len;
        const attrs = (paint.attrs & Attr.style_mask) |
            (@as(u16, 1) << Attr.width_shift);
        // Constant planes use `@memset` (SIMD stores); `cluster` widens cleanly.
        if (self.has_graphemes) @memset(self.grapheme[start..end], 0);
        @memset(self.fg[start..end], paint.fg);
        if (!keep_background) @memset(self.bg[start..end], paint.bg);
        @memset(self.underline_fg[start..end], paint.underline_fg);
        @memset(self.attrs[start..end], attrs);
        for (text, start..) |byte, i| {
            self.cluster[i] = byte;
        }
    }

    /// Fills `len` cells from flat index `start` with the same glyph, keeping
    /// the same planes as `putCellAt`. Used by the border runs.
    pub fn fillGlyphSpan(
        self: *CellGrid,
        start: usize,
        len: usize,
        cp: u21,
        width: usize,
        paint: PaintStyle,
        keep_background: bool,
    ) void {
        if (len == 0) return;
        const row = start / self.cols;
        self.repairSpanBoundaries(start - row * self.cols, row, len);
        const attrs = (paint.attrs & Attr.style_mask) |
            (@as(u16, @intCast(wordWidth(width))) << Attr.width_shift);
        @memset(self.cluster[start .. start + len], cp);
        if (self.has_graphemes) @memset(self.grapheme[start .. start + len], 0);
        @memset(self.fg[start .. start + len], paint.fg);
        if (!keep_background) @memset(self.bg[start .. start + len], paint.bg);
        @memset(self.underline_fg[start .. start + len], paint.underline_fg);
        @memset(self.attrs[start .. start + len], attrs);
    }

    /// Writes one code point. `width` is 0, 1 or 2 terminal cells.
    pub fn putCodepoint(
        self: *CellGrid,
        col: usize,
        row: usize,
        cp: u21,
        width: usize,
        paint: PaintStyle,
    ) void {
        if (col >= self.cols or row >= self.rows) return;
        if (width == 0) return;
        if (cp < 0x20 or cp == 0x7f) {
            self.put(col, row, ' ', 1, paint);
            return;
        }
        if (width == 2 and col + 1 >= self.cols) {
            self.put(col, row, ' ', 1, paint);
            return;
        }
        const cells = wordWidth(width);
        self.repairSpanBoundaries(col, row, cells);
        const at = self.index(col, row);
        self.writeCellAt(at, cp, cells, paint);
        if (cells == 2) {
            // The continuation cell is empty and advances no cursor of its own.
            self.writeCellAt(at + 1, 0, 0, paint);
        }
    }

    /// Writes one multi-codepoint grapheme cluster. `width` is 1 or 2 cells;
    /// the bytes are interned for the frame diff and the ANSI writer. The first
    /// codepoint is kept in the `cluster` plane for the existing single-glyph
    /// helpers.
    pub fn putGrapheme(
        self: *CellGrid,
        col: usize,
        row: usize,
        text: []const u8,
        width: usize,
        paint: PaintStyle,
    ) !void {
        if (col >= self.cols or row >= self.rows) return;
        if (width == 0) return;
        if (text.len == 0) {
            self.putSpace(col, row, paint);
            return;
        }
        if (width >= 2 and col + 1 >= self.cols) {
            self.putSpace(col, row, paint);
            return;
        }
        const cells = @min(width, 2);
        const first_len = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
        const first = if (first_len <= text.len)
            std.unicode.utf8Decode(text[0..first_len]) catch '?'
        else
            '?';
        const id = try self.graphemes.intern(text);
        if (id != 0) self.has_graphemes = true;
        self.repairSpanBoundaries(col, row, cells);
        const at = self.index(col, row);
        self.writeCellAt(at, first, cells, paint);
        self.grapheme[at] = id;
        if (cells == 2) self.writeCellAt(at + 1, 0, 0, paint);
    }

    /// Writes a multi-codepoint grapheme whose leading codepoint is already
    /// known (e.g., kitty image placeholder `U+10EEEE`), avoiding redundant
    /// UTF-8 decoding per cell.
    pub fn putGraphemeKnownFirst(
        self: *CellGrid,
        col: usize,
        row: usize,
        first: u21,
        text: []const u8,
        width: usize,
        paint: PaintStyle,
    ) !void {
        if (col >= self.cols or row >= self.rows) return;
        if (width == 0) return;
        if (text.len == 0) {
            self.putSpace(col, row, paint);
            return;
        }
        if (width >= 2 and col + 1 >= self.cols) {
            self.putSpace(col, row, paint);
            return;
        }
        const cells = @min(width, 2);
        const id = try self.graphemes.intern(text);
        if (id != 0) self.has_graphemes = true;
        self.repairSpanBoundaries(col, row, cells);
        const idx = self.index(col, row);
        self.writeCellAt(idx, first, cells, paint);
        self.grapheme[idx] = id;
        if (cells == 2) self.writeCellAt(idx + 1, 0, 0, paint);
    }

    /// Returns the interned grapheme bytes at a cell, or an empty slice for a
    /// single-codepoint cell.
    pub fn graphemeAt(self: *const CellGrid, col: usize, row: usize) []const u8 {
        if (col >= self.cols or row >= self.rows) return "";
        return self.graphemes.get(self.grapheme[self.index(col, row)]);
    }

    pub fn putSpace(self: *CellGrid, col: usize, row: usize, paint: PaintStyle) void {
        if (col >= self.cols or row >= self.rows) return;
        self.put(col, row, ' ', 1, paint);
    }

    pub fn fillRect(
        self: *CellGrid,
        x: f64,
        y: f64,
        w: f64,
        h: f64,
        paint: PaintStyle,
    ) void {
        if (w <= 0 or h <= 0) return;
        const left = snap(x);
        const top = snap(y);
        const right = @min(self.cols, snap(x + w));
        const bottom = @min(self.rows, snap(y + h));
        self.fillBounds(left, top, right, bottom, paint);
    }

    pub fn fillLayoutRect(self: *CellGrid, rect: style.Rect, paint: PaintStyle) void {
        if (rect.isEmpty()) return;
        self.fillBounds(rect.x.snap(), rect.y.snap(), @min(self.cols, rect.right().snap()), @min(self.rows, rect.bottom().snap()), paint);
    }

    fn fillBounds(self: *CellGrid, left: usize, top: usize, right: usize, bottom: usize, paint: PaintStyle) void {
        // `left` is intentionally not clamped (snap never yields a negative
        // value); a rect that starts at or past the right edge has nothing to
        // fill and must not build an out-of-bounds slice.
        if (left >= right or left >= self.cols or top >= bottom) return;
        const attrs = (paint.attrs & Attr.style_mask) |
            (@as(u16, 1) << Attr.width_shift);
        var row = top;
        while (row < bottom) : (row += 1) {
            self.repairSpanBoundaries(left, row, right - left);
            const start = row * self.cols + left;
            const end = row * self.cols + right;
            // Per-row plane fills instead of one bounds-checked put per cell.
            // The border plane is deliberately untouched: a fill keeps the
            // cell border drawn under the background.
            @memset(self.cluster[start..end], ' ');
            if (self.has_graphemes) @memset(self.grapheme[start..end], 0);
            @memset(self.fg[start..end], paint.fg);
            @memset(self.bg[start..end], paint.bg);
            @memset(self.underline_fg[start..end], paint.underline_fg);
            @memset(self.attrs[start..end], attrs);
        }
    }

    /// Paints a color over the cells already on screen. Foreground and
    /// background blend independently, leaving glyphs and attributes intact.
    pub fn tintRect(self: *CellGrid, rect: style.Rect, color: style.Color, alpha: f32, defaults: PaintStyle) void {
        if (alpha <= 0 or rect.isEmpty()) return;
        const left = @min(self.cols, rect.x.snap());
        const right = @min(self.cols, rect.right().snap());
        var row = @min(self.rows, rect.y.snap());
        const bottom = @min(self.rows, rect.bottom().snap());
        if (left >= right) return;
        const opaque_blend = alpha >= 1;
        const packed_color = packColor(color);
        const top_r = @as(f32, @floatFromInt(color.r)) * alpha;
        const top_g = @as(f32, @floatFromInt(color.g)) * alpha;
        const top_b = @as(f32, @floatFromInt(color.b)) * alpha;
        const inv = 1.0 - alpha;
        while (row < bottom) : (row += 1) {
            // A terminal writes both cells of a wide glyph together.
            const start = if (left > 0 and self.widthAt(left - 1, row) == 2) left - 1 else left;
            const end = if (right < self.cols and self.widthAt(right - 1, row) == 2) right + 1 else right;
            const row_base = row * self.cols;
            if (opaque_blend) {
                @memset(self.fg[row_base + start .. row_base + end], packed_color);
                @memset(self.bg[row_base + start .. row_base + end], packed_color);
            } else {
                var last_fg_in: u32 = 0xFFFF_FFFF;
                var last_fg_out: u32 = 0;
                var last_bg_in: u32 = 0xFFFF_FFFF;
                var last_bg_out: u32 = 0;
                for (start..end) |col| {
                    const i = row_base + col;
                    const base_fg = if (self.fg[i] == 0) defaults.fg else self.fg[i];
                    if (base_fg != last_fg_in) {
                        last_fg_in = base_fg;
                        last_fg_out = blendColorPrecomputed(top_r, top_g, top_b, inv, base_fg);
                    }
                    self.fg[i] = last_fg_out;

                    const base_bg = if (self.bg[i] == 0) defaults.bg else self.bg[i];
                    if (base_bg != last_bg_in) {
                        last_bg_in = base_bg;
                        last_bg_out = blendColorPrecomputed(top_r, top_g, top_b, inv, base_bg);
                    }
                    self.bg[i] = last_bg_out;
                }
            }
        }
    }

    fn blendColorPrecomputed(top_r: f32, top_g: f32, top_b: f32, inv: f32, base: u32) u32 {
        const background = unpackColor(base);
        return packColor(.{
            .r = @intFromFloat(@round(top_r + @as(f32, @floatFromInt(background.r)) * inv)),
            .g = @intFromFloat(@round(top_g + @as(f32, @floatFromInt(background.g)) * inv)),
            .b = @intFromFloat(@round(top_b + @as(f32, @floatFromInt(background.b)) * inv)),
        });
    }

    /// Captures the already-painted cells of a tab or another one-line view.
    pub fn captureRow(self: *const CellGrid, allocator: std.mem.Allocator, left: usize, row: usize, width: usize) !CellGrid {
        std.debug.assert(row < self.rows and left < self.cols and width > 0 and width <= self.cols - left);
        var image = try CellGrid.init(allocator, width, 1);
        errdefer image.deinit();
        for (0..width) |col| {
            const x = left + col;
            const i = self.index(x, row);
            const paint: PaintStyle = .{
                .fg = self.fg[i],
                .bg = self.bg[i],
                .underline_fg = self.underline_fg[i],
                .attrs = self.attrs[i],
            };
            const cells = self.widthAt(x, row);
            if (cells != 0 and !(cells == 2 and col + 1 == width)) {
                const glyph = self.graphemeAt(x, row);
                if (glyph.len > 0) {
                    try image.putGrapheme(col, 0, glyph, cells, paint);
                } else {
                    image.putCodepoint(col, 0, @intCast(self.cluster[i]), cells, paint);
                }
            } else if (col == 0 or self.widthAt(x - 1, row) != 2) {
                image.putSpace(col, 0, paint);
            }
            const remapped_border = image.borders.remap(self.borders, self.border[i]);
            if (remapped_border != 0) image.has_borders = true;
            image.border[col] = remapped_border;
        }
        return image;
    }

    /// Composites a drag image without changing layout or hit testing.
    pub fn paintImage(self: *CellGrid, image: *const CellGrid, x: usize, y: usize) !void {
        if (x >= self.cols or y >= self.rows) return;
        const width = @min(image.cols, self.cols - x);
        const height = @min(image.rows, self.rows - y);
        try self.blit(image, x, y, width, height);
    }

    /// Removes cell borders from a rectangle without touching glyphs or
    /// colors. Overlays such as a quick pick must call this where they paint,
    /// because the normal text/background primitives preserve a parent's
    /// border attribute (the terminal draws a pen-set border under/over text).
    pub fn clearBordersRect(self: *CellGrid, x: f64, y: f64, w: f64, h: f64) void {
        if (w <= 0 or h <= 0) return;
        const left = @min(self.cols, snap(x));
        const top = @min(self.rows, snap(y));
        const right = @min(self.cols, snap(x + w));
        const bottom = @min(self.rows, snap(y + h));
        self.clearBorderBounds(left, top, right, bottom);
    }

    pub fn clearLayoutBordersRect(self: *CellGrid, rect: style.Rect) void {
        if (rect.isEmpty()) return;
        self.clearBorderBounds(@min(self.cols, rect.x.snap()), @min(self.rows, rect.y.snap()), @min(self.cols, rect.right().snap()), @min(self.rows, rect.bottom().snap()));
    }

    fn clearBorderBounds(self: *CellGrid, left: usize, top: usize, right: usize, bottom: usize) void {
        var row = top;
        while (row < bottom) : (row += 1) {
            @memset(self.border[row * self.cols + left .. row * self.cols + right], 0);
        }
    }

    /// Copies a rectangle from `source` into this grid. Used by the TUI
    /// workbench to composite an editor pane below the tab strip.
    pub fn blit(
        self: *CellGrid,
        source: *const CellGrid,
        dest_col: usize,
        dest_row: usize,
        width: usize,
        height: usize,
    ) !void {
        return self.blitRows(source, dest_col, dest_row, 0, width, height);
    }

    /// Composites a vertically clipped source viewport. The source row offset
    /// keeps the source's original layout and view-local scroll coordinates.
    pub fn blitRows(
        self: *CellGrid,
        source: *const CellGrid,
        dest_col: usize,
        dest_row: usize,
        source_row: usize,
        width: usize,
        height: usize,
    ) !void {
        return self.blitSub(source, dest_col, dest_row, 0, source_row, width, height);
    }

    /// Copies a sub-rectangle of `source` into this grid. `blit`/`blitRows`
    /// always start at the source's first column; retained widget surfaces can
    /// have several painted rectangles at arbitrary columns, so the compositor
    /// needs both offsets to copy exactly the cells it owns.
    pub fn blitSub(
        self: *CellGrid,
        source: *const CellGrid,
        dest_col: usize,
        dest_row: usize,
        source_col: usize,
        source_row: usize,
        width: usize,
        height: usize,
    ) !void {
        if (dest_col >= self.cols or dest_row >= self.rows or source_col >= source.cols or source_row >= source.rows) return;
        const copy_width = @min(width, @min(source.cols - source_col, self.cols - dest_col));
        const copy_height = @min(height, @min(source.rows - source_row, self.rows - dest_row));
        if (self.text_cursor) |cursor| {
            if (cursor.col >= dest_col and cursor.col < dest_col + copy_width and
                cursor.row >= dest_row and cursor.row < dest_row + copy_height)
                self.text_cursor = null;
        }
        if (source.text_cursor) |cursor| {
            if (cursor.col >= source_col and cursor.col < source_col + copy_width and
                cursor.row >= source_row and cursor.row < source_row + copy_height)
                self.text_cursor = .{
                    .col = dest_col + (cursor.col - source_col),
                    .row = dest_row + (cursor.row - source_row),
                    .shape = cursor.shape,
                    .blinking = cursor.blinking,
                };
        }
        const dest_had_borders = self.has_borders;
        const dest_had_graphemes = self.has_graphemes;
        if (source.has_borders) self.has_borders = true;
        if (source.has_graphemes) self.has_graphemes = true;
        var row: usize = 0;
        while (row < copy_height) : (row += 1) {
            const dest_y = dest_row + row;
            const source_y = source_row + row;
            self.repairSpanBoundaries(dest_col, dest_y, copy_width);
            const source_start = (source_row + row) * source.cols + source_col;
            const dest_start = (dest_row + row) * self.cols + dest_col;
            @memcpy(self.cluster[dest_start .. dest_start + copy_width], source.cluster[source_start .. source_start + copy_width]);
            @memcpy(self.fg[dest_start .. dest_start + copy_width], source.fg[source_start .. source_start + copy_width]);
            @memcpy(self.bg[dest_start .. dest_start + copy_width], source.bg[source_start .. source_start + copy_width]);
            @memcpy(self.underline_fg[dest_start .. dest_start + copy_width], source.underline_fg[source_start .. source_start + copy_width]);
            @memcpy(self.attrs[dest_start .. dest_start + copy_width], source.attrs[source_start .. source_start + copy_width]);
            if (!source.has_borders) {
                if (dest_had_borders) @memset(self.border[dest_start .. dest_start + copy_width], 0);
            } else if (self.borders == source.borders) {
                @memcpy(self.border[dest_start .. dest_start + copy_width], source.border[source_start .. source_start + copy_width]);
            } else {
                var col: usize = 0;
                while (col < copy_width) : (col += 1) {
                    const bid = source.border[source_start + col];
                    self.border[dest_start + col] = if (bid == 0) 0 else self.borders.remap(source.borders, bid);
                }
            }
            if (!source.has_graphemes) {
                if (dest_had_graphemes) @memset(self.grapheme[dest_start .. dest_start + copy_width], 0);
            } else if (self.graphemes == source.graphemes) {
                @memcpy(self.grapheme[dest_start .. dest_start + copy_width], source.grapheme[source_start .. source_start + copy_width]);
            } else {
                var col: usize = 0;
                while (col < copy_width) : (col += 1) {
                    const gid = source.grapheme[source_start + col];
                    self.grapheme[dest_start + col] = if (gid == 0) 0 else try self.graphemes.remap(source.graphemes, gid);
                }
            }
            if (copy_width > 0) {
                // Source halves cut by the copied rectangle become spaces
                // instead of orphaned two-cell glyphs in the destination.
                if (source.isWideContinuation(source_col, source_y)) self.blankCellAt(dest_start);
                if (source.isWideBase(source_col + copy_width - 1, source_y)) self.blankCellAt(dest_start + copy_width - 1);
            }
        }
    }

    pub fn rowHasContent(self: *const CellGrid, row: usize) bool {
        if (row >= self.rows) return false;
        const start = row * self.cols;
        for (
            self.cluster[start .. start + self.cols],
            self.grapheme[start .. start + self.cols],
            self.border[start .. start + self.cols],
        ) |c, grapheme_id, border| {
            if (c != 0 or grapheme_id != 0 or border != 0) return true;
        }
        return false;
    }

    pub fn sameCell(a: *const CellGrid, a_index: usize, b: *const CellGrid, b_index: usize) bool {
        return a.cluster[a_index] == b.cluster[b_index] and
            a.fg[a_index] == b.fg[b_index] and
            a.bg[a_index] == b.bg[b_index] and
            a.underline_fg[a_index] == b.underline_fg[b_index] and
            a.attrs[a_index] == b.attrs[b_index] and
            grapheme.Table.eql(a.graphemes, b.graphemes, a.grapheme[a_index], b.grapheme[b_index]) and
            sameBorder(a, a_index, b, b_index);
    }

    fn sameBorder(a: *const CellGrid, a_index: usize, b: *const CellGrid, b_index: usize) bool {
        const a_id = a.border[a_index];
        const b_id = b.border[b_index];
        if (a_id == b_id and (a_id == 0 or a.borders == b.borders)) return true;
        if (a_id == 0 or b_id == 0) return false;
        return a.borders.get(a_id).eqlPtr(b.borders.get(b_id));
    }

    /// Extracts a row as UTF-8, for tests and debugging.
    pub fn rowText(self: *const CellGrid, allocator: std.mem.Allocator, row: usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (row < self.rows) {
            const start = row * self.cols;
            for (self.cluster[start .. start + self.cols], 0..) |c, col| {
                if (c == 0) continue;
                if (self.widthAt(col, row) == 0 and col > 0 and self.cluster[start + col - 1] != 0) {
                    // Should not happen; wide continuations are empty.
                    continue;
                }
                if (self.grapheme[start + col] != 0) {
                    try out.appendSlice(allocator, self.graphemes.get(self.grapheme[start + col]));
                    continue;
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@intCast(c), &buf) catch {
                    try out.append(allocator, '?');
                    continue;
                };
                try out.appendSlice(allocator, buf[0..len]);
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

pub fn snap(value_arg: anytype) usize {
    if (@TypeOf(value_arg) == style.LayoutUnit) return value_arg.snap();
    const value: f64 = value_arg;
    if (!(value > 0)) return 0;
    return @intFromFloat(@round(value));
}
