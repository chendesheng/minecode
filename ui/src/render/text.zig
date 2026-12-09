//! Terminal text measurement and single-line cell drawing.
//!
//! Widths come from the vendored libwcwidth implementation of the `wcwidth`
//! reference policy: East Asian Wide and Fullwidth scalars occupy two columns,
//! East Asian ambiguous scalars stay narrow, combining and format scalars add
//! no column, and printable scalars occupy one. Measurement is grapheme-cluster
//! aware (UAX #29), so a base plus combining marks, a flag pair, a
//! variation-selector sequence and an emoji ZWJ sequence each measure as one
//! cluster with the width a terminal displays.
//!
//! `width` and `drawEllipsis` are the public surface for cell-grid views that
//! draw text themselves. The document layout and paint pipeline use the same
//! measurement, so every ui surface agrees with the terminal grid.

const std = @import("std");
const cell = @import("cell.zig");
const dom = @import("../dom/dom.zig");
const text_width = @import("../text_width.zig");

pub const CellGrid = cell.CellGrid;
pub const PaintStyle = cell.PaintStyle;

/// Result of drawing a single line into a fixed cell width.
pub const DrawnText = struct {
    /// Cells advanced from `x` (the ellipsis occupies one of them).
    used: usize,
    /// The text did not fit and an ellipsis was drawn.
    truncated: bool,
};

pub const ellipsis: u21 = 0x2026;

/// Display columns of `text` in a terminal grid.
pub fn width(text: []const u8) usize {
    return text_width.text(text);
}

/// Display columns an icon control reserves for icon artwork in `text`.
///
/// Nerd Font/Codicon private-use glyphs occupy two cells here even though the
/// terminal advance reported by `width` is one; `ui.Icon` uses this width.
pub fn iconWidth(text: []const u8) usize {
    return text_width.iconWidth(text);
}

/// Draws `text` on one row, clipped to `max_width` cells.
///
/// A cluster that does not fit is replaced by an ellipsis in the last drawn
/// cell, matching the terminal list-row overflow behavior: the result stays
/// inside `x .. x + max_width` and never splits a wide glyph. Grapheme
/// clusters are interned on the grid, so an emoji sequence or a combining
/// sequence stays one cell (or one two-cell glyph) on screen.
pub fn drawEllipsis(
    grid: *CellGrid,
    x: usize,
    y: usize,
    max_width: usize,
    text: []const u8,
    paint: PaintStyle,
) DrawnText {
    if (max_width == 0 or text.len == 0) {
        return .{ .used = 0, .truncated = text.len > 0 };
    }
    if (!text_width.hasNonAscii(text)) return drawAsciiEllipsis(grid, x, y, max_width, text, paint);

    var iterator = text_width.iterator(text);
    defer iterator.deinit();

    var column: usize = 0;
    var last_start: usize = 0;
    var last_width: usize = 1;
    while (iterator.next() catch return .{ .used = column, .truncated = true }) |cluster| {
        if (cluster.bytes.len == 1 and (cluster.bytes[0] < 0x20 or cluster.bytes[0] == 0x7f)) {
            // Controls are not glyphs; the cell primitive paints a space for
            // them, as the ASCII path does.
            if (column + 1 > max_width) {
                return replaceTailWithEllipsis(grid, x, y, max_width, column, last_start, last_width, paint);
            }
            last_start = column;
            last_width = 1;
            grid.putSpace(x + column, y, paint);
            column += 1;
            continue;
        }
        if (cluster.columns == 0) {
            // A base-less combining cluster joins the glyph drawn before it.
            if (column > 0) appendCluster(grid, x + column, y, cluster.bytes, paint);
            continue;
        }
        if (column + cluster.columns > max_width) {
            return replaceTailWithEllipsis(grid, x, y, max_width, column, last_start, last_width, paint);
        }
        last_start = column;
        last_width = cluster.columns;
        drawCluster(grid, x + column, y, cluster.bytes, cluster.columns, paint);
        column += cluster.columns;
    }
    return .{ .used = column, .truncated = false };
}

