// Tests for the terminal view's render-state-to-cell conversion.
const std = @import("std");
const ui = @import("ui");
const emulator_mod = @import("./terminalEmulator.zig");
const view = @import("./terminalRenderer.zig");

test "terminalView: paints text and reports the cursor" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{
        .cols = 20,
        .rows = 3,
        .host = .{ .context = undefined },
    });
    defer emulator.deinit();

    emulator.feed("hi\r\n");
    try emulator.update();
    var grid = try ui.CellGrid.init(allocator, 20, 3);
    defer grid.deinit();
    const rect = ui.Rect{ .x = 0, .y = 0, .w = 20, .h = 3 };
    try view.paint(&emulator, &grid, rect);
    const text = try grid.rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "hi"));
    try std.testing.expectEqual(view.Cursor{ .col = 0, .row = 1 }, view.cursorCell(&emulator, rect).?);
}

test "terminalView: paints styles, graphemes and wide glyphs across a row span" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{ .cols = 132, .rows = 1, .host = .{ .context = undefined } });
    defer emulator.deinit();
    var grid = try ui.CellGrid.init(allocator, 132, 1);
    defer grid.deinit();
    emulator.feed("\x1b[1;3;4;7;38;2;1;2;3;48;2;4;5;6me\u{301}\x1b[m\x1b[128G界Z\x1b[?25l");
    const rect = ui.Rect{ .x = 0, .y = 0, .w = 132, .h = 1 };
    try view.paint(&emulator, &grid, rect);
    try std.testing.expectEqualStrings("e\u{301}", grid.graphemeAt(0, 0));
    try std.testing.expectEqual(ui.cell.Attr.bold | ui.cell.Attr.italic | ui.cell.Attr.underline, grid.attrs[0] & ui.cell.Attr.style_mask);
    try std.testing.expectEqual(@as(u32, 0x1040506), grid.fg[0]);
    try std.testing.expectEqual(@as(u32, 0x1010203), grid.bg[0]);
    try std.testing.expectEqual(@as(u32, '界'), grid.cluster[127]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[128]);
    try std.testing.expectEqual(@as(u32, 'Z'), grid.cluster[129]);
    try std.testing.expect(view.cursorCell(&emulator, rect) == null);
}

test "terminalView: synchronized output preserves the held snapshot" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{ .cols = 8, .rows = 1, .host = .{ .context = undefined } });
    defer emulator.deinit();
    var grid = try ui.CellGrid.init(allocator, 8, 1);
    defer grid.deinit();
    const rect = ui.Rect{ .x = 0, .y = 0, .w = 8, .h = 1 };
    emulator.feed("A\x1b[?2026h\rB");
    try view.paint(&emulator, &grid, rect);
    try std.testing.expectEqual(@as(u32, 'A'), grid.cluster[0]);
    try std.testing.expect(emulator.frame.held);
    emulator.feed("\x1b[?2026l");
    try view.paint(&emulator, &grid, rect);
    try std.testing.expectEqual(@as(u32, 'B'), grid.cluster[0]);
    try std.testing.expect(!emulator.frame.held);
}
