//! Frame-diff ANSI encoder.
//!
//! The process follows TermDOM's `generateANSI`: walk the diff row-major, move
//! the cursor only forward, erase a changed row before repainting it, and emit
//! only the cells that are not empty. A row that did not change is skipped
//! entirely, so an idle frame writes nothing. A cell-border set on a cell is
//! emitted as the terminal's border pen around that cell's glyph.
//!
//! Underlined cells emit SGR `4` and then the ECMA-48 style subparameter
//! (`4:2` double, `4:3` curly, `4:4` dotted, `4:5` dashed) when the cell
//! carries a non-single style. The plain `4` is the fallback for terminals
//! that do not implement underline subparameters. A cell with a non-zero
//! `underline_fg` also emits SGR `58` for its underline color (and `59` when
//! switching back); terminals without SGR 58 ignore it and keep the
//! foreground-colored underline.

const std = @import("std");
const cell = @import("../render/cell.zig");
const cell_border = @import("../render/cell_border.zig");
const grapheme = @import("../render/grapheme.zig");

const CellGrid = cell.CellGrid;
const ColorDepth = cell.ColorDepth;
const PaintStyle = cell.PaintStyle;

pub const Options = struct {
    color_depth: ColorDepth = .rgb,
    synchronized: bool = true,
};

pub fn encode(
    allocator: std.mem.Allocator,
    prev: ?*const CellGrid,
    next: *const CellGrid,
    options: Options,
) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    try encodeInto(allocator, &body, prev, next, options);
    if (body.items.len == 0) {
        body.deinit(allocator);
        return allocator.alloc(u8, 0);
    }
    return body.toOwnedSlice(allocator);
}

/// Encodes the frame diff directly into a caller-owned reusable buffer
/// (cleared retaining capacity first), so steady-state `Surface.render`
/// allocates zero bytes per frame.
pub fn encodeInto(
    allocator: std.mem.Allocator,
    body: *std.ArrayList(u8),
    prev: ?*const CellGrid,
    next: *const CellGrid,
    options: Options,
) !void {
    body.clearRetainingCapacity();

    // The synchronized start marker is appended lazily with the first changed
    // row: an unchanged frame must allocate nothing at all.
    var started = false;
    var wrote_content = false;
    var row: usize = 0;
    while (row < next.rows) : (row += 1) {
        // One pass yields both the diff decision and whether the new row has
        // anything to draw, instead of scanning the row twice.
        const scan = scanRow(prev, next, row);
        if (!scan.changed) continue;

        if (!started) {
            // One cursor/erase prefix per changed row plus glyph/style
            // headroom, instead of growing from zero.
            const estimate = 64 + next.rows * 24 + next.cols * 8;
            try body.ensureTotalCapacity(allocator, @min(estimate, 64 * 1024));
            if (options.synchronized) try body.appendSlice(allocator, "\x1b[?2026h");
            started = true;
        }

        // Reset first: erase-to-end uses the terminal's current background
        // with background-color erase. A stale marker background from a
        // previous row/frame must not paint the cells beyond the grid.
        try appendRowPrefix(body, allocator, row + 1);

        if (!scan.content) continue;
        try encodeRow(allocator, next, row, body, options.color_depth);
        if (next.has_borders) try encodeRoundedJoints(allocator, next, row, body);
        wrote_content = true;
    }

    if (body.items.len == 0) return;

    // One trailing reset for the whole frame instead of one per row: every
    // emitted row already begins with SGR 0, so the next row's erase never
    // depends on the previous row's final rendition state.
    if (wrote_content) try body.appendSlice(allocator, "\x1b[0m");
    if (options.synchronized) try body.appendSlice(allocator, "\x1b[?2026l");
}

const RowScan = struct {
    changed: bool,
    content: bool,
};

