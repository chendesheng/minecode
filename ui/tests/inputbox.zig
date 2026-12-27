const std = @import("std");
const ui = @import("ui");
const cell = ui.cell;
const style_mod = ui.style;
const Allocator = std.mem.Allocator;
const Color = style_mod.Color;
const event_mod = ui.event;
const Key = event_mod.Key;
const KeyEvent = event_mod.KeyEvent;
const Modifiers = event_mod.Modifiers;
const MouseEvent = event_mod.MouseEvent;
const InputBox = ui.inputbox.InputBox;

const Surface = ui.Window;

fn keyEvent(key: Key, mods: Modifiers) KeyEvent {
    return .{ .key = key, .mods = mods };
}

fn renderRow(surface: *Surface, input: *InputBox, allocator: Allocator, width: usize) ![]u8 {
    const root = try input.build(surface.document(), width);
    surface.document().setRoot(root);
    if (input.focused) _ = root.focus();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});
    return surface.grid().rowText(allocator, 0);
}

fn expectRow(
    surface: *Surface,
    input: *InputBox,
    allocator: Allocator,
    width: usize,
    expected: []const u8,
) !void {
    const row = try renderRow(surface, input, allocator, width);
    defer allocator.free(row);
    try std.testing.expectEqualStrings(expected, row);
}

fn testWideWidth(cp: u21) u2 {
    return if (cp == '何') 2 else 1;
}

test "InputBox: typing, deleting and moving the caret" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;

    var changes: usize = 0;
    const Hooks = struct {
        fn onChange(context: ?*anyopaque, value: []const u8) void {
            _ = value;
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    input.callback_context = &changes;
    input.on_change = Hooks.onChange;

    var event = KeyEvent{ .key = .{ .text = "abc" } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());
    try std.testing.expectEqual(@as(usize, 3), input.cursor);
    try std.testing.expectEqual(@as(usize, 1), changes);

    event = .{ .key = .backspace };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ab", input.getValue());
    try std.testing.expectEqual(@as(usize, 2), input.cursor);

    event = .{ .key = .home };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 0), input.cursor);

    event = .{ .key = .delete };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("b", input.getValue());

    event = .{ .key = .{ .char = 'x' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("xb", input.getValue());
    try std.testing.expectEqual(@as(usize, 4), changes);

    // Up/down and Tab are left for the widget that hosts the box.
    event = .{ .key = .up };
    try std.testing.expect(!input.handleKey(&event));
    event = .{ .key = .tab };
    try std.testing.expect(!input.handleKey(&event));
}

test "InputBox: selection-aware insertion and deletion" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hello");

    input.select(.{ .start = 4, .end = 1 });
    const selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 1), selection.start);
    try std.testing.expectEqual(@as(usize, 4), selection.end);

    var event = KeyEvent{ .key = .{ .char = 'X' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("hXo", input.getValue());
    try std.testing.expectEqual(@as(usize, 2), input.cursor);
    try std.testing.expectEqual(@as(usize, 2), input.anchor);

    event = .{ .key = .backspace };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ho", input.getValue());

    input.select(.{ .start = 0, .end = 1 });
    event = .{ .key = .delete };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("o", input.getValue());
    try std.testing.expectEqual(@as(usize, 0), input.cursor);
}

test "InputBox: shift navigation and select all" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abc");
    try std.testing.expect(input.isSelectionAtEnd());

    var event = keyEvent(.left, .{ .shift = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 2), input.cursor);
    var selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 2), selection.start);
    try std.testing.expectEqual(@as(usize, 3), selection.end);
    try std.testing.expect(!input.isSelectionAtEnd());

    // A plain arrow collapses the selection to its start.
    event = keyEvent(.left, .{});
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 2), input.cursor);
    try std.testing.expectEqual(@as(usize, 2), input.anchor);

    event = keyEvent(.home, .{ .shift = true });
    try std.testing.expect(input.handleKey(&event));
    selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 2), selection.end);

    event = keyEvent(.{ .char = 'a' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 0), input.anchor);
    try std.testing.expectEqual(@as(usize, 3), input.cursor);
    // Select-all is a range, not a collapsed selection at the end.
    try std.testing.expect(!input.isSelectionAtEnd());
    selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 3), selection.end);
}

test "InputBox: word navigation and deletion" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("alpha beta gamma");

    var event = keyEvent(.left, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 11), input.cursor);

    event = keyEvent(.left, .{ .ctrl = true, .shift = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 11), input.anchor);
    try std.testing.expectEqual(@as(usize, 6), input.cursor);

    event = keyEvent(.backspace, .{});
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("alpha gamma", input.getValue());
    try std.testing.expectEqual(@as(usize, 6), input.cursor);

    event = keyEvent(.backspace, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("gamma", input.getValue());
    try std.testing.expectEqual(@as(usize, 0), input.cursor);

    // Alt-left is another common terminal word chord.
    try input.setValue("a何b");
    event = keyEvent(.left, .{ .alt = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 0), input.cursor);
    event = keyEvent(.right, .{ .alt = true, .shift = true });
    try std.testing.expect(input.handleKey(&event));
    const selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 5), selection.end);
}

test "InputBox: selection paints the selected run and hides the caret" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hello");
    input.select(.{ .start = 1, .end = 4 });

    const row = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("hello", row);

    const grid = surface.grid();
    try std.testing.expect(grid.text_cursor == null);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(0, 0)] & cell.Attr.inverse);
    try std.testing.expect(grid.attrs[grid.index(1, 0)] & cell.Attr.inverse != 0);
    try std.testing.expect(grid.attrs[grid.index(2, 0)] & cell.Attr.inverse != 0);
    try std.testing.expect(grid.attrs[grid.index(3, 0)] & cell.Attr.inverse != 0);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(4, 0)] & cell.Attr.inverse);

    // A configured background replaces reverse video.
    const selected_bg = Color{ .r = 20, .g = 40, .b = 80 };
    input.selection_background = selected_bg;
    input.selection_foreground = Color{ .r = 240, .g = 240, .b = 240 };
    const painted = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(painted);
    const painted_grid = surface.grid();
    try std.testing.expectEqual(
        cell.packColor(selected_bg),
        painted_grid.bg[painted_grid.index(1, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), painted_grid.attrs[painted_grid.index(1, 0)] & cell.Attr.inverse);
}

