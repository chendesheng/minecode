//! The table formatting context. Like WebKit AutoTableLayout and RenderTable,
//! measure columns across all sections before laying out the cells and rows.
//! The terminal uses one shared stroke between columns, a one-cell inset,
//! and top-aligned cells. Spanning cells and fixed table layout are omitted.
//! Virtual views can read the same fragments used by the painter.
const std = @import("std");
const box = @import("box.zig");
const dom = @import("../dom/dom.zig");
const style = @import("../style/style.zig");
const linebreak = @import("linebreak.zig");
const Unit = style.LayoutUnit;
const Box = box.LayoutBox;
const Allocator = std.mem.Allocator;

pub const Row = struct {
    node: *Box,
    group: ?*Box,
    cells: []*Box,
    header: bool,
};

pub const Grid = struct {
    rows: []Row,
    widths: []const usize,
    width: usize,

    fn collectRows(allocator: Allocator, root: *Box) !std.ArrayList(Row) {
        var rows: std.ArrayList(Row) = .empty;
        var child_cursor = root.firstChild();
        while (child_cursor) |child| : (child_cursor = child.next) {
            if (child.isText()) continue;
            switch (child.styleConst().display) {
                .table_row_group => {
                    var row_cursor = child.firstChild();
                    while (row_cursor) |row| : (row_cursor = row.next) {
                        if (!row.isText() and row.styleConst().display == .table_row) try appendRow(allocator, &rows, row, child);
                    }
                },
                .table_row => try appendRow(allocator, &rows, child, null),
                else => {},
            }
        }
        return rows;
    }

    pub fn solve(allocator: Allocator, doc: *const dom.Document, root: *Box, available: usize, fill: bool) !Grid {
        const rows = try collectRows(allocator, root);
        var count: usize = 0;
        for (rows.items) |row| count = @max(count, row.cells.len);
        if (count == 0) return .{ .rows = &.{}, .widths = &.{}, .width = 0 };

        const widths = try allocator.alloc(usize, count);
        const minima = try allocator.alloc(usize, count);
        @memset(widths, 1);
        @memset(minima, 1);
        var buffer: std.ArrayList(u8) = .empty;
        var breaks: std.ArrayList(linebreak.Break) = .empty;
        const tables = linebreak.LineBreakTables.value();
        for (rows.items) |row| {
            for (row.cells, 0..) |cell, i| {
                buffer.clearRetainingCapacity();
                try collectText(allocator, cell, &buffer);
                breaks.clearRetainingCapacity();
                try linebreak.collect(allocator, &tables, buffer.items, &breaks);
                var start: usize = 0;
                var minimum: usize = 1;
                for (breaks.items) |point| {
                    if (point.position <= start) continue;
                    minimum = @max(minimum, doc.measureText(std.mem.trimEnd(u8, buffer.items[start..point.position], " \t")));
                    start = point.position;
                }
                minimum = @max(minimum, doc.measureText(buffer.items[start..]));
                const cell_style = cell.styleConst();
                const limit = if (cell_style.dims.isCells(.max_width)) cell_style.dims.cellsVal(.max_width).snap() else std.math.maxInt(usize);
                const preferred = if (cell_style.dims.isCells(.width)) cell_style.dims.cellsVal(.width).snap() else doc.measureText(buffer.items);
                widths[i] = @max(widths[i], @min(limit, preferred));
                minima[i] = @max(minima[i], @min(minimum, limit, preferred));
            }
        }
        const overhead = 1 + 3 * count;
        const target = available -| overhead;
        var total: usize = 0;
        for (widths) |w| total += w;
        if (total > target) {
            // Lower the widest columns to a common cap. Binary search avoids
            // iterating once per character of a very long cell.
            var low: usize = 0;
            var high: usize = total;
            while (low < high) {
                const cap = low + (high - low) / 2;
                var sum: usize = 0;
                for (widths, minima) |w, min| sum += @max(min, @min(w, cap));
                if (sum < target) low = cap + 1 else high = cap;
            }
            total = 0;
            for (widths, minima) |*w, min| {
                w.* = @max(min, @min(w.*, low));
                total += w.*;
            }
            for (widths, minima) |*w, min| {
                if (total <= target) break;
                if (w.* == low and w.* > min) {
                    w.* -= 1;
                    total -= 1;
                }
            }
        } else if (fill and total < target) {
            var used: usize = 0;
            var assigned: usize = 0;
            for (widths) |*w| {
                used += w.*;
                const end = @as(usize, @intCast(@as(u128, used) * target / total));
                w.* = end - assigned;
                assigned = end;
            }
            total = target;
        }
        return .{ .rows = rows.items, .widths = widths, .width = total + overhead };
    }

    fn appendRow(a: Allocator, rows: *std.ArrayList(Row), row: *Box, group: ?*Box) !void {
        var cells: std.ArrayList(*Box) = .empty;
        var all_header = true;
        var cell_cursor = row.firstChild();
        while (cell_cursor) |cell| : (cell_cursor = cell.next) {
            if (cell.isText() or cell.styleConst().display != .table_cell) continue;
            try cells.append(a, cell);
            all_header = all_header and cell.owner.?.isTag(.th);
        }
        const header = if (group) |section| section.owner.?.isTag(.thead) else all_header;
        if (cells.items.len != 0) try rows.append(a, .{ .node = row, .group = group, .cells = cells.items, .header = header });
    }

    fn collectText(a: Allocator, current: *Box, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (current.isText()) {
            try out.appendSlice(a, current.asTextConst().text);
            return;
        }
        var child_cursor = current.firstChild();
        while (child_cursor) |child| : (child_cursor = child.next) try collectText(a, child, out);
    }

    pub fn single(a: Allocator, row: *Box, fragment: dom.TableRow) !Grid {
        var rows: std.ArrayList(Row) = .empty;
        try appendRow(a, &rows, row, null);
        var width: usize = 1;
        for (fragment.widths) |w| width += w + 3;
        return .{ .rows = rows.items, .widths = fragment.widths, .width = width };
    }

    pub fn rule(self: Grid, a: Allocator, kind: enum { top, middle, bottom }) ![]const u8 {
        const glyphs: [3][]const u8 = switch (kind) {
            .top => .{ "┌", "┬", "┐" },
            .middle => .{ "├", "┼", "┤" },
            .bottom => .{ "└", "┴", "┘" },
        };
        var text: std.ArrayList(u8) = .empty;
        try text.ensureTotalCapacity(a, self.width * "─".len);
        try text.appendSlice(a, glyphs[0]);
        for (self.widths, 0..) |width, i| {
            for (0..width + 2) |_| try text.appendSlice(a, "─");
            try text.appendSlice(a, glyphs[if (i + 1 == self.widths.len) 2 else 1]);
        }
        return text.items;
    }
};

