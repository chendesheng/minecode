//! Terminal `CellGrid` sink for `paint_tree.zig`.
//!
//! All tree traversal (visibility, hover chains, clipping, ellipsis bands,
//! stacking order, replaced elements, list markers) lives in `paint_tree.zig`.
//! This file owns only terminal-cell primitive rendering: fills, box-drawing
//! and cell-border protocol strokes, diagonal fills, ASCII/Unicode text spans,
//! selection overlays, kitty image placeholder cells, and hardware caret
//! resolution.

const std = @import("std");
const box = @import("../layout/box.zig");
const cell = @import("cell.zig");
const cell_border = @import("cell_border.zig");
const dom = @import("../dom/dom.zig");
const image_mod = @import("../terminal/image.zig");
const paint_tree = @import("paint_tree.zig");
const style_mod = @import("../style/style.zig");
const text_engine = @import("../text/engine.zig");
const text_render = @import("text.zig");
const terminal_width = @import("../text_width.zig");

const CellGrid = cell.CellGrid;
const LayoutBox = box.LayoutBox;
const PaintStyle = cell.PaintStyle;
const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;
const Style = style_mod.ComputedStyle;
const TextCursor = @import("../terminal/screen.zig").TextCursor;

pub const CellPainter = struct {
    pub const StyleState = PaintStyle;

    grid: *CellGrid,
    tree: *const box.BoxTree,
    cell_borders: bool = false,
    capabilities: cell_border.Capabilities = .{},

    pub fn init(grid: *CellGrid, tree: *const box.BoxTree, capabilities: cell_border.Capabilities) CellPainter {
        return .{
            .grid = grid,
            .tree = tree,
            .cell_borders = tree.cell_borders,
            .capabilities = capabilities,
        };
    }

    pub fn beginTree(_: *CellPainter, doc: *const dom.Document) void {
        if (doc.images.imageRuntime()) |runtime| runtime.beginPaint();
    }

    pub fn initialStyle(_: *const CellPainter) StyleState {
        return .{};
    }

    pub fn mergeTextDelta(_: *const CellPainter, base: StyleState, delta: style_mod.PaintStyle) StyleState {
        return mergeTextStyle(base, delta);
    }

    pub fn mergeBoxStyle(_: *const CellPainter, base: StyleState, computed: *const Style) StyleState {
        return mergeStyle(base, computed);
    }

    pub fn mergeHover(_: *const CellPainter, base: StyleState, hover: style_mod.HoverStyle) StyleState {
        return mergeHoverStyle(base, hover);
    }

    pub fn applyTextEffects(_: *const CellPainter, base: StyleState, blink: bool, overline: bool) StyleState {
        var result = base;
        result.attrs = setAttr(result.attrs, cell.Attr.blink, blink);
        result.attrs = setAttr(result.attrs, cell.Attr.overline, overline);
        return result;
    }

    pub inline fn pushClip(_: *CellPainter, _: Rect, _: style_mod.CornerRadii) !void {}
    pub inline fn popClip(_: *CellPainter) !void {}
    pub inline fn pushOpacity(_: *CellPainter, _: f32) !void {}
    pub inline fn popOpacity(_: *CellPainter) !void {}

    pub fn paintBoxChrome(
        self: *CellPainter,
        current: *const LayoutBox,
        elem: *const box.ElementLayoutBox,
        own: StyleState,
        hover: ?style_mod.HoverStyle,
        clip: Rect,
        paints_background: bool,
        has_border: bool,
    ) !void {
        const style = &elem.style;
        const rect = current.rect;
        if (elem.inline_fragments.len > 0) {
            const border = if (has_border) style_mod.borderWidthsPtr(style) else style_mod.Edges{};
            const cell_border_edges = if (has_border and self.cell_borders) self.tree.cellBorderFor(current) else style_mod.Edges{};
            const border_color = if (has_border) (if (hover) |value|
                value.border_color orelse style.border_color
            else
                style.border_color) else null;
            for (elem.inline_fragments) |fragment| {
                const fragment_rect = Rect{
                    .x = fragment.x,
                    .y = fragment.y,
                    .w = fragment.w,
                    .h = fragment.h,
                };
                if (paints_background) {
                    const fill = Rect.intersect(fragment_rect, clip);
                    self.grid.fillLayoutRect(fill, own);
                }
                if (style.backgroundPattern() == .diagonal) drawDiagonalFill(self.grid, Rect.intersect(fragment_rect, clip), own);
                if (has_border) {
                    if (self.cell_borders) {
                        drawCellBorder(self.grid, fragment_rect, cell_border_edges, style.border_style, border_color, own, clip);
                    } else {
                        drawBorder(self.grid, fragment_rect, border, border_color, own, clip, style.border_style == .rounded);
                    }
                }
            }
        } else if (has_border) {
            const border = style_mod.borderWidthsPtr(style);
            const cell_border_edges = if (self.cell_borders) self.tree.cellBorderFor(current) else style_mod.Edges{};
            const border_color = if (hover) |value|
                value.border_color orelse style.border_color
            else
                style.border_color;
            const round = style.border_style == .rounded;
            const frame_border = if (self.cell_borders) cell_border_edges else border;
            const want_rounded_frame = round and self.capabilities.has(.round) and
                frame_border.left.raw > 0 and frame_border.right.raw > 0 and
                frame_border.top.raw > 0 and frame_border.bottom.raw > 0;
            const fill = if (paints_background or want_rounded_frame) Rect.intersect(rect, clip) else Rect{};
            const rounded_frame = if (want_rounded_frame and std.meta.eql(fill, rect))
                cell.RoundedCellFrame.capture(self.grid, rect)
            else
                null;
            if (paints_background) {
                self.grid.fillLayoutRect(fill, own);
            }
            if (style.backgroundPattern() == .diagonal) drawDiagonalFill(self.grid, Rect.intersect(rect, clip), own);
            if (rounded_frame) |frame| {
                if (paints_background) self.grid.clearLayoutBordersRect(rect);
                const stroke = cellBorderStroke(frame_border.top, border_color, own);
                frame.paint(self.grid, self.capabilities, stroke.color);
            } else if (self.cell_borders) {
                drawCellBorder(self.grid, rect, cell_border_edges, style.border_style, border_color, own, clip);
            } else {
                drawBorder(self.grid, rect, border, border_color, own, clip, round);
            }
        } else {
            if (paints_background) {
                self.grid.fillLayoutRect(Rect.intersect(rect, clip), own);
            }
            if (style.backgroundPattern() == .diagonal) drawDiagonalFill(self.grid, Rect.intersect(rect, clip), own);
        }
    }

    pub fn paintDecoration(self: *CellPainter, decoration: dom.Decoration, rect: Rect, clip: Rect) !void {
        decoration.paint(self.grid, rect, clip, self.cell_borders, self.capabilities);
    }

    pub fn paintHr(self: *CellPainter, elem: *const box.ElementLayoutBox, own: StyleState, clip: Rect) !void {
        const signed_row = elem.content_rect.y.round();
        if (signed_row < 0 or signed_row >= self.grid.rows) return;
        var decoration = own;
        if (elem.style.border_color) |color| decoration.fg = cell.packColor(color);
        const bounds = ClipBounds.init(self.grid, clip);
        const x0: i64 = elem.content_rect.x.round();
        const x1: i64 = x0 + @as(i64, @intCast(elem.content_rect.w.snap()));
        if (x1 > 0) {
            fillBorderRun(self.grid, bounds, @intCast(signed_row), @intCast(@max(x0, 0)), @intCast(x1), '─', decoration);
        }
    }

    pub fn paintTextFragment(
        self: *CellPainter,
        doc: *const dom.Document,
        current: *const LayoutBox,
        fragment: box.TextFragment,
        _: text_engine.FragmentShape,
        own: StyleState,
        keep_background: bool,
        clip: Rect,
        allow_selection: bool,
    ) !void {
        drawSelectableText(doc, current, self.grid, fragment, own, keep_background, clip, allow_selection);
    }

    pub fn paintEllipsis(self: *CellPainter, doc: *const dom.Document, line: box.LineEllipsis, inherited: StyleState, clip: Rect) !void {
        drawLayoutText(doc, self.grid, "…", line.x, line.text_y, inherited, true, clip);
    }

    pub fn paintSpinner(self: *CellPainter, doc: *const dom.Document, owner: *const dom.Node, content_rect: Rect, own: StyleState, clip: Rect) !void {
        drawLayoutText(doc, self.grid, owner.spinnerGlyph(), content_rect.x, content_rect.y, own, true, clip);
    }

    pub fn paintImage(
        self: *CellPainter,
        doc: *const dom.Document,
        _: *const LayoutBox,
        elem: *const box.ElementLayoutBox,
        box_img: box.BoxImage,
        own: StyleState,
        clip: Rect,
    ) !void {
        const image = box_img.image;
        if (box_img.entry) |entry| {
            const image_id = try doc.images.ensureUploaded(entry);
            if (image_id != 0) {
                try doc.images.ensurePlaced(
                    entry,
                    elem.content_rect.w.snap(),
                    elem.content_rect.h.snap(),
                );
                try paintImageCells(doc.images.imageRuntime(), self.grid, elem.content_rect, .{
                    .image_id = image_id,
                    .width = image.width,
                    .height = image.height,
                }, own, clip);
            }
        } else {
            try paintImageCells(doc.images.imageRuntime(), self.grid, elem.content_rect, image, own, clip);
        }
    }
};