fn rowPlanesEqual(before: *const CellGrid, next: *const CellGrid, start: usize, end: usize) bool {
    if (!std.mem.eql(u32, before.cluster[start..end], next.cluster[start..end])) return false;
    if (!std.mem.eql(u32, before.fg[start..end], next.fg[start..end])) return false;
    if (!std.mem.eql(u32, before.bg[start..end], next.bg[start..end])) return false;
    if (!std.mem.eql(u32, before.underline_fg[start..end], next.underline_fg[start..end])) return false;
    if (!std.mem.eql(u16, before.attrs[start..end], next.attrs[start..end])) return false;

    if (before.has_graphemes or next.has_graphemes) {
        if (before.graphemes == next.graphemes) {
            if (!std.mem.eql(u32, before.grapheme[start..end], next.grapheme[start..end])) return false;
        } else {
            for (before.grapheme[start..end], next.grapheme[start..end]) |a_id, b_id| {
                if (!grapheme.Table.eql(before.graphemes, next.graphemes, a_id, b_id)) return false;
            }
        }
    }
    if (before.has_borders or next.has_borders) {
        if (before.borders == next.borders) {
            if (!std.mem.eql(u16, before.border[start..end], next.border[start..end])) return false;
        } else {
            for (before.border[start..end], next.border[start..end]) |a_id, b_id| {
                if (a_id == 0 and b_id == 0) continue;
                if (a_id == 0 or b_id == 0) return false;
                if (!before.borders.get(a_id).eqlPtr(next.borders.get(b_id))) return false;
            }
        }
    }
    return true;
}

fn rowSliceHasContent(next: *const CellGrid, start: usize, end: usize) bool {
    for (next.cluster[start..end]) |c| {
        if (c != 0) return true;
    }
    if (next.has_graphemes) {
        for (next.grapheme[start..end]) |g| {
            if (g != 0) return true;
        }
    }
    if (next.has_borders) {
        for (next.border[start..end]) |b| {
            if (b != 0) return true;
        }
    }
    return false;
}

/// One pass over a row that answers both questions the encoder asks: does it
/// differ from `prev`, and does `next` have any content to draw. Without a
/// previous frame a row is repainted exactly when it has content, matching the
/// old `rowChanged` result.
fn scanRow(prev: ?*const CellGrid, next: *const CellGrid, row: usize) RowScan {
    const start = row * next.cols;
    const end = start + next.cols;
    const before = prev orelse {
        const content = rowSliceHasContent(next, start, end);
        return .{ .changed = content, .content = content };
    };

    if (rowPlanesEqual(before, next, start, end)) {
        return .{ .changed = false, .content = false };
    }
    return .{ .changed = true, .content = rowSliceHasContent(next, start, end) };
}

fn encodeRoundedJoints(allocator: std.mem.Allocator, grid: *const CellGrid, row: usize, out: *std.ArrayList(u8)) !void {
    const start = row * grid.cols;
    for (grid.border[start .. start + grid.cols], 0..) |id, col| {
        if (id == 0) continue;
        const set = grid.borders.get(id).*;
        if (set.joints == 0) continue;
        const continuation = col > 0 and grid.widthAt(col - 1, row) == 2;
        try appendPrint(out, allocator, "\x1b[{d};{d}H", .{ row + 1, col + 1 });
        try cell_border.appendRoundCell(out, allocator, set, continuation);
    }
}

/// A two-cell glyph is only safe to write when the following cell is its empty
/// continuation; otherwise the terminal advances an extra column and shifts
/// the rest of the row.
fn hasWideContinuation(grid: *const CellGrid, row: usize, col: usize) bool {
    if (col + 1 >= grid.cols) return false;
    const next = row * grid.cols + col + 1;
    if (grid.cluster[next] != 0) return false;
    if (grid.has_graphemes and grid.grapheme[next] != 0) return false;
    return grid.widthAt(col + 1, row) == 0;
}

