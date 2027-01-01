// Tests for the terminal view's render-state-to-cell conversion.
const std = @import("std");
const abi = @import("terminal-vt");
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

test "terminalView: the first sparse repaint clears all obsolete styled runs" {
    const allocator = std.testing.allocator;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{ .cols = 20, .rows = 2, .host = .{ .context = undefined } });
    defer emulator.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    // Scrolling a nested editor past its last line replaces many styled
    // runs with a line number and blank space on the same terminal surface.
    emulator.feed("\x1b[?1049h\x1b[90m18 \x1b[32mschedule:\x1b[m\r\n\x1b[90m19 \x1b[32minterval: \x1b[34mweekly\x1b[m");
    try view.render(&emulator, root, 0, 0, 20, 2);
    try window.paintFrame();
    const before = try window.grid().rowText(allocator, 1);
    defer allocator.free(before);
    try std.testing.expect(std.mem.startsWith(u8, before, "19 interval: weekly"));

    emulator.feed("\x1b[?2026h\x1b[H\x1b[2J19\x1b[?2026l");
    try view.render(&emulator, root, 0, 0, 20, 2);
    try window.paintFrame();
    const first = try window.grid().rowText(allocator, 0);
    defer allocator.free(first);
    const second = try window.grid().rowText(allocator, 1);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("19", std.mem.trimEnd(u8, first, " "));
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, second, " "));
}

fn appendKittyRawRgba(command: *std.ArrayList(u8), allocator: std.mem.Allocator, image_id: u32, width: usize, height: usize, pixels: []const u8, display: bool) !void {
    var encoded: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
    const size = std.base64.standard.Encoder.calcSize(pixels.len);
    if (size > encoded.len) return error.OutOfBounds;
    const text = std.base64.standard.Encoder.encode(encoded[0..size], pixels);
    var header: [64]u8 = undefined;
    const action: u8 = if (display) 'T' else 't';
    const control = try std.fmt.bufPrint(&header, "\x1b_Ga={c},f=32,s={d},v={d},i={d};", .{ action, width, height, image_id });
    try command.appendSlice(allocator, control);
    try command.appendSlice(allocator, text);
    try command.appendSlice(allocator, "\x1b\\");
}

test "terminalView: kitty placeholder runs use the window runtime image id" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(10, 10);

    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 10, .rows = 5, .host = .{ .context = undefined } });
    defer emulator.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5, .image_runtime = &runtime });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    // 2x2 RGBA image with a 2x2 virtual placement (10x10 pixel cells).
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255 };
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(allocator);
    try appendKittyRawRgba(&command, allocator, 1, 2, 2, &pixels, false);
    try command.appendSlice(allocator, "\x1b_Ga=p,U=1,i=1,p=1,c=2,r=2;\x1b\\");
    try command.appendSlice(allocator, "\x1b[38;5;1m\x1b[58;5;1m");
    try command.appendSlice(allocator, "\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}");
    emulator.feed(command.items);
    try emulator.update();

    try view.render(&emulator, root, 0, 0, 10, 5);
    try std.testing.expect(runtime.hasPending());
    try std.testing.expect(std.mem.indexOf(u8, runtime.pending.items, "\x1b_Ga=p,U=1") != null);
    try window.paintFrame();
    const grid = window.grid();
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[0]);
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[1]);
    try std.testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{0305}", grid.graphemeAt(0, 0));
    try std.testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{030D}", grid.graphemeAt(1, 0));

    // Deleting the terminal image also removes its runtime image and virtual
    // placement and stops overriding the placeholder cells.
    runtime.pending.clearRetainingCapacity();
    emulator.feed("\x1b_Ga=d,d=I,i=1\x1b\\");
    try view.render(&emulator, root, 0, 0, 10, 5);
    try std.testing.expect(std.mem.indexOf(u8, runtime.pending.items, "a=d,d=I,i=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.pending.items, "a=d,d=i,i=1") != null);
    try window.paintFrame();
    try std.testing.expect(window.grid().fg[0] != 0x1000001);
}

test "terminalView: fixed kitty placements get a generated placeholder grid" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(10, 10);

    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 10, .rows = 5, .host = .{ .context = undefined } });
    defer emulator.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5, .image_runtime = &runtime });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255 };
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(allocator);
    try command.appendSlice(allocator, "\x1b[2;3H");
    try appendKittyRawRgba(&command, allocator, 2, 2, 2, &pixels, true);
    emulator.feed(command.items);
    try emulator.update();

    try view.render(&emulator, root, 0, 0, 10, 5);
    try window.paintFrame();
    const grid = window.grid();
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[grid.index(2, 1)]);
    try std.testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{0305}", grid.graphemeAt(2, 1));
}

test "terminalView: kitty PNG image transmissions decode with the bundled decoder" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(10, 10);

    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 10, .rows = 5, .host = .{ .context = undefined } });
    defer emulator.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5, .image_runtime = &runtime });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    // 2x1 RGBA PNG: red, green.
    const png = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
        0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0xf4, 0x22, 0x7f, 0x8a, 0x00, 0x00, 0x00,
        0x0e, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
        0x1f, 0x04, 0x01, 0x10, 0xf8, 0x03, 0xfd, 0x4e, 0x95, 0xc1, 0x6f, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    };
    var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&encoded, &png);
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(allocator);
    try command.appendSlice(allocator, "\x1b_Ga=t,f=100,s=2,v=1,i=4;");
    try command.appendSlice(allocator, b64);
    try command.appendSlice(allocator, "\x1b\\\x1b_Ga=p,U=1,i=4,p=1,c=2,r=1,C=1,q=2;\x1b\\");
    try command.appendSlice(allocator, "\x1b[38;5;4m\x1b[58;5;1m");
    try command.appendSlice(allocator, "\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}");
    emulator.feed(command.items);
    try emulator.update();

    var pixels: abi.ImagePixels = undefined;
    var pixels_allocator = allocator;
    try abi.minecode_vt_image_rgba(emulator.handle, 4, &pixels_allocator, &pixels).check();
    defer allocator.free(pixels.ptr[0..pixels.len]);
    try std.testing.expectEqual(@as(u32, 2), pixels.width);
    try std.testing.expectEqual(@as(u32, 1), pixels.height);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 255, 0, 255, 0, 255 }, pixels.ptr[0..pixels.len]);

    try view.render(&emulator, root, 0, 0, 10, 5);
    try window.paintFrame();
    const grid = window.grid();
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[0]);
    try std.testing.expectEqual(@as(u32, 0x1000001), grid.fg[1]);
    try std.testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{0305}", grid.graphemeAt(0, 0));
}