pub fn focusedTextCursor(tree: *const box.BoxTree, doc: *const dom.Document, grid: *const CellGrid) ?TextCursor {
    const cursor = doc.text_cursor orelse return null;
    if (doc.focusedElement() != cursor.owner) return null;
    const current = tree.find(cursor.owner) orelse return null;
    const viewport = Rect{ .w = Unit.fromUsize(grid.cols), .h = Unit.fromUsize(grid.rows) };
    const painter = CellPainter.init(@constCast(grid), tree, .{});
    const state = paint_tree.ancestorPaint(CellPainter, &painter, tree, doc, current, viewport);
    if (state.visibility != .visible) return null;
    return cursorAtBox(doc, current, grid, state.clip);
}

fn cursorAtBox(doc: *const dom.Document, current: *const LayoutBox, grid: *const CellGrid, clip: Rect) ?TextCursor {
    const cursor = doc.text_cursor orelse return null;
    if (current.owner != cursor.owner) return null;
    const content = current.contentRect();
    const x = content.x.add(Unit.fromUsize(cursor.column));
    const y = content.y.add(Unit.fromUsize(cursor.row));
    const bounds = ClipBounds.init(grid, Rect.intersect(content, clip));
    if (x.raw < 0 or y.raw < 0 or !bounds.contains(x.snap(), y.snap())) return null;
    return .{ .col = x.snap(), .row = y.snap(), .shape = cursor.shape, .blinking = cursor.blinking };
}

