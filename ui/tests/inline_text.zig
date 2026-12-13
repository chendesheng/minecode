// Browser-parity coverage for multi-span inline text and white-space wrapping.
//
// The engine already implements an inline formatting context; these tests pin
// the flow a ported widget relies on when it builds a line out of several
// inline spans instead of positioning each run absolutely.

const std = @import("std");
const ui = @import("ui");
const testing = std.testing;

const red = ui.Color{ .r = 220, .g = 40, .b = 40 };
const green = ui.Color{ .r = 40, .g = 180, .b = 80 };
const blue = ui.Color{ .r = 40, .g = 80, .b = 220 };
const panel = ui.Color{ .r = 20, .g = 22, .b = 26 };

fn rootFrame(surface: *ui.Window, width: usize) !*ui.Node {
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .background = panel,
    });
    doc.setRoot(root);
    return root;
}

fn run(root: *ui.Node, text: []const u8, value: ui.Style) !*ui.Node {
    const node = try root.ownerDocument().createText(text);
    try node.setStyle(value);
    _ = try root.appendChild(node);
    return node;
}

fn span(root: *ui.Node, text: []const u8, value: ui.Style) !*ui.Node {
    const node = try root.ownerDocument().createElement(.span);
    try node.setStyle(value);
    _ = try node.appendText(text);
    _ = try root.appendChild(node);
    return node;
}

test "inline text: several spans clip as one line with the shared marker" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const line = try root.ownerDocument().createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 9 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = blue,
    });
    _ = try root.appendChild(line);
    _ = try run(line, "ab", .{ .bold = true, .color = red });
    _ = try span(line, "cd", .{ .color = green, .underline = true });
    _ = try run(line, "efghij", .{ .color = red });

    try surface.paintFrame();
    const grid = surface.grid();
    const row = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(row);
    // Eight content cells plus the marker in the reserved ninth cell.
    try testing.expect(std.mem.startsWith(u8, row, "abcdefgh\u{2026}"));
    try testing.expectEqual(@as(u32, 0x2026), grid.cluster[grid.index(8, 0)]);
    // Each visible run keeps its own paint; the marker takes the line's.
    try testing.expectEqual(ui.cell.packColor(red), grid.fg[grid.index(0, 0)]);
    try testing.expect((grid.attrs[grid.index(0, 0)] & ui.cell.Attr.bold) != 0);
    try testing.expectEqual(ui.cell.packColor(green), grid.fg[grid.index(2, 0)]);
    try testing.expect((grid.attrs[grid.index(2, 0)] & ui.cell.Attr.underline) != 0);
    try testing.expectEqual(ui.cell.packColor(blue), grid.fg[grid.index(8, 0)]);
    // The DOM keeps the whole string; truncation is paint-only.
    const content = try line.textContentAlloc(testing.allocator);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("abcdefghij", content);
}

test "inline text: normal wraps across spans and collapses boundary spaces" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{
        .width = .{ .cells = 8 },
        .white_space = .normal,
        .color = red,
    });
    _ = try root.appendChild(para);
    _ = try run(para, "foo ", .{ .color = red });
    const middle = try span(para, "bar baz", .{ .color = green, .background = .{ .r = 60, .g = 20, .b = 20 } });
    _ = try run(para, " qux", .{ .color = red });

    try surface.paintFrame();
    const grid = surface.grid();
    const first = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(first);
    const second = try grid.rowText(testing.allocator, 1);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("foo bar", first[0..7]);
    try testing.expectEqualStrings("baz qux", second[0..7]);

    // The inline element's background follows both fragments.
    const fill = ui.cell.packColor(.{ .r = 60, .g = 20, .b = 20 });
    try testing.expectEqual(fill, grid.bg[grid.index(4, 0)]);
    try testing.expectEqual(fill, grid.bg[grid.index(0, 1)]);
    // The span's text keeps its own color on both lines.
    try testing.expectEqual(ui.cell.packColor(green), grid.fg[grid.index(4, 0)]);
    try testing.expectEqual(ui.cell.packColor(green), grid.fg[grid.index(1, 1)]);
    const middle_text = try middle.textContentAlloc(testing.allocator);
    defer testing.allocator.free(middle_text);
    try testing.expectEqualStrings("bar baz", middle_text);
}