/// Draws a single cluster at `x`; multi-scalar clusters stay one glyph.
pub fn drawCluster(
    grid: *CellGrid,
    x: usize,
    y: usize,
    cluster: []const u8,
    cluster_width: usize,
    paint: PaintStyle,
) void {
    if (cluster.len == 0) return;
    const decoded = dom.decodeAt(cluster, 0);
    if (decoded.len == cluster.len) {
        grid.putCodepoint(x, y, decoded.cp, cluster_width, paint);
        return;
    }
    grid.putGraphemeKnownFirst(x, y, decoded.cp, cluster, cluster_width, paint) catch {
        // Interning only fails when the allocation itself fails; keep the base
        // glyph visible rather than dropping the whole cluster.
        grid.putCodepoint(x, y, decoded.cp, cluster_width, paint);
    };
}

/// Appends a zero-width cluster to the glyph immediately left of `right_col`.
pub fn appendCluster(
    grid: *CellGrid,
    right_col: usize,
    y: usize,
    cluster: []const u8,
    paint: PaintStyle,
) void {
    if (right_col == 0 or right_col > grid.cols or y >= grid.rows) return;

    // A wide glyph's continuation cell has width 0; step back to its base.
    var start = right_col - 1;
    if (grid.widthAt(start, y) == 0) {
        if (start == 0) return;
        start -= 1;
    }
    const base_width = grid.widthAt(start, y);
    if (base_width == 0) return;

    var buffer: [256]u8 = undefined;
    var length: usize = 0;
    const existing = grid.graphemeAt(start, y);
    if (existing.len > 0) {
        if (existing.len > buffer.len) return;
        @memcpy(buffer[0..existing.len], existing);
        length = existing.len;
    } else {
        var encoded: [4]u8 = undefined;
        const codepoint: u21 = @intCast(grid.cluster[grid.index(start, y)]);
        const encoded_len = std.unicode.utf8Encode(codepoint, &encoded) catch return;
        @memcpy(buffer[0..encoded_len], encoded[0..encoded_len]);
        length = encoded_len;
    }
    if (length + cluster.len > buffer.len) return;
    @memcpy(buffer[length..][0..cluster.len], cluster);
    length += cluster.len;

    const decoded = dom.decodeAt(buffer[0..length], 0);
    grid.putGraphemeKnownFirst(start, y, decoded.cp, buffer[0..length], base_width, paint) catch {};
}

fn drawAsciiEllipsis(
    grid: *CellGrid,
    x: usize,
    y: usize,
    max_width: usize,
    text: []const u8,
    paint: PaintStyle,
) DrawnText {
    var column: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (column + 1 > max_width) {
            return replaceTailWithEllipsis(grid, x, y, max_width, column, column -| 1, 1, paint);
        }
        grid.putCodepoint(x + column, y, text[index], 1, paint);
        column += 1;
        index += 1;
    }
    return .{ .used = column, .truncated = false };
}

fn replaceTailWithEllipsis(
    grid: *CellGrid,
    x: usize,
    y: usize,
    max_width: usize,
    column: usize,
    last_start: usize,
    last_width: usize,
    paint: PaintStyle,
) DrawnText {
    if (column == 0) {
        grid.putCodepoint(x, y, ellipsis, 1, paint);
        return .{ .used = 1, .truncated = true };
    }
    if (last_width > 1) {
        var offset: usize = 0;
        while (offset < last_width and last_start + offset < max_width) : (offset += 1) {
            grid.putSpace(x + last_start + offset, y, paint);
        }
        grid.putCodepoint(x + last_start, y, ellipsis, 1, paint);
        return .{ .used = last_start + 1, .truncated = true };
    }
    grid.putCodepoint(x + column - 1, y, ellipsis, 1, paint);
    return .{ .used = column, .truncated = true };
}
