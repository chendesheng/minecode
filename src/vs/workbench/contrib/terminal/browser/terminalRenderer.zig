// Terminal adaptation of the xterm.js renderer. Publish styled text runs
// at emulator column offsets under the terminal container. The UI document
// owns clipping, ordering and painting. Panel and editor instances publish
// a hardware caret relative to the focused terminal container.
const std = @import("std");
const abi = @import("terminal-vt");
const ui = @import("ui");
const emulator_mod = @import("./terminalEmulator.zig");

const TerminalEmulator = emulator_mod.TerminalEmulator;

pub fn render(emulator: *TerminalEmulator, parent: *ui.Node, left: usize, top: usize, width: usize, height: usize) !void {
    try emulator.update();
    const state = &emulator.frame;
    const doc = parent.ownerDocument();
    const cols = @min(width, @as(usize, state.cols));
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(doc.allocator);
    var next_child = parent.firstChild();
    for (0..@min(height, @as(usize, state.rows))) |row| {
        var start: usize = 0;
        while (start < cols) {
            var cells: [128]emulator_mod.Cell = undefined;
            const count = @min(cols - start, cells.len);
            emulator.readRow(row, start, cells[0..count]);
            var i: usize = 0;
            while (i < count) {
                if (cells[i].spacer) {
                    i += 1;
                    continue;
                }
                const first = cells[i];
                const from = i;
                text.clearRetainingCapacity();
                var end = from;
                while (i < count) : (i += 1) {
                    const c = cells[i];
                    if (c.spacer) continue;
                    if (c.fg != first.fg or c.bg != first.bg or c.attrs != first.attrs) break;
                    end = i + c.width;
                    var buf: [256]u8 = undefined;
                    if (c.grapheme) |cluster| {
                        var out = abi.Output.init(&buf);
                        abi.minecode_vt_grapheme(c.codepoint, cluster, c.grapheme_len, &out);
                        try text.appendSlice(doc.allocator, buf[0..out.len]);
                    } else if (c.codepoint != 0) {
                        const len = try std.unicode.utf8Encode(@intCast(c.codepoint), &buf);
                        try text.appendSlice(doc.allocator, buf[0..len]);
                    } else try text.append(doc.allocator, ' ');
                }
                const run = next_child orelse blk: {
                    const created = try doc.createElement(.span);
                    _ = try parent.appendChild(created);
                    break :blk created;
                };
                next_child = run.nextSibling();
                const attr = ui.cell.Attr;
                try run.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(left + start + from) },
                    .top = .{ .cells = @floatFromInt(top + row) },
                    .width = .{ .cells = @floatFromInt(@min(end, cols - start) -| from) },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .color = if (first.fg == 0) null else ui.cell.unpackColor(first.fg),
                    .background = if (first.bg == 0) null else ui.cell.unpackColor(first.bg),
                    .bold = first.attrs & attr.bold != 0,
                    .italic = first.attrs & attr.italic != 0,
                    .underline = first.attrs & attr.underline != 0,
                    .strikethrough = first.attrs & attr.strikethrough != 0,
                    .dim = first.attrs & attr.dim != 0,
                    .reverse = first.attrs & attr.inverse != 0,
                });
                if (first.attrs & (attr.blink | attr.overline) != 0) {
                    try run.setDecoration(.{ .text_effects = .{
                        .blink = first.attrs & attr.blink != 0,
                        .overline = first.attrs & attr.overline != 0,
                    } });
                } else {
                    try run.setDecoration(null);
                }
                const text_node = run.firstChild() orelse blk: {
                    const created = try doc.createText("");
                    _ = try run.appendChild(created);
                    break :blk created;
                };
                try text_node.setTextContent(text.items);
            }
            start += count;
        }
    }
    while (next_child) |node| : (next_child = node.nextSibling()) node.remove();
    if (!state.held) emulator.cleanRenderState();
}

pub const Cursor = struct {
    col: usize,
    row: usize,
};

/// A split terminal paints into its own subtree but shares a focus target
/// with the other panes. Only the active pane may publish a caret.
pub fn publishCursor(emulator: *const TerminalEmulator, owner: *ui.Node, left: usize, top: usize, width: usize, height: usize) void {
    const doc = owner.ownerDocument();
    if (doc.focusedElement() != owner) return;
    const rect = ui.Rect.fromFloats(@floatFromInt(left), @floatFromInt(top), @floatFromInt(width), @floatFromInt(height));
    const cursor = cursorCell(emulator, rect) orelse return doc.clearTextCursor(owner);
    doc.text_cursor = .{ .owner = owner, .column = cursor.col, .row = cursor.row, .shape = .block };
}

/// Reports the shell cursor in the supplied rectangle when visible in the viewport.
/// The caller decides whether the terminal owns focus.
pub fn cursorCell(emulator: *const TerminalEmulator, rect: ui.Rect) ?Cursor {
    const state = &emulator.frame;
    if (!state.cursor_visible) return null;
    const origin_x = rect.x.snap();
    const origin_y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (state.cursor_x >= width or state.cursor_y >= height) return null;
    return .{ .col = origin_x + state.cursor_x, .row = origin_y + state.cursor_y };
}