test "InputBox: selection covers both cells of a wide character" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 10,
        .rows = 1,
        .measure_width = testWideWidth,
    });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("a何b");
    input.select(.{ .start = 1, .end = 4 });

    const row = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("a何b", row);

    const grid = surface.grid();
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(0, 0)] & cell.Attr.inverse);
    try std.testing.expect(grid.attrs[grid.index(1, 0)] & cell.Attr.inverse != 0);
    try std.testing.expect(grid.attrs[grid.index(2, 0)] & cell.Attr.inverse != 0);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(3, 0)] & cell.Attr.inverse);
}

test "InputBox: the caret is a bar at the insertion point" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hi");

    try expectRow(&surface, &input, allocator, 10, "hi");
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 0, .col = 2 }, surface.grid().text_cursor.?);
    var left = keyEvent(.left, .{});
    try std.testing.expect(input.handleKey(&left));
    try input.render(10);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});
    // Moving the caret alone emits only terminal cursor commands.
    try std.testing.expectEqualStrings("\x1b[1;2H\x1b[5 q\x1b[?25h", out.written());
    try std.testing.expectEqualStrings("hi", input.getValue());

    // The input text keeps the browser's I-beam cursor.
    try std.testing.expectEqual(style_mod.Pointer.text, (try surface.pointerAt(0, 0)).?);
}

test "Window: registered cursor providers override, suppress and fall back around DOM inputs" {
    const allocator = std.testing.allocator;
    var window = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer window.deinit();
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hi");
    try expectRow(&window, &input, allocator, 10, "hi");

    const NativeView = struct {
        result: Surface.CursorResult = .{ .caret = .{ .row = 0, .col = 2, .shape = .block, .blinking = false } },
        fn resolve(context: *anyopaque) Surface.CursorResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.result;
        }
    };
    var override_view = NativeView{};
    var fallback_view = NativeView{ .result = .{ .caret = .{ .row = 0, .col = 5, .shape = .underline, .blinking = false } } };
    const override_reg = try window.addCursorProvider(.{
        .context = &override_view,
        .resolve = NativeView.resolve,
        .priority = 100,
    });
    const fallback_reg = try window.addCursorProvider(.{
        .context = &fallback_view,
        .resolve = NativeView.resolve,
        .priority = -100,
    });
    defer window.removeCursorProvider(fallback_reg);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // High-priority provider overrides the focused DOM input once per change.
    try window.render(&out.writer, .{});
    try std.testing.expectEqualStrings("\x1b[1;3H\x1b[2 q\x1b[?25h", out.written());
    try std.testing.expectEqual(ui.screen.CursorShape.bar, window.textCursor().?.shape);
    out.clearRetainingCapacity();
    try window.render(&out.writer, .{});
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    // High-priority suppression hides the hardware caret even while DOM input is focused.
    override_view.result = .suppress;
    try window.render(&out.writer, .{});
    try std.testing.expectEqualStrings("\x1b[?25l", out.written());

    // Passing lets the focused DOM input win over lower-priority fallbacks.
    out.clearRetainingCapacity();
    override_view.result = .pass;
    try window.render(&out.writer, .{});
    try std.testing.expectEqualStrings("\x1b[1;3H\x1b[5 q\x1b[?25h", out.written());

    // Removing the override and blurring the DOM input lets the fallback provider win.
    window.removeCursorProvider(override_reg);
    input.focused = false;
    try expectRow(&window, &input, allocator, 10, "hi");
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 0, .col = 5, .shape = .underline, .blinking = false }, window.resolveCursor().?);
}

test "Window clips a focused multiline caret to its ancestors" {
    var window = try Surface.init(std.testing.allocator, .{ .cols = 12, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const clip = try doc.createElement(.div);
    try clip.setStyle(.{ .position = .absolute, .left = .{ .cells = 2 }, .top = .{ .cells = 1 }, .width = .{ .cells = 8 }, .height = .{ .cells = 3 }, .overflow = .hidden });
    _ = try root.appendChild(clip);
    const node = try doc.createElement(.div);
    _ = try clip.appendChild(node);
    try node.setStyle(.{ .width = .{ .cells = 8 }, .height = .{ .cells = 5 } });
    node.setFocusable(true);
    try std.testing.expect(node.focus());
    doc.text_cursor = .{ .owner = node, .column = 4, .row = 2, .shape = .block, .blinking = false };
    try window.paintFrame();
    try std.testing.expectEqual(ui.screen.TextCursor{ .col = 6, .row = 3, .shape = .block, .blinking = false }, window.textCursor().?);
    doc.text_cursor.?.row = 3;
    try window.paintFrame();
    try std.testing.expect(window.textCursor() == null);
    doc.text_cursor.?.row = 2;
    node.blur();
    try window.paintFrame();
    try std.testing.expect(window.textCursor() == null);
    try std.testing.expect(node.focus());
    try window.paintFrame();
    try std.testing.expectEqual(@as(usize, 3), window.textCursor().?.row);
}

test "InputBox: the native bar shares the first cell of a wide character" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 10,
        .rows = 1,
        .measure_width = testWideWidth,
    });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("a何b");
    input.select(.{ .start = 1, .end = 1 });

    try expectRow(&surface, &input, allocator, 10, "a何b");
    try std.testing.expectEqual(@as(usize, 1), surface.grid().text_cursor.?.col);
}

