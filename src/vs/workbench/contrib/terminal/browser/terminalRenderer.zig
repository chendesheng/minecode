// Terminal cell rendering into the workbench frame.
//
// This is the terminal view counterpart of VS Code's xterm.js DOM renderer.
// It reads libghostty-vt's render state (colors resolved from the workbench
// terminal palette) and paints cells into the shared cell grid. Cursor
// placement is reported to the workbench so the real terminal cursor is used.

const abi = @import("terminal-vt");
const ui = @import("ui");
const emulator_mod = @import("./terminalEmulator.zig");

const TerminalEmulator = emulator_mod.TerminalEmulator;

pub fn paint(emulator: *TerminalEmulator, grid: *ui.CellGrid, rect: ui.Rect) !void {
    emulator.update() catch return;
    const state = &emulator.frame;
    const origin_x = ui.cell.snap(rect.x);
    const origin_y = ui.cell.snap(rect.y);
    const width = @min(ui.cell.snap(rect.w), grid.cols -| origin_x);
    const height = @min(ui.cell.snap(rect.h), grid.rows -| origin_y);
    if (width == 0 or height == 0) return;

    const rows = @min(@as(usize, state.rows), height);
    var row_index: usize = 0;
    while (row_index < rows) : (row_index += 1) {
        const cols = @min(@as(usize, state.cols), width);
        var start: usize = 0;
        while (start < cols) {
            var cells: [128]emulator_mod.Cell = undefined;
            const count = @min(cols - start, cells.len);
            emulator.readRow(row_index, start, cells[0..count]);
            for (cells[0..count], start..) |cell, x| {
                if (cell.spacer) continue;
                const style: ui.cell.PaintStyle = .{ .fg = cell.fg, .bg = cell.bg, .attrs = cell.attrs };
                if (cell.grapheme) |cluster| {
                    var utf8: [256]u8 = undefined;
                    var out = abi.Output.init(&utf8);
                    abi.minecode_vt_grapheme(cell.codepoint, cluster, cell.grapheme_len, &out);
                    const len = out.len;
                    if (len > 0) {
                        try grid.putGrapheme(origin_x + x, origin_y + row_index, utf8[0..len], cell.width, style);
                        continue;
                    }
                } else if (cell.codepoint != 0) {
                    grid.putCodepoint(origin_x + x, origin_y + row_index, @intCast(cell.codepoint), cell.width, style);
                    continue;
                }
                grid.putSpace(origin_x + x, origin_y + row_index, style);
            }
            start += count;
        }
    }
    if (!state.held) emulator.cleanRenderState();
}

pub const Cursor = struct {
    col: usize,
    row: usize,
};

/// Reports the shell cursor in global cells when it is visible in the viewport.
/// The caller decides whether the terminal owns focus.
pub fn cursorCell(emulator: *const TerminalEmulator, rect: ui.Rect) ?Cursor {
    const state = &emulator.frame;
    if (!state.cursor_visible) return null;
    const origin_x = ui.cell.snap(rect.x);
    const origin_y = ui.cell.snap(rect.y);
    const width = ui.cell.snap(rect.w);
    const height = ui.cell.snap(rect.h);
    if (state.cursor_x >= width or state.cursor_y >= height) return null;
    return .{ .col = origin_x + state.cursor_x, .row = origin_y + state.cursor_y };
}