fn encodeRow(
    allocator: std.mem.Allocator,
    grid: *const CellGrid,
    row: usize,
    out: *std.ArrayList(u8),
    depth: ColorDepth,
) !void {
    const start = row * grid.cols;
    var last: usize = 0;
    var has_last = false;
    var col = grid.cols;
    while (col > 0) {
        col -= 1;
        const idx = start + col;
        if (grid.cluster[idx] != 0 or
            (grid.has_graphemes and grid.grapheme[idx] != 0) or
            (grid.has_borders and grid.border[idx] != 0))
        {
            last = col;
            has_last = true;
            break;
        }
    }
    if (!has_last) return;

    const check_graphemes = grid.has_graphemes;
    const check_borders = grid.has_borders;

    var current = PaintStyle{};
    var any_style = false;
    var current_pen: u16 = 0;
    col = 0;
    while (col <= last) {
        const index = start + col;
        const cluster = grid.cluster[index];
        const grapheme_id = if (check_graphemes) grid.grapheme[index] else 0;
        const width = (grid.attrs[index] & cell.Attr.width_mask) >> cell.Attr.width_shift;

        if (cluster == 0 and grapheme_id == 0) {
            // Continuation of the wide glyph on the previous column: the glyph
            // already advanced the cursor over this cell. A border that differs
            // on the continuation cell cannot be applied without reprinting the
            // glyph, so it is dropped here.
            if (width == 0 and col > 0 and grid.widthAt(col - 1, row) == 2) {
                col += 1;
                continue;
            }
            // An empty gap inside the painted run, or a border-only cell. The
            // space carries the border pen onto the cell.
            try emitStyle(allocator, out, &current, &any_style, grid, index, depth, &current_pen);
            if (check_borders or current_pen != 0) try emitBorderPen(allocator, out, grid, index, &current_pen);
            try out.append(allocator, ' ');
            col += 1;
            continue;
        }

        try emitStyle(allocator, out, &current, &any_style, grid, index, depth, &current_pen);
        if (check_borders or current_pen != 0) try emitBorderPen(allocator, out, grid, index, &current_pen);
        if (width == 2 and !hasWideContinuation(grid, row, col)) {
            // Hide an orphaned wide glyph instead of writing two cells for it.
            try out.append(allocator, ' ');
            col += 1;
            continue;
        }
        if (grapheme_id != 0) {
            try out.appendSlice(allocator, grid.graphemes.get(grapheme_id));
            col += 1;
        } else if (cluster >= 0x20 and cluster <= 0x7e) {
            // Batch contiguous printable ASCII cells with identical style and
            // border pen to avoid per-cell style/border checks and appends.
            var run_end = col + 1;
            const run_fg = current.fg;
            const run_bg = current.bg;
            const run_underline_fg = current.underline_fg;
            const run_attrs = current.attrs;
            const run_pen = current_pen;
            while (run_end <= last) : (run_end += 1) {
                const ri = start + run_end;
                const rc = grid.cluster[ri];
                if (rc < 0x20 or rc > 0x7e) break;
                if (check_graphemes and grid.grapheme[ri] != 0) break;
                if (grid.fg[ri] != run_fg or grid.bg[ri] != run_bg or grid.underline_fg[ri] != run_underline_fg or
                    (grid.attrs[ri] & cell.Attr.style_mask) != run_attrs) break;
                if (check_borders and grid.border[ri] != run_pen) break;
            }
            const run_len = run_end - col;
            try out.ensureUnusedCapacity(allocator, run_len);
            for (grid.cluster[start + col .. start + run_end]) |c| {
                out.appendAssumeCapacity(@intCast(c));
            }
            col = run_end;
        } else {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(cluster), &buf) catch {
                try out.append(allocator, '?');
                col += 1;
                continue;
            };
            try out.appendSlice(allocator, buf[0..len]);
            col += 1;
        }
    }

    if (any_style or current_pen != 0) try out.appendSlice(allocator, "\x1b[0m");
}

/// Emits the border pen for a cell when it differs from the current pen. A pen
/// is a rendition state like SGR: every cell written while it is set takes it,
/// and SGR 0 clears it. Only segments whose stroke changes or disappears are
/// touched, per the protocol's application guidance.
fn emitBorderPen(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    grid: *const CellGrid,
    index: usize,
    current_pen: *u16,
) !void {
    const wanted = grid.border[index];
    if (wanted == current_pen.*) return;
    const before = if (current_pen.* == 0) cell_border.Set.empty() else grid.borders.get(current_pen.*).*;
    const after = if (wanted == 0) cell_border.Set.empty() else grid.borders.get(wanted).*;
    try cell_border.appendPenDiff(out, allocator, before, after);
    current_pen.* = wanted;
}