test "InputBox: combining marks stay with the character before the bar" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("e\u{0301}X");
    input.select(.{ .start = 1, .end = 1 });

    try expectRow(&surface, &input, allocator, 10, "e\u{0301}X");
    try std.testing.expectEqual(@as(usize, 1), surface.grid().text_cursor.?.col);

    try input.setValue("\u{0301}X");
    input.select(.{ .start = 0, .end = 0 });
    const leading = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(leading);
    try std.testing.expectEqual(@as(usize, 0), surface.grid().text_cursor.?.col);
}

test "InputBox: framed style draws a border and insets the text" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 12, .rows = 3 });
    defer surface.deinit();

    const unfocused_background = Color{ .r = 24, .g = 24, .b = 32 };
    const focused_background = Color{ .r = 30, .g = 30, .b = 42 };
    const unfocused_border = Color{ .r = 70, .g = 70, .b = 90 };
    const focused_border = Color{ .r = 120, .g = 160, .b = 245 };

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.borderless = false;
    input.focused = true;
    input.background = unfocused_background;
    input.focus_background = focused_background;
    input.border_color = unfocused_border;
    input.focus_border_color = focused_border;
    try input.setValue("hi");

    const root = try input.build(surface.document(), 12);
    surface.document().setRoot(root);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expect(surface.document().focus(root));
    try surface.render(&out.writer, .{});

    // `width` is the outer width: border, padding and eight content cells.
    try std.testing.expectEqual(@as(f64, 12), root.boundingRect().floatW());
    try std.testing.expectEqual(@as(f64, 3), root.boundingRect().floatH());
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, '┌'), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, '┐'), grid.cluster[grid.index(11, 0)]);
    try std.testing.expectEqual(@as(u32, '└'), grid.cluster[grid.index(0, 2)]);
    try std.testing.expectEqual(@as(u32, '┘'), grid.cluster[grid.index(11, 2)]);
    // The text starts after the border and the one-cell padding.
    try std.testing.expectEqual(@as(u32, 'h'), grid.cluster[grid.index(2, 1)]);
    try std.testing.expectEqual(@as(u32, 'i'), grid.cluster[grid.index(3, 1)]);
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 1, .col = 4 }, grid.text_cursor.?);
    // Focus paints the border color and the focused background.
    try std.testing.expectEqual(cell.packColor(focused_border), grid.fg[grid.index(5, 0)]);
    try std.testing.expectEqual(cell.packColor(focused_background), grid.bg[grid.index(2, 1)]);

    // Blurring repaints the chrome without a rebuild.
    surface.document().blur();
    try surface.render(&out.writer, .{});
    const blurred = surface.grid();
    try std.testing.expect(blurred.text_cursor == null);
    try std.testing.expectEqual(cell.packColor(unfocused_border), blurred.fg[blurred.index(5, 0)]);
    try std.testing.expectEqual(cell.packColor(unfocused_background), blurred.bg[blurred.index(2, 1)]);
}

test "InputBox: dense style stays one row with a focus background" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 6, .rows = 1 });
    defer surface.deinit();

    const background = Color{ .r = 24, .g = 24, .b = 32 };
    const focus_background = Color{ .r = 46, .g = 52, .b = 76 };

    var input = InputBox.init(allocator);
    defer input.deinit();
    // The borderless one-row field is the default; the focus background is
    // its focus cue.
    try std.testing.expect(input.borderless);
    input.focused = true;
    input.background = background;
    input.focus_background = focus_background;
    input.border_color = Color{ .r = 70, .g = 70, .b = 90 };
    try input.setValue("hi");

    const root = try input.build(surface.document(), 6);
    surface.document().setRoot(root);
    try std.testing.expect(root.focus());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    try std.testing.expectEqual(@as(f64, 1), root.boundingRect().floatH());
    const grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'h'), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, 'i'), grid.cluster[grid.index(1, 0)]);
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 0, .col = 2 }, grid.text_cursor.?);
    try std.testing.expectEqual(cell.packColor(focus_background), grid.bg[grid.index(0, 0)]);
}

test "InputBox: framed mouse hit testing accounts for the inset" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 12, .rows = 3 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.borderless = false;
    input.focused = true;
    try input.setValue("abcd");

    const root = try input.build(surface.document(), 12);
    surface.document().setRoot(root);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    // Text cells are 2..5; clicking 'c' places the caret before it.
    var click = MouseEvent{ .kind = .down, .x = 4, .y = 1, .button = .left };
    try std.testing.expect(input.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 2), input.cursor);

    // The left border/padding still maps to the start of the value.
    click.x = 0;
    _ = input.handleMouse(&click);
    try std.testing.expectEqual(@as(usize, 0), input.cursor);
}

test "InputBox: the focused placeholder stays in its original column" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 16, .rows = 1 });
    defer surface.deinit();

    const placeholder_color = Color{ .r = 140, .g = 140, .b = 160 };

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.placeholder = "Search files";
    input.placeholder_color = placeholder_color;
    input.placeholder_when_focused = true;
    input.focused = true;

    try expectRow(&surface, &input, allocator, 16, "Search files");
    const grid = surface.grid();
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 0, .col = 0 }, grid.text_cursor.?);
    try std.testing.expectEqual(cell.packColor(placeholder_color), grid.fg[grid.index(1, 0)]);
    try std.testing.expect(grid.attrs[grid.index(1, 0)] & cell.Attr.dim != 0);
}