test "inline text: nowrap and pre do not soft wrap" {
    for ([_]ui.WhiteSpace{ .nowrap, .pre }) |mode| {
        var surface = try ui.Window.init(testing.allocator, .{ .cols = 10, .rows = 2 });
        defer surface.deinit();
        const root = try rootFrame(&surface, 10);

        const line = try root.ownerDocument().createElement(.div);
        try line.setStyle(.{
            .width = .{ .cells = 6 },
            .height = .{ .cells = 1 },
            .white_space = mode,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
        });
        _ = try root.appendChild(line);
        _ = try run(line, "one two", .{});

        try surface.paintFrame();
        const grid = surface.grid();
        const row = try grid.rowText(testing.allocator, 0);
        defer testing.allocator.free(row);
        try testing.expect(std.mem.startsWith(u8, row, "one t\u{2026}"));
        try testing.expectEqual(@as(u32, 0x2026), grid.cluster[grid.index(5, 0)]);
        const next = try grid.rowText(testing.allocator, 1);
        defer testing.allocator.free(next);
        try testing.expect(std.mem.indexOfNone(u8, next, " ") == null);
    }
}

test "inline text: pre-wrap preserves spaces and still wraps" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 10, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 10);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{ .width = .{ .cells = 6 }, .white_space = .pre_wrap });
    _ = try root.appendChild(para);
    _ = try run(para, "aa  bb cc", .{});

    try surface.paintFrame();
    const grid = surface.grid();
    const first = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(first);
    const second = try grid.rowText(testing.allocator, 1);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("aa  bb", first[0..6]);
    try testing.expectEqualStrings("cc", second[0..2]);
}

test "inline text: pre-line keeps newlines and collapses spaces" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 10, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 10);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{ .width = .{ .cells = 10 }, .white_space = .pre_line });
    _ = try root.appendChild(para);
    _ = try run(para, "a  b\nc   d", .{});

    try surface.paintFrame();
    const grid = surface.grid();
    const first = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(first);
    const second = try grid.rowText(testing.allocator, 1);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("a b", first[0..3]);
    try testing.expectEqualStrings("c d", second[0..3]);
}

test "inline text: a nowrap span inside a wrapping paragraph stays whole" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{ .width = .{ .cells = 9 }, .white_space = .normal });
    _ = try root.appendChild(para);
    _ = try run(para, "aaa ", .{});
    _ = try span(para, "bbb ccc", .{ .white_space = .nowrap });
    _ = try run(para, " ddd", .{});

    try surface.paintFrame();
    const grid = surface.grid();
    const first = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(first);
    const second = try grid.rowText(testing.allocator, 1);
    defer testing.allocator.free(second);
    const third = try grid.rowText(testing.allocator, 2);
    defer testing.allocator.free(third);
    try testing.expectEqualStrings("aaa", first[0..3]);
    try testing.expectEqualStrings("bbb ccc", second[0..7]);
    try testing.expectEqualStrings("ddd", third[0..3]);
}

test "inline text: a wide grapheme at the cut is not split" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 8, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 8);

    const line = try root.ownerDocument().createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    });
    _ = try root.appendChild(line);
    _ = try run(line, "a中中", .{});

    try surface.paintFrame();
    const grid = surface.grid();
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, 0x4e2d), grid.cluster[grid.index(1, 0)]);
    try testing.expectEqual(@as(u32, 0x2026), grid.cluster[grid.index(3, 0)]);
}

