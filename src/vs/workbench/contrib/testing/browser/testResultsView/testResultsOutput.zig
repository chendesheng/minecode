// Port of the content selection in testResultsOutput.ts. The output title and
// its lines are retained DOM runs built by `renderDom`; the caller owns the
// body pane and its window paints it. Terminal text cells substitute for the
// browser output/editor widgets. Full terminal ANSI styling, Markdown links,
// diff editor and interactive stack frames remain unported. Terminal marker
// sequences are stripped before the line becomes a DOM text run, so control
// bytes never reach the text layout.
const std = @import("std");
const ui = @import("ui");

/// Builds or updates the output title row and visible lines under `parent`.
/// `rect` is in the caller's pane coordinates. Existing run nodes and their
/// text children are reused across repaints and relayouts; surplus runs are
/// removed.
pub fn renderDom(parent: *ui.Node, rect: ui.Rect, title: []const u8, text: []const u8, scroll: *usize, focused: bool) !void {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (width == 0 or height == 0) return;
    const doc = parent.ownerDocument();
    const fg = ui.Color{ .r = 210, .g = 210, .b = 210 };
    var cursor = parent.firstChild();
    _ = try updateTextSpan(doc, parent, &cursor, x, y, width, title, fg, focused);
    const count = std.mem.count(u8, text, "\n") + 1;
    const page = height -| 1;
    scroll.* = @min(scroll.*, count -| page);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line: usize = 0;
    while (lines.next()) |entry| : (line += 1) {
        if (line < scroll.*) continue;
        if (line - scroll.* >= page) break;
        _ = try updateTextSpan(doc, parent, &cursor, x, y + 1 + line - scroll.*, width, std.mem.trimEnd(u8, entry, "\r"), fg, false);
    }
    while (cursor) |node| {
        const next = node.next;
        node.remove();
        cursor = next;
    }
}

/// Appends one absolutely positioned, single-cell-high text span, or updates
/// the next existing span slot. The span clips at `width` without an ellipsis,
/// matching the cell painter's hard truncation at the line width.
fn updateTextSpan(doc: *ui.Document, parent: *ui.Node, cursor: *?*ui.Node, left: usize, top: usize, width: usize, value: []const u8, fg: ui.Color, bold: bool) !*ui.Node {
    const span = if (cursor.*) |node| node else blk: {
        const node = try doc.createElement(.span);
        _ = try parent.appendChild(node);
        break :blk node;
    };
    cursor.* = span.next;
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        // `pre` preserves the leading indentation the cell painter wrote and,
        // like `nowrap`, never wraps; `nowrap` would collapse and trim spaces.
        .white_space = .pre,
        .overflow = .hidden,
    });
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(doc.allocator);
    const text = try visibleLine(doc.allocator, &buffer, value);
    const text_node = if (span.firstChild()) |node| node else blk: {
        const node = try doc.createText("");
        _ = try span.appendChild(node);
        break :blk node;
    };
    try text_node.setTextContent(text);
    try text_node.setStyle(.{ .color = fg, .bold = bold });
    return span;
}

/// The DOM text run for an output line: terminal CSI/OSC marker sequences are
/// dropped, and every other control byte becomes one space, which is what the
/// cell painter used to put in that cell. Lines without control bytes keep
/// their original slice.
fn visibleLine(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), line: []const u8) ![]const u8 {
    for (line) |byte| {
        if (byte >= 0x20 and byte != 0x7f) continue;
        var index: usize = 0;
        while (index < line.len) {
            // Do not paint terminal marker sequences as text.
            if (line[index] == 0x1b and index + 1 < line.len and line[index + 1] == '[') {
                index += 2;
                while (index < line.len) {
                    const value = line[index];
                    index += 1;
                    if (value >= 0x40 and value <= 0x7e) break;
                }
                continue;
            }
            if (line[index] == 0x1b and index + 1 < line.len and line[index + 1] == ']') {
                index += 2;
                while (index < line.len) {
                    if (line[index] == 0x07) {
                        index += 1;
                        break;
                    }
                    if (line[index] == 0x1b and index + 1 < line.len and line[index + 1] == '\\') {
                        index += 2;
                        break;
                    }
                    index += 1;
                }
                continue;
            }
            const decoded = ui.dom.decodeAt(line, index);
            if (decoded.len == 0) break;
            const start = index;
            index += decoded.len;
            if (decoded.cp < 32 or decoded.cp == 127) {
                try buffer.append(allocator, ' ');
                continue;
            }
            try buffer.appendSlice(allocator, line[start..index]);
        }
        return buffer.items;
    }
    return line;
}