test "InputBox: fills a flex holder in normal flow without clipping its first cell" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 20, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .relative,
        .display = .flex,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
        .padding = .{ .left = 1 },
        .overflow = .hidden,
    });
    const holder = try doc.createElement(.div);
    try holder.setStyle(.{
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try row.appendChild(holder);
    doc.setRoot(row);

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    input.placeholder = "Search Extensions";
    input.placeholder_when_focused = true;
    const root = try input.build(doc, 17);
    _ = try holder.appendChild(root);
    try surface.paintFrame();

    const row_text = try surface.grid().rowText(allocator, 0);
    defer allocator.free(row_text);
    try std.testing.expectEqualStrings("Search Extensions", row_text);
}

test "InputBox: the native bar shares the first placeholder cell" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 10,
        .rows = 1,
        .measure_width = testWideWidth,
    });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.placeholder = "何ok";
    input.placeholder_when_focused = true;
    input.focused = true;

    try expectRow(&surface, &input, allocator, 10, "何ok");
    try std.testing.expectEqual(@as(usize, 0), surface.grid().text_cursor.?.col);
}

test "InputBox: placeholder shows while empty and unfocused" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 12, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.placeholder = "Find";

    const row = try renderRow(&surface, &input, allocator, 12);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("Find", row);

    // The empty row still has a hardware cursor.
    input.focused = true;
    try expectRow(&surface, &input, allocator, 12, "");
    try std.testing.expectEqual(@as(usize, 0), surface.grid().text_cursor.?.col);
}

test "InputBox: a long value scrolls to keep the caret visible" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 5, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abcdefghij");

    try expectRow(&surface, &input, allocator, 5, "ghij");
    try std.testing.expectEqual(@as(usize, 4), surface.grid().text_cursor.?.col);
}

test "InputBox: caret-follow scrolls past a wide character when needed" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 2, .rows = 1, .measure_width = testWideWidth });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("何");

    // The bar after the wide character does not fit beside it, so the
    // window starts after the character.
    try expectRow(&surface, &input, allocator, 2, "");
    try std.testing.expectEqual(@as(usize, 0), surface.grid().text_cursor.?.col);
}

test "InputBox: horizontal scrolling and wheel input" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 5, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abcdefghij");

    try expectRow(&surface, &input, allocator, 5, "ghij");
    try std.testing.expectEqual(@as(usize, 4), surface.grid().text_cursor.?.col);

    // Manual scrolling keeps the window where the host put it.
    try std.testing.expect(input.scrollBy(surface.document(), -3));
    try expectRow(&surface, &input, allocator, 5, "defgh");

    // A horizontal wheel moves it back to the caret end.
    var wheel = MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_x = 3 };
    try std.testing.expect(input.handleMouse(&wheel));
    try expectRow(&surface, &input, allocator, 5, "ghij");
    try std.testing.expectEqual(@as(usize, 4), surface.grid().text_cursor.?.col);

    // Clamping at both ends.
    try std.testing.expect(input.scrollBy(surface.document(), -100));
    try std.testing.expect(!input.scrollBy(surface.document(), -1));
    try std.testing.expect(input.scrollBy(surface.document(), 100));
    try std.testing.expect(!input.scrollBy(surface.document(), 1));

    // Typing re-arms caret following.
    try std.testing.expect(input.scrollBy(surface.document(), -3));
    var event = KeyEvent{ .key = .{ .char = 'X' } };
    try std.testing.expect(input.handleKey(&event));
    try expectRow(&surface, &input, allocator, 5, "hijX");
}

test "InputBox: clicking maps a cell to the byte caret" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{
        .cols = 10,
        .rows = 1,
        .measure_width = testWideWidth,
    });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("a何b");
    input.select(.{ .start = 1, .end = 1 });
    try expectRow(&surface, &input, allocator, 10, "a何b");

    // Mouse coordinates map directly to the text cells.
    var click = MouseEvent{ .kind = .down, .x = 3, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 4), input.cursor);

    // The right half of the wide character snaps to the boundary after it.
    click.x = 2;
    _ = input.handleMouse(&click);
    try std.testing.expectEqual(@as(usize, 4), input.cursor);

    // The left half puts the caret before it.
    click.x = 1;
    try std.testing.expect(input.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 1), input.cursor);

    click.x = 0;
    _ = input.handleMouse(&click);
    try std.testing.expectEqual(@as(usize, 0), input.cursor);

    // Held-button motion moves the caret too.
    var drag = MouseEvent{ .kind = .move, .x = 5, .y = 0, .button = .left };
    _ = input.handleMouse(&drag);
    try std.testing.expectEqual(@as(usize, 5), input.cursor);

    // Another button is not a text caret gesture.
    var right = MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .right };
    try std.testing.expect(!input.handleMouse(&right));
    try std.testing.expectEqual(@as(usize, 5), input.cursor);
}

test "InputBox: dragging selects and extends the selection" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abcd");
    const initial = try renderRow(&surface, &input, allocator, 10);
    allocator.free(initial);

    var down = MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&down));
    try std.testing.expectEqual(@as(usize, 1), input.cursor);
    try std.testing.expectEqual(@as(usize, 1), input.anchor);

    var drag = MouseEvent{ .kind = .move, .x = 3, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&drag));
    try std.testing.expectEqual(@as(usize, 1), input.anchor);
    try std.testing.expectEqual(@as(usize, 3), input.cursor);
    const selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 1), selection.start);
    try std.testing.expectEqual(@as(usize, 3), selection.end);

    // Shift-click moves the focus end and keeps the anchor.
    var shift = MouseEvent{
        .kind = .down,
        .x = 0,
        .y = 0,
        .button = .left,
        .mods = .{ .shift = true },
    };
    try std.testing.expect(input.handleMouse(&shift));
    try std.testing.expectEqual(@as(usize, 1), input.anchor);
    try std.testing.expectEqual(@as(usize, 0), input.cursor);
}