fn emitStyle(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    current: *PaintStyle,
    any_style: *bool,
    grid: *const CellGrid,
    index: usize,
    depth: ColorDepth,
    current_pen: *u16,
) !void {
    const wanted = PaintStyle{
        .fg = grid.fg[index],
        .bg = grid.bg[index],
        .underline_fg = grid.underline_fg[index],
        .attrs = grid.attrs[index] & cell.Attr.style_mask,
    };
    if (current.eql(wanted) and (any_style.* or PaintStyle.eql(wanted, .{}))) return;

    // Syntax highlighting usually changes just the foreground. Keep the
    // background, attributes and border pen intact instead of resetting and
    // re-emitting their escapes for every token. The row prefix has already
    // established the default rendition.
    if (current.attrs == wanted.attrs) {
        if (wanted.fg != current.fg) {
            if (wanted.fg == 0) try out.appendSlice(allocator, "\x1b[39m") else try writeColor(allocator, out, wanted.fg, true, depth);
        }
        if (wanted.bg != current.bg) {
            if (wanted.bg == 0) try out.appendSlice(allocator, "\x1b[49m") else try writeColor(allocator, out, wanted.bg, false, depth);
        }
        if (wanted.underline_fg != current.underline_fg) {
            if (wanted.underline_fg == 0) {
                try out.appendSlice(allocator, "\x1b[59m");
            } else {
                try writeUnderlineColor(allocator, out, wanted.underline_fg, depth);
            }
        }
        current.* = wanted;
        any_style.* = true;
        return;
    }

    try out.appendSlice(allocator, "\x1b[0m");
    current_pen.* = 0;
    if (wanted.fg != 0) try writeColor(allocator, out, wanted.fg, true, depth);
    if (wanted.bg != 0) try writeColor(allocator, out, wanted.bg, false, depth);

    if ((wanted.attrs & cell.Attr.bold) != 0) try out.appendSlice(allocator, "\x1b[1m");
    if ((wanted.attrs & cell.Attr.dim) != 0) try out.appendSlice(allocator, "\x1b[2m");
    if ((wanted.attrs & cell.Attr.italic) != 0) try out.appendSlice(allocator, "\x1b[3m");
    if ((wanted.attrs & (cell.Attr.underline | cell.Attr.underline_style_mask)) != 0) {
        // Emit a plain underline first: terminals without ECMA-48 4:x
        // subparameters keep it and ignore or mis-parse only the extra SGR.
        try out.appendSlice(allocator, "\x1b[4m");
        switch (cell.underlineStyleOf(wanted.attrs)) {
            .single => {},
            .double => try out.appendSlice(allocator, "\x1b[4:2m"),
            .curly => try out.appendSlice(allocator, "\x1b[4:3m"),
            .dotted => try out.appendSlice(allocator, "\x1b[4:4m"),
            .dashed => try out.appendSlice(allocator, "\x1b[4:5m"),
        }
        if (wanted.underline_fg != 0) try writeUnderlineColor(allocator, out, wanted.underline_fg, depth);
    }
    if ((wanted.attrs & cell.Attr.blink) != 0) try out.appendSlice(allocator, "\x1b[5m");
    if ((wanted.attrs & cell.Attr.inverse) != 0) try out.appendSlice(allocator, "\x1b[7m");
    if ((wanted.attrs & cell.Attr.strikethrough) != 0) try out.appendSlice(allocator, "\x1b[9m");
    if ((wanted.attrs & cell.Attr.overline) != 0) try out.appendSlice(allocator, "\x1b[53m");

    current.* = wanted;
    any_style.* = true;
}

fn appendRowPrefix(out: *std.ArrayList(u8), allocator: std.mem.Allocator, row_1based: usize) !void {
    var buf: [32]u8 = undefined;
    @memcpy(buf[0..6], "\x1b[0m\x1b[");
    var len: usize = 6;
    len += writeDecimalUsize(buf[len..], row_1based);
    @memcpy(buf[len .. len + 6], ";1H\x1b[K");
    len += 6;
    try out.appendSlice(allocator, buf[0..len]);
}

fn writeDecimalUsize(buf: []u8, value: usize) usize {
    var v = value;
    var tmp: [20]u8 = undefined;
    var count: usize = 0;
    while (true) {
        tmp[count] = @intCast('0' + (v % 10));
        count += 1;
        v /= 10;
        if (v == 0) break;
    }
    for (0..count) |i| {
        buf[i] = tmp[count - 1 - i];
    }
    return count;
}

fn appendPrint(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, fmt, args);
    try out.appendSlice(allocator, text);
}