pub fn horizontalRule(a: Allocator, width: usize) ![]const u8 {
    const bytes = try a.alloc(u8, width * "─".len);
    for (0..width) |i| @memcpy(bytes[i * "─".len ..][0.."─".len], "─");
    return bytes;
}

/// Read the measured grid as logical rows for scrolling and copying.
/// The returned slices borrow the box tree and the caller's scratch arena.
pub const Part = struct {
    kind: enum { rule, space, text, ellipsis },
    x: usize,
    width: usize,
    text: []const u8,
    source: ?*dom.Node = null,
    column: ?usize = null,

    fn before(_: void, left: Part, right: Part) bool {
        return left.x < right.x;
    }
};

pub const Line = struct {
    fragment: dom.TableRow,
    row: ?usize = null,
    parts: std.ArrayList(Part) = .empty,
};

pub fn project(a: Allocator, tree: *const box.BoxTree, table_node: *dom.Node) ![]Line {
    const root = tree.find(table_node) orelse return &.{};
    const root_content = root.contentRect();
    const x = root_content.x.snap();
    const y = root_content.y.snap();
    const height = root_content.h.snap();
    if (height == 0) return &.{};
    const rows = try Grid.collectRows(a, root);
    var widest: []const *Box = &.{};
    for (rows.items) |row| {
        if (row.cells.len > widest.len) widest = row.cells;
    }
    const widths = try a.alloc(usize, widest.len);
    for (widest, widths) |cell, *width| width.* = cell.contentRect().w.snap();
    const lines = try a.alloc(Line, height);
    for (lines, 0..) |*line, i| {
        line.* = .{ .fragment = .{ .widths = widths, .kind = if (i == 0) .top else if (i + 1 == height) .bottom else .middle } };
    }
    for (tree.decorationFragmentsFor(root)) |frag| {
        const i = frag.y.snap() -| y;
        if (i < lines.len) try lines[i].parts.append(a, .{
            .kind = .rule,
            .x = frag.x.snap() -| x,
            .width = frag.width.snap(),
            .text = frag.text,
        });
    }
    for (rows.items, 0..) |row, index| {
        const start = row.node.rect.y.snap() -| y;
        const end = start + row.node.rect.h.snap();
        for (lines[start..end]) |*line| {
            line.row = index;
            line.fragment.kind = if (row.header) .header else .body;
        }
        for (row.cells, 0..) |cell, column| {
            try collectParts(a, tree, cell, lines, x, y, cell.contentRect().right().snap(), column);
        }
    }
    for (lines) |*line| {
        const parts = line.parts.items;
        std.mem.sort(Part, parts, {}, Part.before);
        line.parts = .empty;
        var cursor: usize = 0;
        for (parts) |part| {
            if (part.x > cursor) {
                const gap = try a.alloc(u8, part.x - cursor);
                @memset(gap, ' ');
                try line.parts.append(a, .{ .kind = .space, .x = cursor, .width = gap.len, .text = gap });
            }
            try line.parts.append(a, part);
            cursor = part.x + part.width;
        }
    }
    return lines;
}