test "InputBox: dragging past the edge autoscrolls" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 3, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abcdef");
    input.select(.{ .start = 0, .end = 0 });

    try expectRow(&surface, &input, allocator, 3, "abc");

    var down = MouseEvent{ .kind = .down, .x = 0, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&down));
    var drag = MouseEvent{ .kind = .move, .x = 5, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&drag));
    try std.testing.expect(input.view_start > 0);
    try std.testing.expectEqual(@as(usize, 0), input.anchor);
    try std.testing.expect(input.cursor > 0);

    // The left edge autoscrolls when the pointer leaves the box. Put the
    // input inside a wrapper so the pointer can be left of its rect.
    const doc = surface.document();
    const wrapper = try doc.createElement(.div);
    try wrapper.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    input.view_start = 3;
    input.follow_caret = false;
    input.anchor = 3;
    input.cursor = 3;
    const root = try input.build(doc, 3);
    _ = try wrapper.appendChild(root);
    doc.setRoot(wrapper);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    var left = MouseEvent{ .kind = .move, .x = 0, .y = 0, .button = .left };
    try std.testing.expect(input.handleMouse(&left));
    try std.testing.expectEqual(@as(usize, 2), input.view_start);
    try std.testing.expectEqual(@as(usize, 2), input.cursor);
}