fn paintImageCells(
    runtime: ?*image_mod.Runtime,
    grid: *CellGrid,
    rect: Rect,
    image: dom.Image,
    paint: PaintStyle,
    clip: Rect,
) !void {
    if (rect.isEmpty()) return;

    const origin_x: i64 = rect.x.floor();
    const origin_y: i64 = rect.y.floor();
    const width: i64 = rect.w.round();
    const height: i64 = rect.h.round();
    const max_cells: i64 = @intCast(image_mod.max_grid_index + 1);

    const clip_left: i64 = @intCast(clip.x.snap());
    const clip_top: i64 = @intCast(clip.y.snap());
    const clip_right: i64 = @intCast(@min(grid.cols, clip.right().snap()));
    const clip_bottom: i64 = @intCast(@min(grid.rows, clip.bottom().snap()));

    const first_col = @max(clip_left, @max(origin_x, 0));
    const last_col = @min(clip_right, origin_x + @min(width, max_cells));
    const first_row = @max(clip_top, @max(origin_y, 0));
    const last_row = @min(clip_bottom, origin_y + @min(height, max_cells));
    if (first_col >= last_col or first_row >= last_row) return;
    if (runtime) |images| images.paintedImage(image.image_id);

    var row = first_row;
    while (row < last_row) : (row += 1) {
        const image_row: usize = @intCast(row - origin_y);
        var col = first_col;
        while (col < last_col) : (col += 1) {
            const image_col: usize = @intCast(col - origin_x);
            try image_mod.putPlaceholderWithBackground(
                grid,
                @intCast(col),
                @intCast(row),
                image.image_id,
                image_row,
                image_col,
                paint.bg,
            );
        }
    }
}