test "inline text: link spans keep the pointer on every fragment" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{ .width = .{ .cells = 6 }, .white_space = .normal });
    _ = try root.appendChild(para);
    _ = try run(para, "one ", .{});
    const link = try span(para, "two three", .{ .display = .inline_, .pointer = .pointer, .underline = true });
    _ = try run(para, " four", .{});

    try surface.paintFrame();
    try testing.expectEqual(ui.Pointer.default, (try surface.pointerAt(0, 0)).?);
    // Both wrapped fragments of the inline link are pointer targets.
    try testing.expectEqual(ui.Pointer.pointer, (try surface.pointerAt(0, 1)).?);
    try testing.expectEqual(ui.Pointer.pointer, (try surface.pointerAt(0, 2)).?);
    try testing.expectEqual(link, (try surface.elementFromPoint(0, 1)).?);
    try testing.expectEqual(link, (try surface.elementFromPoint(0, 2)).?);
}

test "inline text: wrapped lines honor text-align with spans" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 4 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const para = try root.ownerDocument().createElement(.div);
    try para.setStyle(.{ .width = .{ .cells = 9 }, .white_space = .normal, .text_align = .center });
    _ = try root.appendChild(para);
    _ = try run(para, "ab ", .{});
    _ = try span(para, "cd", .{ .bold = true });

    try surface.paintFrame();
    const grid = surface.grid();
    const first = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(first);
    // "ab cd" is five cells centered in nine: two leading spaces.
    try testing.expectEqualStrings("  ab cd", first[0..7]);
}

test "inline text: a one-cell line clips the first grapheme" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 4, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 4);

    const line = try root.ownerDocument().createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    });
    _ = try root.appendChild(line);
    _ = try run(line, "ab", .{});

    try surface.paintFrame();
    const grid = surface.grid();
    // The shared rule clips rather than replacing the only cell with the marker.
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
}

test "inline text: a padded inline span at the cut still draws the marker" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 12);

    const line = try root.ownerDocument().createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 9 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = red,
    });
    _ = try root.appendChild(line);
    _ = try run(line, "subject 0", .{ .color = red });
    _ = try span(line, "Test Author", .{ .color = green, .padding = .{ .left = 1 } });

    try surface.paintFrame();
    const grid = surface.grid();
    const row = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(row);
    try testing.expect(std.mem.indexOf(u8, row, "\u{2026}") != null);
}

test "inline text: a padded clipping line keeps the marker" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 20);

    const line = try root.ownerDocument().createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 16 },
        .padding = .{ .left = 1 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = red,
    });
    _ = try root.appendChild(line);
    _ = try run(line, "subject 0", .{ .color = red });
    _ = try span(line, "Test Author", .{ .color = green, .padding = .{ .left = 1 } });

    try surface.paintFrame();
    const grid = surface.grid();
    const row = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(row);
    try testing.expect(std.mem.indexOf(u8, row, "\u{2026}") != null);
}

test "inline text: a flex label with text-overflow keeps the marker" {
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 2 });
    defer surface.deinit();
    const root = try rootFrame(&surface, 20);

    const row = try root.ownerDocument().createElement(.div);
    try row.setStyle(.{ .display = .flex, .width = .{ .cells = 20 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(row);

    _ = try run(row, "  ◉", .{ .white_space = .pre, .flex_shrink = 0 });
    const label = try row.ownerDocument().createElement(.span);
    try label.setStyle(.{
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .flex_grow = 1,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .padding = .{ .left = 1 },
        .color = red,
    });
    _ = try row.appendChild(label);
    _ = try run(label, "subject 0", .{ .color = red });
    _ = try span(label, "Test Author", .{ .color = green, .padding = .{ .left = 1 } });

    try surface.paintFrame();
    const grid = surface.grid();
    const row_text = try grid.rowText(testing.allocator, 0);
    defer testing.allocator.free(row_text);
    // The blockified flex item is one inline formatting context: the label
    // text, the padded author span and the marker share one line.
    try testing.expect(std.mem.indexOf(u8, row_text, "subject 0 Test") != null);
    // Flex item blockification gives the item a block container for its
    // inline content instead of one block per text child.
    try testing.expectEqual(ui.Display.block, surface.box_tree.find(label).?.styleConst().display);
    try testing.expect(std.mem.indexOf(u8, row_text, "\u{2026}") != null);
}