test "InputBox: clipboard hooks copy, cut and paste" {
    const allocator = std.testing.allocator;
    const Clipboard = struct {
        const Self = @This();

        copied: [32]u8 = undefined,
        copied_len: usize = 0,
        paste_text: []const u8 = "",

        fn copy(context: ?*anyopaque, text: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const length = @min(text.len, self.copied.len);
            @memcpy(self.copied[0..length], text[0..length]);
            self.copied_len = length;
        }

        fn paste(context: ?*anyopaque) ?[]const u8 {
            const self: *Self = @ptrCast(@alignCast(context.?));
            return self.paste_text;
        }
    };

    var clipboard = Clipboard{};
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    input.callback_context = &clipboard;
    input.on_copy = Clipboard.copy;
    input.on_paste = Clipboard.paste;
    try input.setValue("hello");
    input.select(.{ .start = 1, .end = 4 });

    var event = keyEvent(.{ .char = 'c' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ell", clipboard.copied[0..clipboard.copied_len]);
    try std.testing.expectEqualStrings("hello", input.getValue());

    event = keyEvent(.{ .char = 'x' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ho", input.getValue());
    try std.testing.expectEqual(@as(usize, 1), input.cursor);

    clipboard.paste_text = "YZ";
    event = keyEvent(.{ .char = 'v' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("hYZo", input.getValue());
    try std.testing.expectEqual(@as(usize, 3), input.cursor);

    // Pasted control characters are filtered.
    clipboard.paste_text = "a\nb";
    event = keyEvent(.{ .char = 'v' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("hYZabo", input.getValue());
}

test "InputBox: clipboard chords without hooks are safe no-ops" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abc");
    input.select(.{ .start = 0, .end = 2 });

    var event = keyEvent(.{ .char = 'x' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());

    event = keyEvent(.{ .char = 'v' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());
}

test "InputBox: undo and redo" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;

    var event = KeyEvent{ .key = .{ .char = 'a' } };
    try std.testing.expect(input.handleKey(&event));
    event = .{ .key = .{ .char = 'b' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ab", input.getValue());

    // Consecutive typing is one undo group.
    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("", input.getValue());

    event = keyEvent(.{ .char = 'y' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ab", input.getValue());

    // A new edit clears the redo stack.
    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    event = .{ .key = .{ .char = 'c' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("c", input.getValue());
    event = keyEvent(.{ .char = 'y' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("c", input.getValue());

    // A caret move separates typing groups.
    try input.setValue("");
    event = .{ .key = .{ .char = 'a' } };
    try std.testing.expect(input.handleKey(&event));
    event = .{ .key = .{ .char = 'b' } };
    try std.testing.expect(input.handleKey(&event));
    event = .{ .key = .left };
    try std.testing.expect(input.handleKey(&event));
    event = .{ .key = .{ .char = 'X' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("aXb", input.getValue());

    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ab", input.getValue());
    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("", input.getValue());

    // Undo restores the selection that was replaced.
    try input.setValue("abc");
    input.select(.{ .start = 1, .end = 2 });
    event = .{ .key = .backspace };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("ac", input.getValue());
    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());
    const selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 1), selection.start);
    try std.testing.expectEqual(@as(usize, 2), selection.end);

    // setValue resets the history.
    try input.setValue("z");
    event = keyEvent(.{ .char = 'z' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("z", input.getValue());
}

test "InputBox: setValue sanitizes and is idempotent" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;

    var changes: usize = 0;
    const Hooks = struct {
        fn onChange(context: ?*anyopaque, value: []const u8) void {
            _ = value;
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    input.callback_context = &changes;
    input.on_change = Hooks.onChange;

    try input.setValue("a\nb\tc\x7f");
    try std.testing.expectEqualStrings("abc", input.getValue());
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(@as(usize, 3), input.cursor);

    // Setting the same sanitized value leaves the caret and callback alone.
    var event = KeyEvent{ .key = .home };
    try std.testing.expect(input.handleKey(&event));
    try input.setValue("abc");
    try std.testing.expectEqual(@as(usize, 0), input.cursor);
    try std.testing.expectEqual(@as(usize, 1), changes);
}

test "InputBox: insertAtCursor replaces the selection" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hello");
    input.select(.{ .start = 1, .end = 3 });

    try input.insertAtCursor("XY");
    try std.testing.expectEqualStrings("hXYlo", input.getValue());
    try std.testing.expectEqual(@as(usize, 3), input.cursor);
    try std.testing.expectEqual(@as(usize, 3), input.anchor);

    // Control-only text is a no-op.
    try input.insertAtCursor("\n\t");
    try std.testing.expectEqualStrings("hXYlo", input.getValue());
}

test "InputBox: disabled boxes reject keys and paint dim" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 6, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("hi");
    input.disable();
    try std.testing.expect(!input.focused);

    // Even if the host leaves the flag set, a disabled box ignores keys.
    input.focused = true;
    var event = KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(!input.handleKey(&event));
    try std.testing.expectEqualStrings("hi", input.getValue());

    const row = try renderRow(&surface, &input, allocator, 6);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("hi", row);
    const grid = surface.grid();
    try std.testing.expect(grid.attrs[grid.index(0, 0)] & cell.Attr.dim != 0);

    input.enable();
    input.focused = true;
    event = .{ .key = .{ .char = 'x' } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("hix", input.getValue());
}

test "InputBox: paste filters control characters and enter/escape callbacks run" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;

    var changes: usize = 0;
    var enters: usize = 0;
    var escapes: usize = 0;
    const Hooks = struct {
        fn onChange(context: ?*anyopaque, value: []const u8) void {
            _ = value;
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
        fn onEnter(context: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    input.callback_context = &changes;
    input.on_change = Hooks.onChange;

    var event = KeyEvent{ .key = .{ .text = "a\nb\tc" } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());
    try std.testing.expectEqual(@as(usize, 1), changes);

    event = .{ .key = .{ .text = "\x01\x02" } };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());
    try std.testing.expectEqual(@as(usize, 1), changes);

    input.callback_context = &enters;
    input.on_enter = Hooks.onEnter;
    event = .{ .key = .enter };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 1), enters);

    input.callback_context = &escapes;
    input.on_escape = Hooks.onEnter;
    event = .{ .key = .escape };
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqual(@as(usize, 1), escapes);
}

test "InputBox: unclaimed modified Enter reaches the window without submitting" {
    const Hooks = struct {
        submits: usize = 0,
        shortcuts: usize = 0,

        fn accepts(mods: Modifiers) bool {
            return !mods.alt;
        }
        fn submit(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.submits += 1;
        }
        fn key(ctx: ?*anyopaque, event: *KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.key == .enter and event.mods.alt and !event.default_prevented) self.shortcuts += 1;
        }
    };
    var hooks = Hooks{};
    var window = try Surface.init(std.testing.allocator, .{ .cols = 12, .rows = 1 });
    defer window.deinit();
    var input = InputBox.init(std.testing.allocator);
    defer input.deinit();
    input.callback_context = &hooks;
    input.accepts_enter = Hooks.accepts;
    input.on_enter = Hooks.submit;
    const node = try input.build(window.document(), 12);
    window.document().setRoot(node);
    try window.addEventListener(.{ .context = &hooks, .key_down = Hooks.key });
    try std.testing.expect(node.focus());
    _ = window.document().dispatchKey(.enter, .{ .alt = true });
    try std.testing.expectEqual(1, hooks.shortcuts);
    try std.testing.expectEqual(0, hooks.submits);
    _ = window.document().dispatchKey(.enter, .{});
    try std.testing.expectEqual(1, hooks.submits);
    input.accepts_enter = null;
    _ = window.document().dispatchKey(.enter, .{ .alt = true });
    try std.testing.expectEqual(2, hooks.submits);
    try std.testing.expectEqual(1, hooks.shortcuts);
}

test "InputBox: document dispatch reaches the built listeners" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abc");

    const root = try input.build(surface.document(), 10);
    surface.document().setRoot(root);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});

    // Keys go to the active element or the root fallback.
    _ = surface.document().dispatchKey(.{ .char = 'a' }, .{ .ctrl = true });
    const selection = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selection.start);
    try std.testing.expectEqual(@as(usize, 3), selection.end);

    // The wheel listener consumes a horizontal wheel.
    var wheel = MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_x = 1 };
    surface.document().dispatchMouse(root, &wheel);
    try std.testing.expect(wheel.default_prevented);
    try std.testing.expect(input.view_start > 0);

    _ = surface.document().dispatchKey(.backspace, .{});
    try std.testing.expectEqualStrings("", input.getValue());
}

test "InputBox: unknown ctrl/alt chords are consumed without editing" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abc");

    var event = keyEvent(.{ .char = 'q' }, .{ .ctrl = true });
    try std.testing.expect(input.handleKey(&event));
    event = keyEvent(.{ .char = 'q' }, .{ .alt = true });
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expectEqualStrings("abc", input.getValue());

    // Up/down stay available to the host for list/history navigation.
    event = .{ .key = .up };
    try std.testing.expect(!input.handleKey(&event));
    event = .{ .key = .page_down };
    try std.testing.expect(!input.handleKey(&event));
}

test "InputBox: mounted input lets unused shortcuts bubble to the window" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();
    var input = InputBox.init(allocator);
    defer input.deinit();
    try input.setValue("abc");
    const doc = surface.document();
    const node = try input.build(doc, 10);
    doc.setRoot(node);
    try std.testing.expect(doc.focus(node));

    var calls: usize = 0;
    try surface.addEventListener(.{ .context = &calls, .key_down = struct {
        fn onKey(ctx: ?*anyopaque, event: *KeyEvent) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            if (!event.default_prevented) count.* += 1;
        }
    }.onKey });

    var event = keyEvent(.{ .char = 'p' }, .{ .ctrl = true });
    doc.dispatchEvent(&event);
    try std.testing.expectEqual(1, calls);
    event = keyEvent(.{ .char = 'q' }, .{ .alt = true });
    doc.dispatchEvent(&event);
    try std.testing.expectEqual(2, calls);
    event = keyEvent(.{ .char = 'a' }, .{ .ctrl = true });
    doc.dispatchEvent(&event);
    try std.testing.expectEqual(2, calls);
    try std.testing.expect(input.getSelection() != null);
    try std.testing.expectEqualStrings("abc", input.getValue());

    event = .{ .key = .escape };
    doc.dispatchEvent(&event);
    try std.testing.expectEqual(3, calls);
    input.on_escape = struct {
        fn cancel(_: ?*anyopaque) void {}
    }.cancel;
    doc.dispatchEvent(&event);
    try std.testing.expectEqual(3, calls);
    try std.testing.expect(event.default_prevented);
}

test "InputBox: document focus syncs the flag and a cleared document is safe" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();

    const doc = surface.document();
    const node = try input.build(doc, 10);
    doc.setRoot(node);
    try std.testing.expect(doc.focus(node));
    try std.testing.expect(input.focused);

    // Moving DOM focus away fires blur and clears the flag, so keys no longer
    // reach the box even when the host forgot to write `focused` itself.
    const other = try doc.createElement(.div);
    other.setFocusable(true);
    _ = try node.appendChild(other);
    try std.testing.expect(doc.focus(other));
    try std.testing.expect(!input.focused);
    var event = KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(!input.handleKey(&event));

    try std.testing.expect(doc.focus(node));
    input.disable();
    try std.testing.expect(doc.focusedElement() == null);
    try std.testing.expect(!node.focus());
    _ = doc.dispatchKey(.tab, .{});
    try std.testing.expectEqual(other, doc.focusedElement().?);
    input.enable();
    _ = doc.dispatchKey(.backtab, .{});
    try std.testing.expectEqual(node, doc.focusedElement().?);
    try std.testing.expect(input.focused);

    // `clear` invalidates the arena; disable must not dereference the old node.
    doc.clear();
    input.disable();
    try std.testing.expect(!input.focused);

    // A rebuilt node participates again.
    input.enable();
    const rebuilt = try input.build(doc, 10);
    doc.setRoot(rebuilt);
    try std.testing.expect(doc.focus(rebuilt));
    try std.testing.expect(input.focused);
}

test "InputBox: clean UTF-8 fast path matches control-character sanitization" {
    const allocator = std.testing.allocator;
    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;

    try input.setValue("hello 世界");
    try std.testing.expectEqualStrings("hello 世界", input.getValue());
    // Setting identical clean text leaves cursor untouched.
    input.select(.{ .start = 2, .end = 2 });
    try input.setValue("hello 世界");
    try std.testing.expectEqual(@as(usize, 2), input.cursor);

    // Control characters and DEL are still stripped on both setValue and insertAtCursor.
    try input.setValue("a\nb\tc\r\x7fd");
    try std.testing.expectEqualStrings("abcd", input.getValue());
    try input.insertAtCursor("!\x00?");
    try std.testing.expectEqualStrings("abcd!?", input.getValue());
    // Clean multi-byte insertion uses the fast path.
    try input.insertAtCursor("—ok");
    try std.testing.expectEqualStrings("abcd!?—ok", input.getValue());
}

test "InputBox: copied range flashes across scrolling, restarts, and expires on an idle frame" {
    const Clock = struct {
        var ms: i64 = 0;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms);
        }
    };
    const Probe = struct {
        frames: usize = 0,
        copied: bool = false,
        fn repaint(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.frames += 1;
        }
        fn copy(ctx: *anyopaque, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqualStrings("ij", text);
            self.copied = true;
        }
    };
    Clock.ms = 0;
    const a = std.testing.allocator;
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    var runtime = try ui.WorkerIo.init(a, .{ .userdata = std.testing.io.userdata, .vtable = &vtable }, .{});
    defer runtime.deinit();
    var surface = try Surface.init(a, .{ .cols = 6, .rows = 1 });
    defer surface.deinit();
    var input = InputBox.init(a);
    defer input.deinit();
    input.focused = true;
    try input.setValue("abcdefghijkl");
    input.select(.{ .start = 8, .end = 10 });
    const row = try renderRow(&surface, &input, a, 6);
    defer a.free(row);
    try std.testing.expect(input.view_start > 0);
    const first = 8 - input.view_start;
    var probe: Probe = .{};
    var event = keyEvent(.{ .char = 'c' }, .{ .ctrl = true });
    const support: ui.text_selection.CopySupport = .{
        .clipboard = .{ .context = &probe, .write = Probe.copy },
        .feedback = .{ .host = .{ .scheduler = &runtime, .repaint = .{ .context = &probe, .notify = Probe.repaint } } },
    };
    surface.document().copy_support = &support;
    try std.testing.expect(input.handleKey(&event));
    try std.testing.expect(probe.copied);
    try surface.paintFrame();
    const bg = cell.packColor(support.feedback.?.colors.background);
    try std.testing.expectEqual(bg, surface.grid().bg[first]);
    try std.testing.expectEqual(bg, surface.grid().bg[first + 1]);
    try std.testing.expect(surface.grid().bg[first - 1] != bg);
    try std.testing.expect(surface.grid().attrs[first] & cell.Attr.inverse == 0);

    // The same input can also be hosted directly.
    surface.document().copy_support = &.{};
    input.copy_support = &support;
    Clock.ms = 100;
    try std.testing.expect(input.handleKey(&event));
    Clock.ms = 249;
    _ = runtime.nextTimeoutMs(-1);
    try std.testing.expect(input.flash.active());
    Clock.ms = 250;
    const frames = probe.frames;
    _ = runtime.nextTimeoutMs(-1);
    try std.testing.expectEqual(frames + 1, probe.frames);
    try std.testing.expect(!input.flash.active());
    try surface.paintFrame();
    try std.testing.expect(surface.grid().bg[first] != bg);
    try std.testing.expect(surface.grid().attrs[first] & cell.Attr.inverse != 0);

    // Disposing the owner while feedback is active removes its pending timer.
    try std.testing.expect(input.handleKey(&event));
}

test "InputBox: double click selects a word and triple click the paragraph" {
    const a = std.testing.allocator;
    var surface = try Surface.init(a, .{ .cols = 20, .rows = 1 });
    defer surface.deinit();
    var input = InputBox.init(a);
    defer input.deinit();
    input.focused = true;
    try input.setValue("alpha beta gamma");
    try expectRow(&surface, &input, a, 20, "alpha beta gamma");

    var down = MouseEvent{ .kind = .down, .x = 7, .y = 0, .button = .left, .detail = 2 };
    try std.testing.expect(input.handleMouse(&down));
    var selected = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 6), selected.start);
    try std.testing.expectEqual(@as(usize, 10), selected.end);

    // A held-button drag extends one word at a time.
    var move = MouseEvent{ .kind = .move, .x = 13, .y = 0, .button = .left, .detail = 0 };
    try std.testing.expect(input.handleMouse(&move));
    selected = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 6), selected.start);
    try std.testing.expectEqual(@as(usize, 16), selected.end);

    // Triple click selects the single-line paragraph, the whole value.
    down.detail = 3;
    down.x = 7;
    try std.testing.expect(input.handleMouse(&down));
    selected = input.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), selected.start);
    try std.testing.expectEqual(@as(usize, 16), selected.end);

    // A later plain click collapses the selection.
    down.detail = 1;
    try std.testing.expect(input.handleMouse(&down));
    selected = input.getSelection().?;
    try std.testing.expectEqual(selected.start, selected.end);

    var password_surface = try Surface.init(a, .{ .cols = 12, .rows = 1 });
    defer password_surface.deinit();
    var password = InputBox.init(a);
    defer password.deinit();
    password.focused = true;
    password.password = true;
    try password.setValue("secret words");
    const password_row = try renderRow(&password_surface, &password, a, 12);
    defer a.free(password_row);
    var password_down = MouseEvent{ .kind = .down, .x = 3, .y = 0, .button = .left, .detail = 2 };
    try std.testing.expect(password.handleMouse(&password_down));
    const all = password.getSelection().?;
    try std.testing.expectEqual(@as(usize, 0), all.start);
    try std.testing.expectEqual(@as(usize, 12), all.end);
}

