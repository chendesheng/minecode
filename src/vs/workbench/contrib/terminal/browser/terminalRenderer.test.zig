// Tests for the terminal view's render-state-to-cell conversion.
const std = @import("std");
const ui = @import("ui");
const emulator_mod = @import("./terminalEmulator.zig");
const view = @import("./terminalRenderer.zig");

/// Paint the terminal view through a test-owned window, the same path used by
/// the panel and terminal editor. The window keeps its document and frame
/// buffers alive across repaints.
pub fn paint(emulator: *emulator_mod.TerminalEmulator, window: *ui.Window, rect: ui.Rect) !void {
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try view.render(emulator, root, rect.x.snap(), rect.y.snap(), rect.w.snap(), rect.h.snap());
    try window.paintFrame();
}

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
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 3 });
    defer window.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 20, 3);
    try paint(&emulator, &window, rect);
    const text = try window.grid().rowText(allocator, 0);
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
    var window = try ui.Window.init(allocator, .{ .cols = 132, .rows = 1 });
    defer window.deinit();
    emulator.feed("\x1b[1;3;4;5;7;53;38;2;1;2;3;48;2;4;5;6me\u{301}\x1b[m\x1b[128G界Z\x1b[?25l");
    const rect = ui.Rect.fromFloats(0, 0, 132, 1);
    try paint(&emulator, &window, rect);
    const grid = window.grid();
    try std.testing.expectEqualStrings("e\u{301}", grid.graphemeAt(0, 0));
    try std.testing.expectEqual(ui.cell.Attr.bold | ui.cell.Attr.italic | ui.cell.Attr.underline | ui.cell.Attr.blink | ui.cell.Attr.overline, grid.attrs[0] & ui.cell.Attr.style_mask);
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
    var window = try ui.Window.init(allocator, .{ .cols = 8, .rows = 1 });
    defer window.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 8, 1);
    emulator.feed("A\x1b[?2026h\rB");
    try paint(&emulator, &window, rect);
    try std.testing.expectEqual(@as(u32, 'A'), window.grid().cluster[0]);
    try std.testing.expect(emulator.frame.held);
    emulator.feed("\x1b[?2026l");
    try paint(&emulator, &window, rect);
    try std.testing.expectEqual(@as(u32, 'B'), window.grid().cluster[0]);
    try std.testing.expect(!emulator.frame.held);
}

test "terminalView: repaint reconciles retained run nodes on the same parent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{ .cols = 20, .rows = 3, .host = .{ .context = undefined } });
    defer emulator.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    emulator.feed("hi\r\n");
    try view.render(&emulator, root, 0, 0, 20, 3);
    try window.paintFrame();
    const first_span = root.firstChild().?;
    const first_text = first_span.firstChild().?;
    var child_count: usize = 0;
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) child_count += 1;

    try view.render(&emulator, root, 0, 0, 20, 3);
    try window.paintFrame();
    var after_count: usize = 0;
    child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) after_count += 1;
    try std.testing.expectEqual(child_count, after_count);
    try std.testing.expectEqual(first_span, root.firstChild().?);
    try std.testing.expectEqual(first_text, first_span.firstChild().?);

    emulator.feed("\x1b[2J\x1b[Hnew");
    try view.render(&emulator, root, 0, 0, 20, 3);
    try window.paintFrame();
    const row = try window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.startsWith(u8, row, "new"));
    try std.testing.expect(std.mem.indexOf(u8, row, "hi") == null);
    try std.testing.expectEqual(first_span, root.firstChild().?);
}