fn mergeTextStyle(base: PaintStyle, paint: style_mod.PaintStyle) PaintStyle {
    var result = base;
    if (paint.color) |color| result.fg = cell.packColor(color);
    if (paint.background) |color| result.bg = cell.packColor(color);
    if (paint.underline_color) |color| result.underline_fg = cell.packColor(color);
    if (paint.bold) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
    if (paint.italic) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
    if (paint.underline) |on| {
        if (on) {
            applyUnderline(&result, paint.underline_style);
        } else {
            result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
            result.underline_fg = 0;
        }
    }
    if (paint.strikethrough) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
    if (paint.dim) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
    if (paint.reverse) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    return result;
}

fn mergeStyle(base: PaintStyle, style: *const Style) PaintStyle {
    var result = base;
    if (style.color) |color| result.fg = cell.packColor(color);
    if (style.background) |color| result.bg = cell.packColor(color);
    if (!style.paint_flags.isEmpty()) {
        if (style.bold()) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
        if (style.italic()) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
        if (style.underline()) |on| {
            if (on) {
                applyUnderline(&result, style.underlineStyle() orelse .single);
            } else {
                result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
                result.underline_fg = 0;
            }
        } else if (style.underlineStyle()) |underline_style| {
            if ((result.attrs & cell.Attr.underline) != 0) applyUnderline(&result, underline_style);
        }
        if (style.strikethrough()) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
        if (style.isDim()) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
        if (style.reverse()) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    }
    return result;
}

fn mergeHoverStyle(base: PaintStyle, hover: style_mod.HoverStyle) PaintStyle {
    var result = base;
    if (hover.color) |color| result.fg = cell.packColor(color);
    if (hover.background) |color| result.bg = cell.packColor(color);
    if (hover.bold) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
    if (hover.italic) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
    if (hover.underline) |on| {
        if (on) {
            applyUnderline(&result, hover.underline_style);
        } else {
            result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
            result.underline_fg = 0;
        }
    }
    if (hover.strikethrough) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
    if (hover.dim) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
    if (hover.reverse) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    return result;
}

fn setAttr(attrs: u16, bit: u16, on: bool) u16 {
    return if (on) attrs | bit else attrs & ~bit;
}

fn applyUnderline(result: *PaintStyle, underline_style: style_mod.UnderlineStyle) void {
    result.attrs &= ~cell.Attr.underline_style_mask;
    result.attrs |= cell.underlineAttr(underline_style);
}

const ClipBounds = struct {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,

    fn init(grid: *const CellGrid, clip: Rect) ClipBounds {
        return .{
            .left = clip.x.snap(),
            .top = clip.y.snap(),
            .right = @min(grid.cols, clip.right().snap()),
            .bottom = @min(grid.rows, clip.bottom().snap()),
        };
    }

    fn contains(self: ClipBounds, col: usize, row: usize) bool {
        return col >= self.left and col < self.right and
            row >= self.top and row < self.bottom;
    }
};

fn drawDiagonalFill(grid: *CellGrid, rect: Rect, paint: PaintStyle) void {
    const bounds = ClipBounds.init(grid, rect);
    if (bounds.left >= bounds.right or bounds.top >= bounds.bottom) return;
    for (bounds.top..bounds.bottom) |row| {
        grid.fillGlyphSpan(grid.index(bounds.left, row), bounds.right - bounds.left, '╱', 1, paint, true);
    }
}

fn drawBorder(
    grid: *CellGrid,
    rect: Rect,
    border: style_mod.Edges,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
    clip: Rect,
    round: bool,
) void {
    if (border.left.raw <= 0 and border.right.raw <= 0 and border.top.raw <= 0 and border.bottom.raw <= 0) return;

    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const x1 = rect.right().snap();
    const y1 = rect.bottom().snap();
    if (x1 <= x0 or y1 <= y0) return;

    const left = @min(border.left.snap(), x1 - x0);
    const right = @min(border.right.snap(), x1 - x0 - left);
    const top = @min(border.top.snap(), y1 - y0);
    const bottom = @min(border.bottom.snap(), y1 - y0 - top);

    var paint = PaintStyle{ .fg = inherited.fg, .bg = inherited.bg, .underline_fg = inherited.underline_fg, .attrs = 0 };
    if (border_color) |color| paint.fg = cell.packColor(color);

    const bounds = ClipBounds.init(grid, clip);

    var row = y0;
    while (row < y0 + top) : (row += 1) {
        borderRow(grid, bounds, row, x0, x1, left, right, if (round) '╭' else '┌', if (round) '╮' else '┐', paint);
    }

    row = y1 - bottom;
    while (row < y1) : (row += 1) {
        borderRow(grid, bounds, row, x0, x1, left, right, if (round) '╰' else '└', if (round) '╯' else '┘', paint);
    }

    row = y0 + top;
    while (row < y1 - bottom) : (row += 1) {
        fillBorderRun(grid, bounds, row, x0, x0 + left, '│', paint);
        fillBorderRun(grid, bounds, row, x1 - right, x1, '│', paint);
    }
}