fn writeColor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: u32,
    foreground: bool,
    depth: ColorDepth,
) !void {
    const rgb = cell.unpackColor(value);
    switch (depth) {
        .rgb => {
            var buf: [19]u8 = undefined;
            @memcpy(buf[0..7], if (foreground) "\x1b[38;2;" else "\x1b[48;2;");
            var len: usize = 7;
            len += writeDecimalByte(buf[len..], rgb.r);
            buf[len] = ';';
            len += 1;
            len += writeDecimalByte(buf[len..], rgb.g);
            buf[len] = ';';
            len += 1;
            len += writeDecimalByte(buf[len..], rgb.b);
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
        .ansi256 => {
            var buf: [12]u8 = undefined;
            @memcpy(buf[0..7], if (foreground) "\x1b[38;5;" else "\x1b[48;5;");
            var len: usize = 7;
            len += writeDecimalByte(buf[len..], rgbTo256(rgb));
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
        .ansi => {
            const index = rgbToAnsi(rgb);
            const code: u8 = if (foreground)
                (if (index < 8) 30 + index else 90 + index - 8)
            else
                (if (index < 8) 40 + index else 100 + index - 8);
            var buf: [6]u8 = undefined;
            buf[0] = 0x1b;
            buf[1] = '[';
            var len: usize = 2;
            len += writeDecimalByte(buf[len..], code);
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
    }
}

fn writeUnderlineColor(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: u32,
    depth: ColorDepth,
) !void {
    const rgb = cell.unpackColor(value);
    switch (depth) {
        .rgb => {
            var buf: [24]u8 = undefined;
            const prefix = "\x1b[58:2::";
            @memcpy(buf[0..prefix.len], prefix);
            var len: usize = prefix.len;
            len += writeDecimalByte(buf[len..], rgb.r);
            buf[len] = ':';
            len += 1;
            len += writeDecimalByte(buf[len..], rgb.g);
            buf[len] = ':';
            len += 1;
            len += writeDecimalByte(buf[len..], rgb.b);
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
        .ansi256 => {
            var buf: [15]u8 = undefined;
            const prefix = "\x1b[58:5:";
            @memcpy(buf[0..prefix.len], prefix);
            var len: usize = prefix.len;
            len += writeDecimalByte(buf[len..], rgbTo256(rgb));
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
        .ansi => {
            var buf: [15]u8 = undefined;
            const prefix = "\x1b[58:5:";
            @memcpy(buf[0..prefix.len], prefix);
            var len: usize = prefix.len;
            len += writeDecimalByte(buf[len..], rgbToAnsi(rgb));
            buf[len] = 'm';
            len += 1;
            try out.appendSlice(allocator, buf[0..len]);
        },
    }
}

fn writeDecimalByte(buf: []u8, value: u8) usize {
    var len: usize = 0;
    if (value >= 100) {
        buf[len] = '0' + value / 100;
        len += 1;
    }
    if (value >= 10) {
        buf[len] = '0' + (value / 10) % 10;
        len += 1;
    }
    buf[len] = '0' + value % 10;
    return len + 1;
}

const ansi_palette = [_][3]u8{
    .{ 0x00, 0x00, 0x00 }, .{ 0xcd, 0x00, 0x00 }, .{ 0x00, 0xcd, 0x00 }, .{ 0xcd, 0xcd, 0x00 },
    .{ 0x00, 0x00, 0xee }, .{ 0xcd, 0x00, 0xcd }, .{ 0x00, 0xcd, 0xcd }, .{ 0xe5, 0xe5, 0xe5 },
    .{ 0x7f, 0x7f, 0x7f }, .{ 0xff, 0x00, 0x00 }, .{ 0x00, 0xff, 0x00 }, .{ 0xff, 0xff, 0x00 },
    .{ 0x5c, 0x5c, 0xff }, .{ 0xff, 0x00, 0xff }, .{ 0x00, 0xff, 0xff }, .{ 0xff, 0xff, 0xff },
};

/// Precomputed 6-level color cube and 24-level grayscale tables matching the
/// exact `@round` float quantization with zero runtime floating-point math.
const cube_index_table: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (0..256) |v| {
        table[v] = @intFromFloat(@round(@as(f64, @floatFromInt(v)) / 255.0 * 5.0));
    }
    break :blk table;
};

const gray_index_table: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (0..256) |v| {
        if (v < 8) {
            table[v] = 0;
        } else if (v > 248) {
            table[v] = 15;
        } else {
            table[v] = @intCast(@as(u32, @intFromFloat(@round((@as(f64, @floatFromInt(v - 8)) / 247.0) * 23.0))) + 232);
        }
    }
    break :blk table;
};

pub fn rgbTo256(rgb: @import("../style/style.zig").Color) u8 {
    if (rgb.r == rgb.g and rgb.g == rgb.b) return gray_index_table[rgb.r];
    return 16 + 36 * cube_index_table[rgb.r] + 6 * cube_index_table[rgb.g] + cube_index_table[rgb.b];
}

pub fn rgbToAnsi(rgb: @import("../style/style.zig").Color) u8 {
    var best: u8 = 0;
    var best_distance: i32 = std.math.maxInt(i32);
    const r: i32 = rgb.r;
    const g: i32 = rgb.g;
    const b: i32 = rgb.b;
    inline for (ansi_palette, 0..) |entry, index| {
        const dr = r - @as(i32, entry[0]);
        const dg = g - @as(i32, entry[1]);
        const db = b - @as(i32, entry[2]);
        const distance = dr * dr + dg * dg + db * db;
        if (distance < best_distance) {
            best_distance = distance;
            best = @intCast(index);
        }
    }
    return best;
}
