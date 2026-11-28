// Port of the content selection in testResultsOutput.ts. Terminal text cells
// substitute for the browser output/editor widgets. Full terminal ANSI styling,
// Markdown links, diff editor and interactive stack frames remain unported.
const std = @import("std");
const ui = @import("ui");

pub fn drawText(grid: *ui.CellGrid, x: usize, y: usize, width: usize, text: []const u8, style: ui.cell.PaintStyle) void {
    var column: usize = 0;
    var index: usize = 0;
    while (index < text.len and column < width) {
        // Do not paint terminal control sequences as arbitrary cell contents.
        if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '[') {
            index += 2;
            while (index < text.len) {
                const byte = text[index];
                index += 1;
                if (byte >= 0x40 and byte <= 0x7e) break;
            }
            continue;
        }
        if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == ']') {
            index += 2;
            while (index < text.len) {
                if (text[index] == 0x07) {
                    index += 1;
                    break;
                }
                if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '\\') {
                    index += 2;
                    break;
                }
                index += 1;
            }
            continue;
        }
        const decoded = ui.dom.decodeAt(text, index);
        if (decoded.len == 0) break;
        index += decoded.len;
        const cp = if (decoded.cp < 32 or decoded.cp == 127) ' ' else decoded.cp;
        const size = ui.dom.defaultMeasureWidth(cp);
        if (column + size > width) break;
        grid.putCodepoint(x + column, y, cp, size, style);
        column += size;
    }
}

pub fn render(grid: *ui.CellGrid, rect: ui.Rect, title: []const u8, text: []const u8, scroll: *usize, focused: bool) void {
    const x = ui.cell.snap(rect.x);
    const y = ui.cell.snap(rect.y);
    const width = ui.cell.snap(rect.w);
    const height = ui.cell.snap(rect.h);
    if (width == 0 or height == 0) return;
    const style: ui.cell.PaintStyle = .{ .fg = ui.cell.packColor(.{ .r = 210, .g = 210, .b = 210 }), .bg = ui.cell.packColor(.{ .r = 30, .g = 30, .b = 33 }) };
    grid.fillRect(rect.x, rect.y, rect.w, rect.h, style);
    var header = style;
    if (focused) header.attrs |= ui.cell.Attr.bold;
    drawText(grid, x, y, width, title, header);
    const count = std.mem.count(u8, text, "\n") + 1;
    const page = height -| 1;
    scroll.* = @min(scroll.*, count -| page);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line: usize = 0;
    while (lines.next()) |entry| : (line += 1) {
        if (line < scroll.*) continue;
        if (line - scroll.* >= page) break;
        drawText(grid, x, y + 1 + line - scroll.*, width, std.mem.trimEnd(u8, entry, "\r"), style);
    }
}