fn borderRow(
    grid: *CellGrid,
    bounds: ClipBounds,
    row: usize,
    x0: usize,
    x1: usize,
    left: usize,
    right: usize,
    left_glyph: u21,
    right_glyph: u21,
    paint: PaintStyle,
) void {
    fillBorderRun(grid, bounds, row, x0, x0 + left, left_glyph, paint);
    fillBorderRun(grid, bounds, row, x0 + left, x1 - right, '─', paint);
    fillBorderRun(grid, bounds, row, x1 - right, x1, right_glyph, paint);
}

fn fillBorderRun(
    grid: *CellGrid,
    bounds: ClipBounds,
    row: usize,
    start: usize,
    end: usize,
    glyph: u21,
    paint: PaintStyle,
) void {
    if (row < bounds.top or row >= bounds.bottom) return;
    const left = @max(start, bounds.left);
    const right = @min(end, bounds.right);
    if (left >= right) return;
    grid.fillGlyphSpan(row * grid.cols + left, right - left, glyph, 1, paint, true);
}

fn drawCellBorder(
    grid: *CellGrid,
    rect: Rect,
    border: style_mod.Edges,
    border_style: style_mod.BorderStyle,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
    clip: Rect,
) void {
    if (border_style == .none) return;
    if (border.left.raw <= 0 and border.right.raw <= 0 and border.top.raw <= 0 and border.bottom.raw <= 0) return;

    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const x1 = rect.right().snap();
    const y1 = rect.bottom().snap();
    if (x1 <= x0 or y1 <= y0) return;

    const bounds = ClipBounds.init(grid, clip);
    const first_col = @max(x0, bounds.left);
    const last_col = @min(x1, bounds.right);
    const first_row = @max(y0, bounds.top);
    const last_row = @min(y1, bounds.bottom);

    if (border.top.raw > 0 and y0 >= bounds.top and y0 < bounds.bottom) {
        const stroke = cellBorderStroke(border.top, border_color, inherited);
        grid.addBorderHorizontalSpan(y0, first_col, last_col, cell_border.Segment.top, stroke);
    }
    if (border.bottom.raw > 0 and y1 - 1 >= bounds.top and y1 - 1 < bounds.bottom) {
        const stroke = cellBorderStroke(border.bottom, border_color, inherited);
        grid.addBorderHorizontalSpan(y1 - 1, first_col, last_col, cell_border.Segment.bottom, stroke);
    }
    if (border.left.raw > 0 and x0 >= bounds.left and x0 < bounds.right) {
        const stroke = cellBorderStroke(border.left, border_color, inherited);
        grid.addBorderVerticalSpan(x0, first_row, last_row, cell_border.Segment.left, stroke);
    }
    if (border.right.raw > 0 and x1 - 1 >= bounds.left and x1 - 1 < bounds.right) {
        const stroke = cellBorderStroke(border.right, border_color, inherited);
        grid.addBorderVerticalSpan(x1 - 1, first_row, last_row, cell_border.Segment.right, stroke);
    }
}

fn cellBorderStroke(
    width_cells: Unit,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
) cell_border.Stroke {
    const units = (@as(i64, width_cells.raw) + 2) >> 2;
    const width: u8 = @intCast(std.math.clamp(units, 1, 64));
    const color: cell_border.ColorValue = if (border_color) |value|
        .{ .rgb = value }
    else if (inherited.fg != 0)
        .{ .rgb = cell.unpackColor(inherited.fg) }
    else
        .default_fg;
    return .{
        .width = width,
        .color = color,
        .placement = .centered,
        .layer = .below_text,
    };
}

fn keepBackground(grid: *const CellGrid, col: usize, row: usize, paint: PaintStyle) PaintStyle {
    if (col >= grid.cols or row >= grid.rows) return paint;
    var result = paint;
    result.bg = grid.bg[grid.index(col, row)];
    return result;
}