test "InputBox: multiline Enter inserts newlines and clamps visible height" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 20, .rows = 6 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    input.multiline = true;
    input.max_lines = 3;
    try input.setValue("a");

    const row = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("a", std.mem.trimEnd(u8, row, " "));
    try std.testing.expectEqual(@as(usize, 1), input.content_rows);
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 0, .col = 1 }, surface.grid().text_cursor.?);

    var enter = KeyEvent{ .key = .enter };
    try std.testing.expect(input.handleKey(&enter));
    try std.testing.expectEqualStrings("a\n", input.getValue());
    try std.testing.expectEqual(@as(usize, 2), input.content_rows);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 1, .col = 0 }, surface.grid().text_cursor.?);

    var b = KeyEvent{ .key = .{ .char = 'b' } };
    try std.testing.expect(input.handleKey(&b));
    try std.testing.expectEqualStrings("a\nb", input.getValue());
    try std.testing.expectEqual(@as(usize, 2), input.content_rows);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 1, .col = 1 }, surface.grid().text_cursor.?);
    const second = try surface.grid().rowText(allocator, 1);
    defer allocator.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "b"));

    // Two more newlines exceed max_lines=3; the input stops growing and
    // scrolls so the caret remains visible.
    try std.testing.expect(input.handleKey(&enter));
    try std.testing.expect(input.handleKey(&enter));
    try std.testing.expectEqualStrings("a\nb\n\n", input.getValue());
    try std.testing.expectEqual(@as(usize, 3), input.content_rows);
    try std.testing.expectEqual(@as(usize, 1), input.scroll_y);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 2, .col = 0 }, surface.grid().text_cursor.?);
    try std.testing.expectEqual(@as(usize, 3), input.visibleLineCount(surface.document(), 10));
    input.max_lines = 2;
    try input.render(10);
    try std.testing.expectEqual(@as(usize, 2), input.content_rows);

    // Setting a minimum height keeps empty multiline inputs open.
    try input.setValue("");
    input.min_lines = 3;
    try input.render(10);
    try std.testing.expectEqual(@as(usize, 3), input.content_rows);
}