fn collectParts(a: Allocator, tree: *const box.BoxTree, current: *const Box, lines: []Line, x: usize, y: usize, end: usize, column: usize) Allocator.Error!void {
    const ellipses = tree.line_ellipses.get(current);
    if (ellipses) |markers| for (markers) |marker| {
        const i = marker.text_y.snap() -| y;
        if (marker.marker and i < lines.len) try lines[i].parts.append(a, .{
            .kind = .ellipsis,
            .x = marker.x.snap() -| x,
            .width = 1,
            .text = "…",
            .column = column,
        });
    };
    if (current.isText()) {
        for (current.asTextConst().text_fragments) |fragment| {
            const i = fragment.y.snap() -| y;
            if (i >= lines.len) continue;
            var limit = end;
            for (lines[i].parts.items) |part| {
                if (part.column == column and part.kind == .ellipsis) limit = @min(limit, x + part.x);
            }
            const available = limit -| fragment.x.snap();
            if (available == 0) continue;
            var text = fragment.text;
            var width = fragment.width.snap();
            if (width > available) {
                var it = @import("../text_width.zig").iterator(text);
                defer it.deinit();
                width = 0;
                var bytes: usize = 0;
                while (try it.next()) |cluster| {
                    if (width + cluster.columns > available) break;
                    width += cluster.columns;
                    bytes += cluster.bytes.len;
                }
                text = text[0..bytes];
            }
            if (text.len != 0) try lines[i].parts.append(a, .{
                .kind = .text,
                .x = fragment.x.snap() -| x,
                .width = width,
                .text = text,
                .source = current.owner,
                .column = column,
            });
        }
        return;
    }
    var child_cursor = current.firstChild();
    while (child_cursor) |child| : (child_cursor = child.next) try collectParts(a, tree, child, lines, x, y, end, column);
}