test "terminalView: OSC 22 sets the view pointer and the UI pointer style" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 10, .rows = 5, .host = .{ .context = undefined } });
    defer emulator.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    emulator.feed("\x1b]22;pointer\x1b\\");
    try std.testing.expectEqual(abi.MouseShape.pointer, emulator.mouseShape());
    try std.testing.expectEqual(ui.Pointer.pointer, view.pointerFor(&emulator));
    try view.render(&emulator, root, 0, 0, 10, 5);
    try window.paintFrame();
    try std.testing.expectEqual(@as(?ui.Pointer, .pointer), root.style().pointer);

    emulator.feed("\x1b]22;context-menu\x1b\\");
    try std.testing.expectEqual(ui.Pointer.default, view.pointerFor(&emulator));
    emulator.feed("\x1b]22;col-resize\x1b\\");
    try std.testing.expectEqual(ui.Pointer.ew_resize, view.pointerFor(&emulator));
    emulator.feed("\x1b]22;row-resize\x1b\\");
    try std.testing.expectEqual(ui.Pointer.ns_resize, view.pointerFor(&emulator));
    emulator.feed("\x1b]22;all-scroll\x1b\\");
    try std.testing.expectEqual(ui.Pointer.move, view.pointerFor(&emulator));
    emulator.feed("\x1b]22;grabbing\x1b\\");
    try std.testing.expectEqual(ui.Pointer.grabbing, view.pointerFor(&emulator));

    // The UI pointer under a terminal cell follows the application shape.
    try view.render(&emulator, root, 0, 0, 10, 5);
    try window.paintFrame();
    try std.testing.expectEqual(@as(?ui.Pointer, .grabbing), try window.pointerAt(0, 0));

    // Resetting OSC 22 restores the default text cursor.
    emulator.feed("\x1b]22;text\x1b\\");
    try std.testing.expectEqual(ui.Pointer.text, view.pointerFor(&emulator));
}

test "terminalView: enableImages null inherits the host capability and false disables images" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(10, 10);

    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 10, .rows = 5, .host = .{ .context = undefined } });
    defer emulator.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 5, .image_runtime = &runtime });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255 };
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(allocator);
    try appendKittyRawRgba(&command, allocator, 1, 2, 2, &pixels, false);
    try command.appendSlice(allocator, "\x1b_Ga=p,U=1,i=1,p=1,c=2,r=2;\x1b\\");
    try command.appendSlice(allocator, "\x1b[38;5;1m\x1b[58;5;1m");
    try command.appendSlice(allocator, "\u{10EEEE}\u{0305}\u{0305}\u{10EEEE}\u{0305}\u{030D}");
    emulator.feed(command.items);

    emulator.enable_images = false;
    try view.render(&emulator, root, 0, 0, 10, 5);
    try std.testing.expect(!runtime.hasPending());
    try window.paintFrame();
    try std.testing.expect(window.grid().fg[0] != 0x1000001);

    emulator.enable_images = null;
    try view.render(&emulator, root, 0, 0, 10, 5);
    try std.testing.expect(runtime.hasPending());
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 0x1000001), window.grid().fg[0]);

    emulator.enable_images = true;
    try view.render(&emulator, root, 0, 0, 10, 5);
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 0x1000001), window.grid().fg[0]);
}

test "terminalView: README screenshots fit the embedded terminal image store" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // The editor screenshot is 2728x1626: ~17.7MB as RGBA, which exceeded
    // libghostty's 10MB default image-storage limit and was rejected ENOMEM.
    const source = try std.Io.Dir.cwd().readFileAlloc(io, "docs/images/editor.webp", allocator, .unlimited);
    defer allocator.free(source);
    var decoded = try ui.image_decode.decode(allocator, source);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2728), decoded.width);
    try std.testing.expectEqual(@as(usize, 1626), decoded.height);

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    runtime.setProtocol(.unicode_placeholders);
    runtime.setCellSize(18, 44);
    const id = runtime.allocId();
    try runtime.transmitPng(id, decoded.payload.bytes());

    var emulator: emulator_mod.TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{ .cols = 200, .rows = 50, .host = .{ .context = undefined } });
    defer emulator.deinit();
    try emulator.setCellSize(18, 44);
    emulator.feed(runtime.pending.items);
    try emulator.update();

    var pixels: abi.ImagePixels = undefined;
    var pixels_allocator = allocator;
    try abi.minecode_vt_image_rgba(emulator.handle, id, &pixels_allocator, &pixels).check();
    defer allocator.free(pixels.ptr[0..pixels.len]);
    try std.testing.expectEqual(@as(u32, 2728), pixels.width);
    try std.testing.expectEqual(@as(u32, 1626), pixels.height);
}