test "InputBox: multiline word wrap shares the height clamp" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 20, .rows = 4 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    input.multiline = true;
    input.max_lines = 4;
    try input.setValue("alpha beta gamma");

    try std.testing.expectEqual(@as(usize, 2), input.visibleLineCount(surface.document(), 10));
    const first = try renderRow(&surface, &input, allocator, 10);
    defer allocator.free(first);
    try std.testing.expectEqual(@as(usize, 2), input.content_rows);
    try std.testing.expectEqualStrings("alpha", std.mem.trimEnd(u8, first, " "));
    const second = try surface.grid().rowText(allocator, 1);
    defer allocator.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "beta"));
}

test "InputBox: multiline navigation and mouse hit testing follow visual rows" {
    const allocator = std.testing.allocator;
    var surface = try Surface.init(allocator, .{ .cols = 20, .rows = 4 });
    defer surface.deinit();

    var input = InputBox.init(allocator);
    defer input.deinit();
    input.focused = true;
    input.multiline = true;
    try input.setValue("one\ntwo");
    try expectRow(&surface, &input, allocator, 10, "one");

    var up = KeyEvent{ .key = .up };
    try std.testing.expect(input.handleKey(&up));
    try std.testing.expectEqual(@as(usize, 3), input.cursor);
    try std.testing.expectEqual(@as(usize, 3), input.anchor);
    var down = KeyEvent{ .key = .down };
    try std.testing.expect(input.handleKey(&down));
    try std.testing.expectEqual(@as(usize, 7), input.cursor);
    var home = KeyEvent{ .key = .home };
    try std.testing.expect(input.handleKey(&home));
    try std.testing.expectEqual(@as(usize, 4), input.cursor);
    var end = KeyEvent{ .key = .end };
    try std.testing.expect(input.handleKey(&end));
    try std.testing.expectEqual(@as(usize, 7), input.cursor);

    try expectRow(&surface, &input, allocator, 10, "one");
    var click = MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    try std.testing.expect(input.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 5), input.cursor);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.screen.TextCursor{ .row = 1, .col = 1 }, surface.grid().text_cursor.?);
}