fn drawTextUnicode(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    start_column: i64,
    row: usize,
    row_base: usize,
    paint: PaintStyle,
    keep_background: bool,
    clip_left_usize: usize,
    clip_right_usize: usize,
) void {
    const clip_left: i64 = @intCast(clip_left_usize);
    const clip_right: i64 = @intCast(clip_right_usize);
    var iterator = terminal_width.iterator(text);
    defer iterator.deinit();

    var column = start_column;
    while (true) {
        const run = iterator.takeAsciiRun();
        if (run.len > 0) {
            if (column >= clip_right) break;
            const run_end = column + @as(i64, @intCast(run.len));
            const write_start = @max(column, clip_left);
            const write_end = @min(run_end, clip_right);
            if (write_start < write_end) {
                const skip: usize = @intCast(write_start - column);
                const length: usize = @intCast(write_end - write_start);
                grid.putAsciiSpan(row_base + @as(usize, @intCast(write_start)), run[skip .. skip + length], paint, keep_background);
            }
            column = run_end;
            continue;
        }
        const cluster = iterator.next() orelse break;
        const bytes = cluster.bytes;
        if (bytes.len == 1 and bytes[0] == '\t') {
            const tab_size: i64 = @intCast(@max(doc.tab_size, 1));
            const next: i64 = if (column < 0)
                @divFloor(column, tab_size) * tab_size + tab_size
            else
                @intCast(dom.nextTabStop(@intCast(column), doc.tab_size));
            const write_start = @max(column, clip_left);
            const write_end = @min(next, clip_right);
            if (write_start < write_end) {
                grid.fillGlyphSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    @intCast(write_end - write_start),
                    ' ',
                    1,
                    paint,
                    keep_background,
                );
            }
            column = next;
            continue;
        }
        if (bytes.len == 1 and (bytes[0] < 0x20 or bytes[0] == 0x7f)) continue;

        const width: i64 = cluster.columns;
        if (width == 0) {
            if (column > 0 and column >= clip_left and column <= clip_right) {
                const base_col: usize = @intCast(column - 1);
                const mark_paint = if (keep_background) keepBackground(grid, base_col, row, paint) else paint;
                text_render.appendCluster(grid, @intCast(column), row, bytes, mark_paint);
            }
            continue;
        }
        if (column >= clip_right) break;
        if (column + width > clip_right) break;
        if (column >= clip_left) {
            const cell_paint = if (keep_background) keepBackground(grid, @intCast(column), row, paint) else paint;
            text_render.drawCluster(grid, @intCast(column), row, bytes, @intCast(width), cell_paint);
        }
        column += width;
    }
}

fn layoutRectForOwner(current: *const LayoutBox, node: *const dom.Node) Rect {
    var ancestor = current.parent;
    while (ancestor) |layout_box| : (ancestor = layout_box.parent) {
        if (layout_box.owner == node) return layout_box.rect;
    }
    return node.boundingRect();
}

fn drawSelectableText(doc: *const dom.Document, current: *const LayoutBox, grid: *CellGrid, fragment: box.TextFragment, paint: PaintStyle, keep_background: bool, clip: Rect, allow_selection: bool) void {
    drawLayoutText(doc, grid, fragment.text, fragment.x, fragment.y, paint, keep_background, clip);
    if (!allow_selection or doc.selected_text_rows == 0) return;
    var owner = current.owner;
    const selectable = if (owner) |node| node.computedUserSelect() != .none else false;
    while (owner) |node| : (owner = node.parent) {
        const rare = node.rareData() orelse continue;
        if (node.isSelectableTextRow() and !selectable) return;
        if ((selectable and rare.text_selection != null) or rare.text_flash != null) {
            const rect = layoutRectForOwner(current, node);
            const inline_flow = if (rare.selectable_text_row) |info| info.inline_flow else false;
            const origin = if (inline_flow) fragment.x.sub(fragment.text_column) else rect.x;
            if (selectable) if (rare.text_selection) |selection| drawTextOverlay(doc, grid, fragment, paint, rect, origin, clip, selection, false);
            if (rare.text_flash) |flash| drawTextOverlay(doc, grid, fragment, paint, rect, origin, clip, flash, true);
            return;
        }
        if (node.isSelectableTextRow()) return;
    }
}

fn drawTextOverlay(doc: *const dom.Document, grid: *CellGrid, fragment: box.TextFragment, paint: PaintStyle, rect: Rect, origin: Unit, clip: Rect, overlay: @import("../dom/selection.zig").Paint, flash: bool) void {
    const left = rect.x.max(origin.add(Unit.fromUsize(overlay.range.start)));
    const right = rect.right().min(origin.add(Unit.fromUsize(overlay.range.end)));
    if (right.raw <= left.raw) return;
    const selected_clip = Rect.intersect(clip, .{ .x = left, .y = rect.y, .w = right.sub(left), .h = rect.h });
    var selected = paint;
    selected.bg = cell.packColor(overlay.background);
    if (overlay.foreground) |fg| selected.fg = cell.packColor(fg);
    if (flash) selected.attrs = setAttr(selected.attrs, cell.Attr.inverse, false);
    drawLayoutText(doc, grid, fragment.text, fragment.x, fragment.y, selected, false, selected_clip);
}

pub fn drawText(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    x: f64,
    y: f64,
    paint: PaintStyle,
    keep_background: bool,
    clip: style_mod.Rect,
) void {
    drawLayoutText(doc, grid, text, Unit.fromFloat(x), Unit.fromFloat(y), paint, keep_background, clip);
}

fn drawLayoutText(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    x: Unit,
    y: Unit,
    paint: PaintStyle,
    keep_background: bool,
    clip: Rect,
) void {
    if (text.len == 0) return;
    const signed_row = y.round();
    if (signed_row < 0 or signed_row >= grid.rows) return;
    const row: usize = @intCast(signed_row);
    const clip_top = clip.y.snap();
    const clip_bottom = @min(grid.rows, clip.bottom().snap());
    if (row < clip_top or row >= clip_bottom) return;

    const clip_left = clip.x.snap();
    const clip_right = @min(grid.cols, clip.right().snap());
    if (clip_left >= clip_right) return;

    const row_base = row * grid.cols;
    var column: i64 = x.round();
    if (doc.measure_width == dom.defaultMeasureWidth and terminal_width.hasNonAscii(text)) {
        drawTextUnicode(doc, grid, text, column, row, row_base, paint, keep_background, clip_left, clip_right);
        return;
    }
    var offset: usize = 0;
    while (offset < text.len) {
        const byte = text[offset];
        if (byte >= 0x20 and byte < 0x7f) {
            const run_start = offset;
            while (offset < text.len and text[offset] >= 0x20 and text[offset] < 0x7f) offset += 1;
            if (column >= @as(i64, @intCast(clip_right))) break;
            const run_end = column + @as(i64, @intCast(offset - run_start));
            const write_start = @max(column, @as(i64, @intCast(clip_left)));
            const write_end = @min(run_end, @as(i64, @intCast(clip_right)));
            if (write_start < write_end) {
                const skip: usize = @intCast(write_start - column);
                const length: usize = @intCast(write_end - write_start);
                grid.putAsciiSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    text[run_start + skip .. run_start + skip + length],
                    paint,
                    keep_background,
                );
            }
            column = run_end;
            continue;
        }
        const decoded = dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;

        if (decoded.cp == '\t') {
            const tab_size: i64 = @intCast(@max(doc.tab_size, 1));
            const next: i64 = if (column < 0)
                @divFloor(column, tab_size) * tab_size + tab_size
            else
                @intCast(dom.nextTabStop(@intCast(column), doc.tab_size));
            const write_start = @max(column, @as(i64, @intCast(clip_left)));
            const write_end = @min(next, @as(i64, @intCast(clip_right)));
            if (write_start < write_end) {
                grid.fillGlyphSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    @intCast(write_end - write_start),
                    ' ',
                    1,
                    paint,
                    keep_background,
                );
            }
            column = next;
            continue;
        }
        if (decoded.cp < 0x20 or decoded.cp == 0x7f) continue;

        const width: i64 = doc.measure_width(decoded.cp);
        if (width == 0) continue;
        if (column >= @as(i64, @intCast(clip_right))) break;
        if (column + width > @as(i64, @intCast(clip_right))) break;
        if (column >= @as(i64, @intCast(clip_left))) {
            const cell_paint = if (keep_background) keepBackground(grid, @intCast(column), row, paint) else paint;
            const index = row_base + @as(usize, @intCast(column));
            grid.putCellAt(index, decoded.cp, @intCast(width), cell_paint);
        }
        column += width;
    }
}
