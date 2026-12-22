const std = @import("std");
const ui = @import("ui");
const dom = ui.dom;
const style_mod = ui.style;
const BoxTree = ui.layout.BoxTree;
const layoutDocument = ui.layout.layoutDocument;
const layoutTree = ui.layout.layoutTree;
const layoutSubtree = ui.layout.layoutSubtree;

fn boxRect(tree: *const BoxTree, node: *dom.Node) ui.Rect {
    return if (tree.find(node)) |layout_box| layout_box.rect else .{};
}

fn expectListRow(window: *ui.Window, row: usize, expected: []const u8) !void {
    // rowText omits untouched cells. Check the actual hanging indent.
    const grid = window.grid();
    var offset: usize = 0;
    for (0..grid.cols) |col| {
        const actual = grid.cluster[grid.index(col, row)];
        const cp = if (offset < expected.len) blk: {
            const decoded = dom.decodeAt(expected, offset);
            offset += decoded.len;
            break :blk decoded.cp;
        } else ' ';
        try std.testing.expectEqual(@as(u32, cp), if (actual == 0) @as(u32, ' ') else actual);
    }
    try std.testing.expectEqual(expected.len, offset);
}

test "layout: ordered lists align, wrap and renumber after attribute and tree changes" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 10, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const list = try doc.createElement(.ol);
    doc.setRoot(list);
    try list.setAttribute("start", "9");
    const first = try doc.createElement(.li);
    _ = try first.appendText("one two");
    _ = try list.appendChild(first);
    const second = try doc.createElement(.li);
    _ = try second.appendText("end");
    _ = try list.appendChild(second);
    try window.paintFrame();
    try expectListRow(&window, 0, " 9. one");
    try expectListRow(&window, 1, "    two");
    try expectListRow(&window, 2, "10. end");
    try std.testing.expectEqual(first, (try window.elementFromPoint(1, 0)).?);
    const text = try first.textContentAlloc(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("one two", text);

    list.removeAttribute("start");
    try list.setAttribute("reversed", "");
    try window.paintFrame();
    try expectListRow(&window, 0, "2. one two");
    try expectListRow(&window, 1, "1. end");
    try first.setAttribute("value", "0");
    try window.paintFrame();
    try expectListRow(&window, 2, "-1. end");
    first.remove();
    try window.paintFrame();
    try expectListRow(&window, 0, "1. end");
}

test "layout: nested lists have independent markers and empty items keep a row" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 20, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const outer = try doc.createElement(.ul);
    doc.setRoot(outer);
    const item = try doc.createElement(.li);
    _ = try outer.appendChild(item);
    _ = try item.appendText("parent");
    const inner = try doc.createElement(.ul);
    _ = try item.appendChild(inner);
    const nested = try doc.createElement(.li);
    _ = try inner.appendChild(nested);
    _ = try nested.appendText("child");
    _ = try outer.appendChild(try doc.createElement(.li));
    const last = try doc.createElement(.li);
    _ = try outer.appendChild(last);
    _ = try last.appendText("last");
    try window.paintFrame();
    try expectListRow(&window, 0, "• parent");
    try expectListRow(&window, 1, "  ◦ child");
    try expectListRow(&window, 2, "•");
    try expectListRow(&window, 3, "• last");
}

test "layout: absolute boxes and percentages" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
    });
    _ = try root.appendChild(child);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, root).floatX());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, root).floatW());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, child).floatX());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, child).floatY());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, child).floatW());
}

test "layout: right-aligned inline text" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .text_align = .right,
    });
    doc.setRoot(line);

    const text = try doc.createText("abc");
    _ = try line.appendChild(text);
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, text).floatX());
}

test "layout: inline text runs advance by measured width" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(line);

    const a = try doc.createText("ab");
    const b = try doc.createText("c");
    _ = try line.appendChild(a);
    _ = try line.appendChild(b);
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, b).floatW());
}

test "layout: margin, border and padding produce content and border boxes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 24, .rows = 16 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 2 },
        .margin = style_mod.MarginDecl.all(1),
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
    });
    _ = try root.appendChild(child);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const layout_box = tree.find(child).?;
    // margin box origin = left/top; border box starts after the margin.
    try std.testing.expectEqual(@as(f64, 3), layout_box.rect.x.toFloat());
    try std.testing.expectEqual(@as(f64, 2), layout_box.rect.y.toFloat());
    try std.testing.expectEqual(@as(f64, 9), layout_box.rect.w.toFloat());
    try std.testing.expectEqual(@as(f64, 6), layout_box.rect.h.toFloat());

    try std.testing.expectEqual(@as(f64, 4), layout_box.paddingRect().x.toFloat());
    try std.testing.expectEqual(@as(f64, 3), layout_box.paddingRect().y.toFloat());
    try std.testing.expectEqual(@as(f64, 7), layout_box.paddingRect().w.toFloat());
    try std.testing.expectEqual(@as(f64, 4), layout_box.paddingRect().h.toFloat());

    try std.testing.expectEqual(@as(f64, 5), layout_box.contentRect().x.toFloat());
    try std.testing.expectEqual(@as(f64, 4), layout_box.contentRect().y.toFloat());
    try std.testing.expectEqual(@as(f64, 5), layout_box.contentRect().w.toFloat());
    try std.testing.expectEqual(@as(f64, 2), layout_box.contentRect().h.toFloat());
}

test "layout: percent width uses the parent content box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 24, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 4 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
    });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .width = .{ .percent = 50 },
        .height = .{ .cells = 1 },
    });
    _ = try root.appendChild(child);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    const parent_box = tree.find(root).?;
    try std.testing.expectEqual(@as(f64, 14), parent_box.rect.w.toFloat());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, child).floatX());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, child).floatW());
}

test "layout: min-width and max-width clamp block content boxes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 24, .rows = 12 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 10 },
    });
    doc.setRoot(root);

    const maxed = try testBox(&doc, root, .{
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .max_width = .{ .cells = 3 },
    });
    const minned = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .min_width = .{ .cells = 5 },
    });
    const conflict = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .min_width = .{ .cells = 5 },
        .max_width = .{ .cells = 3 },
    });
    const padded = try testBox(&doc, root, .{
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .max_width = .{ .cells = 3 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
    });

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, maxed).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, minned).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, conflict).floatW());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, padded).floatW());
    try std.testing.expectEqual(@as(f64, 3), tree.find(padded).?.contentRect().w.toFloat());
}

test "layout: max-width shrinks an auto block and auto margins center it" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 10 },
    });
    doc.setRoot(root);

    const centered = try testBox(&doc, root, .{
        .height = .{ .cells = 1 },
        .max_width = .{ .cells = 6 },
        .margin = .{ .left = .auto, .right = .auto },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, centered).floatW());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, centered).floatX());
}

test "layout: min-width and max-width resolve percentages" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 24, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 8 },
    });
    doc.setRoot(root);

    const maxed = try testBox(&doc, root, .{
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .max_width = .{ .percent = 25 },
    });
    const minned = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .min_width = .{ .percent = 50 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, maxed).floatW());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, minned).floatW());
}

test "layout: max-width wraps text and grows auto height" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 8 },
    });
    doc.setRoot(root);

    const paragraph = try testBox(&doc, root, .{
        .max_width = .{ .cells = 5 },
    });
    const text = try doc.createText("one two three");
    _ = try paragraph.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 3), text_box.text_fragments.len);
    try std.testing.expectEqual(@as(f64, 0), text_box.text_fragments[0].y.toFloat());
    try std.testing.expectEqual(@as(f64, 1), text_box.text_fragments[1].y.toFloat());
    try std.testing.expectEqual(@as(f64, 2), text_box.text_fragments[2].y.toFloat());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, paragraph).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, paragraph).floatH());
}

test "layout: inline text starts at the content box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 6 });
    defer doc.deinit();

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
    });
    doc.setRoot(line);

    const text = try doc.createText("xy");
    _ = try line.appendChild(text);
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, text).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, text).floatY());
}

fn measureCodepoint(cp: u21) u2 {
    return if (cp == 0x4e2d) 2 else 1;
}

test "layout: wide text uses the width callback" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{
        .cols = 10,
        .rows = 2,
        .measure_width = measureCodepoint,
    });
    defer doc.deinit();

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(line);

    const text = try doc.createText("中x");
    _ = try line.appendChild(text);
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, text).floatW());
}

test "layout: normal text wraps and grows auto height" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 8 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
    });
    _ = try root.appendChild(line);
    const text = try doc.createText("one two three");
    _ = try line.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 3), text_box.text_fragments.len);
    try std.testing.expectEqualStrings("one", text_box.text_fragments[0].text);
    try std.testing.expectEqualStrings("two", text_box.text_fragments[1].text);
    try std.testing.expectEqualStrings("three", text_box.text_fragments[2].text);
    try std.testing.expectEqual(@as(f64, 0), text_box.text_fragments[0].y.toFloat());
    try std.testing.expectEqual(@as(f64, 1), text_box.text_fragments[1].y.toFloat());
    try std.testing.expectEqual(@as(f64, 2), text_box.text_fragments[2].y.toFloat());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, line).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, line).floatH());
}

fn testBox(doc: *dom.Document, parent: *dom.Node, style: style_mod.Style) !*dom.Node {
    const node = try doc.createElement(.div);
    try node.setStyle(style);
    _ = try parent.appendChild(node);
    return node;
}

fn testText(doc: *dom.Document, parent: *dom.Node, data: []const u8, style: style_mod.Style) !*dom.Node {
    const node = try doc.createText(data);
    try node.setStyle(style);
    _ = try parent.appendChild(node);
    return node;
}

test "layout: flex row justify-content and align-items" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 5 },
        .display = .flex,
        .justify_content = .center,
        .align_items = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, b).floatX());
}

test "layout: flex-grow distributes free space" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .flex_grow = 1,
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .flex_grow = 1,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, b).floatW());
}

test "layout: max-width caps flex-grow" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .flex_grow = 1,
        .max_width = .{ .cells = 4 },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .flex_grow = 1,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, b).floatW());
}

test "layout: flex-shrink is weighted by the base size" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .flex_shrink = 1,
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .flex_shrink = 3,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 6.5), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 6.5), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 3.5), boxRect(&tree, b).floatW());
}

test "layout: min-width prevents flex-shrink" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .flex_shrink = 1,
        .min_width = .{ .cells = 7 },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .flex_shrink = 1,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, b).floatW());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, b).floatX());
}

test "layout: flex column stacks and stretches" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 10 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .height = .{ .cells = 2 } });
    const b = try testBox(&doc, root, .{ .height = .{ .cells = 3 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, b).floatY());
}

test "layout: max-width clamps a stretched flex column item" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
        .display = .flex,
        .flex_direction = .column,
        .align_items = .stretch,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .height = .{ .cells = 1 },
        .max_width = .{ .cells = 6 },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatW());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, b).floatY());
}

test "layout: row-reverse mirrors margin boxes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .flex_direction = .row_reverse,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 8), boxRect(&tree, a).floatX());
}

test "layout: flex gap and space-between" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .justify_content = .space_between,
        .gap = .{ .column = 2 },
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 8), boxRect(&tree, c).floatX());
}

test "layout: flex wrap and align-content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 10 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_content = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 4 }, .height = .{ .cells = 2 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, b).floatY());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, c).floatX());
}

test "layout: align-self overrides align-items and stretches" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
        .display = .flex,
        .align_items = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .align_self = .flex_end,
    });
    const c = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .align_self = .stretch,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatY());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, c).floatH());
}

test "layout: flex auto margins center an item" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
        .display = .flex,
        .align_items = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .margin = .{ .left = .auto, .right = .auto },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, a).floatY());
}

test "layout: flex order is stable for equal values" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .order = 2,
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .order = 0,
    });
    const c = try testBox(&doc, root, .{
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .order = 0,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, c).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, a).floatX());
}

test "layout: flex auto sizes come from content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .display = .flex,
        .align_items = .flex_start,
    });
    doc.setRoot(root);

    const first = try testBox(&doc, root, .{});
    _ = try testText(&doc, first, "abc", .{});
    const second = try testBox(&doc, root, .{});
    _ = try testText(&doc, second, "de", .{});
    _ = try testText(&doc, second, "fg", .{});
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, root).floatH());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, first).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, second).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, second).floatW());
}

test "layout: flex column auto height stacks content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{});
    _ = try testText(&doc, a, "x", .{});
    _ = try testBox(&doc, root, .{ .height = .{ .cells = 2 }, .width = .{ .cells = 4 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, root).floatH());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, a).floatH());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatY());
}

test "layout: nested flex items grow inside their parent" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 2 },
        .display = .flex,
    });
    doc.setRoot(root);

    const inner = try testBox(&doc, root, .{
        .display = .flex,
        .flex_grow = 1,
        .height = .{ .cells = 1 },
    });
    const a = try testBox(&doc, inner, .{ .height = .{ .cells = 1 }, .flex_grow = 1 });
    const b = try testBox(&doc, inner, .{ .height = .{ .cells = 1 }, .flex_grow = 1 });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, inner).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, b).floatX());
}

test "layout: absolute child of a flex container is out of flow" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
        .display = .flex,
    });
    doc.setRoot(root);

    const item = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const floating = try testBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, item).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, floating).floatX());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, floating).floatY());
}

test "layout: inline-flex shrink-wraps on an inline line" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    const inline_box = try testBox(&doc, root, .{
        .display = .inline_flex,
    });
    const a = try testBox(&doc, inline_box, .{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, inline_box, .{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, inline_box).floatW());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, inline_box).floatH());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, b).floatX());
}

test "layout: block text does not expand flex item ancestor rects" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const spacer = try testBox(&doc, root, .{
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
    });
    const item = try testBox(&doc, root, .{
        .display = .inline_block,
        .height = .{ .cells = 1 },
    });
    const label = try testBox(&doc, item, .{
        .display = .flex,
        .height = .{ .percent = 100 },
        .padding = .{ .left = 1, .right = 1 },
    });
    const text = try testText(&doc, label, "B", .{});

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, spacer).floatX());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, item).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, item).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, label).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, label).floatW());
    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, text).floatX());
}

test "layout: max-width shrink-wraps an inline-block" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    const inline_box = try testBox(&doc, root, .{
        .display = .inline_block,
        .max_width = .{ .cells = 4 },
    });
    const text = try testText(&doc, inline_box, "abcdefghij", .{});
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, inline_box).floatW());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, text).floatW());
}

test "layout: baseline aligns first text lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 4 },
        .display = .flex,
        .align_items = .baseline,
    });
    doc.setRoot(root);

    const padded = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .padding = .{ .top = 1 },
    });
    const padded_text = try testText(&doc, padded, "a", .{});
    const plain = try testBox(&doc, root, .{ .width = .{ .cells = 2 } });
    const plain_text = try testText(&doc, plain, "b", .{});
    var tree = try layoutDocument(&doc);
    defer tree.deinit();
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, padded_text).floatY());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, plain_text).floatY());
}

test "layout: flex percentages resolve against the content box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 5 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .percent = 50 },
        .height = .{ .percent = 50 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 2.5), boxRect(&tree, a).floatH());
}

test "layout: column-reverse mirrors the main axis" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 10 },
        .display = .flex,
        .flex_direction = .column_reverse,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .height = .{ .cells = 2 } });
    const b = try testBox(&doc, root, .{ .height = .{ .cells = 3 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 8), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, b).floatY());
}

test "layout: wrap-reverse mirrors flex lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 6 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 6 },
        .display = .flex,
        .flex_wrap = .wrap_reverse,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, b).floatY());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, c).floatY());
}

test "layout: justify-content space-evenly" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .justify_content = .space_evenly,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatX());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, c).floatX());
}

test "layout: flex-basis overrides the main size" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 7 },
        .height = .{ .cells = 1 },
        .flex_basis = .{ .cells = 2 },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, b).floatX());
}

test "layout: max-width clamps the flex base size" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .height = .{ .cells = 1 },
        .flex_basis = .{ .cells = 8 },
        .max_width = .{ .cells = 3 },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, b).floatX());
}

test "layout: cross auto margins center an item" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
        .display = .flex,
        .align_items = .flex_start,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .margin = .{ .top = .auto, .bottom = .auto },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, a).floatY());
}

test "layout: block auto height and auto margins" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
    });
    doc.setRoot(root);

    const title = try testBox(&doc, root, .{});
    _ = try testText(&doc, title, "abc", .{});

    const centered = try testBox(&doc, root, .{
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .margin = .{ .left = .auto, .right = .auto },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, root).floatH());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, title).floatX());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, centered).floatX());
}

test "layout: bare text in a flex container becomes an item" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 2 },
        .display = .flex,
    });
    doc.setRoot(root);

    const text = try testText(&doc, root, "ab", .{});
    const item_box = try testBox(&doc, root, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, text).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, item_box).floatX());
}

test "layout: flex item padding and border join the flex base size" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 12, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 12 },
        .height = .{ .cells = 2 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
        .flex_grow = 1,
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .flex_grow = 1,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // The first item's base includes 2 padding + 2 border cells, so the two
    // growing items split the remaining space from 4 + 2 = 6.
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, a).floatX());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, a).floatW());
    try std.testing.expectEqual(@as(f64, 7), boxRect(&tree, b).floatX());
}

test "layout: row-reverse keeps physical auto margins" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .flex_direction = .row_reverse,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .margin = .{ .left = .auto },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // A physical left auto margin is on the main-end side of a row-reverse
    // line, so it absorbs the free space and leaves the item flush right.
    try std.testing.expectEqual(@as(f64, 8), boxRect(&tree, a).floatX());
}

test "layout: wrap-reverse aligns items from the cross-start edge" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 5 },
        .display = .flex,
        .flex_wrap = .wrap_reverse,
        .align_items = .flex_start,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // The single line sits at the bottom; flex-start packs b against the
    // bottom (cross-start) of that line.
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, a).floatY());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, b).floatY());
}

// The following cases are ported from Taffy's flexbox test fixtures
// (test_fixtures/flex/*.html and tests/xml/flex/*.xml, MIT). Taffy rounds
// border-box geometry to whole units; these assertions keep the unrounded
// cell geometry and use expectClose where the fixture rounds.

fn expectClose(expected: f64, actual: f64) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 1.0 / 64.0);
}

test "layout: flex item shrinks and wraps its text" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
        .display = .flex,
    });
    doc.setRoot(root);

    const item = try testBox(&doc, root, .{ .flex_shrink = 1 });
    const text = try doc.createText("one two three");
    _ = try item.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?;
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, item).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, item).floatH());
    try std.testing.expectEqual(@as(usize, 3), text_box.asTextConst().text_fragments.len);
    try std.testing.expectEqual(@as(f64, 2), text_box.asTextConst().text_fragments[2].y.toFloat());
}

test "layout: nowrap flex item keeps one line and overflows" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
        .display = .flex,
    });
    doc.setRoot(root);

    const item = try testBox(&doc, root, .{ .flex_shrink = 1, .white_space = .nowrap });
    const text = try doc.createText("one two three");
    _ = try item.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?;
    try std.testing.expectEqual(@as(usize, 1), text_box.asTextConst().text_fragments.len);
    try std.testing.expectEqual(@as(f64, 13), text_box.rect.w.toFloat());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, item).floatH());
}

test "layout: an unbreakable word overflows instead of splitting" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
    });
    doc.setRoot(root);
    const text = try doc.createText("abcdefghij");
    _ = try root.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?;
    try std.testing.expectEqual(@as(usize, 1), text_box.asTextConst().text_fragments.len);
    try std.testing.expectEqual(@as(f64, 10), text_box.rect.w.toFloat());
}

test "taffy flex: basis and grow, row" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .flex_basis = .{ .cells = 50 }, .flex_grow = 1 });
    const b = try testBox(&doc, root, .{ .flex_grow = 1 });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(75, boxRect(&tree, a).floatW());
    try expectClose(75, boxRect(&tree, b).floatX());
    try expectClose(25, boxRect(&tree, b).floatW());
}

test "taffy flex: basis and grow, column" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .flex_basis = .{ .cells = 50 }, .flex_grow = 1 });
    const b = try testBox(&doc, root, .{ .flex_grow = 1 });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(75, boxRect(&tree, a).floatH());
    try expectClose(75, boxRect(&tree, b).floatY());
    try expectClose(25, boxRect(&tree, b).floatH());
}

test "taffy flex: basis shrink, row" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .flex_basis = .{ .cells = 100 } });
    const b = try testBox(&doc, root, .{ .flex_basis = .{ .cells = 50 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // Taffy's border-box snapshot rounds these to 67 and 33.
    try expectClose(200.0 / 3.0, boxRect(&tree, a).floatW());
    try expectClose(200.0 / 3.0, boxRect(&tree, b).floatX());
    try expectClose(100.0 / 3.0, boxRect(&tree, b).floatW());
}

test "taffy flex: row-reverse and column-reverse" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_direction = .row_reverse,
    });
    doc.setRoot(row);
    const r0 = try testBox(&doc, row, .{ .width = .{ .cells = 10 } });
    const r1 = try testBox(&doc, row, .{ .width = .{ .cells = 10 } });
    const r2 = try testBox(&doc, row, .{ .width = .{ .cells = 10 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(90, boxRect(&tree, r0).floatX());
    try expectClose(80, boxRect(&tree, r1).floatX());
    try expectClose(70, boxRect(&tree, r2).floatX());

    doc.clear();
    const column = try doc.createElement(.div);
    try column.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_direction = .column_reverse,
    });
    doc.setRoot(column);
    const c0 = try testBox(&doc, column, .{ .height = .{ .cells = 10 } });
    const c1 = try testBox(&doc, column, .{ .height = .{ .cells = 10 } });
    const c2 = try testBox(&doc, column, .{ .height = .{ .cells = 10 } });
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    try expectClose(90, boxRect(&tree, c0).floatY());
    try expectClose(80, boxRect(&tree, c1).floatY());
    try expectClose(70, boxRect(&tree, c2).floatY());
}

test "taffy flex: justify-content space-around" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .justify_content = .space_around,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 10 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 10 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 10 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // Taffy rounds these border-box positions to 12 and 78.
    try expectClose(35.0 / 3.0, boxRect(&tree, a).floatX());
    try expectClose(45, boxRect(&tree, b).floatX());
    try expectClose(235.0 / 3.0, boxRect(&tree, c).floatX());
}

test "taffy flex: justify-content space-evenly with zero-width items" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .justify_content = .space_evenly,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    const b = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    const c = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(25, boxRect(&tree, a).floatX());
    try expectClose(50, boxRect(&tree, b).floatX());
    try expectClose(75, boxRect(&tree, c).floatX());
    try expectClose(0, boxRect(&tree, a).floatW());
}

test "taffy flex: align-items center with a child margin" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .align_items = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 10 },
        .height = .{ .cells = 10 },
        .margin = .{ .top = .{ .cells = 10 } },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(50, boxRect(&tree, a).floatY());
}

test "taffy flex: column gap inflexible" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 80, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 80 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .gap = .{ .column = 10 },
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 20 } });
    const b = try testBox(&doc, root, .{ .width = .{ .cells = 20 } });
    const c = try testBox(&doc, root, .{ .width = .{ .cells = 20 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(0, boxRect(&tree, a).floatX());
    try expectClose(30, boxRect(&tree, b).floatX());
    try expectClose(60, boxRect(&tree, c).floatX());
}

test "taffy flex: wrapped gap with align-content center" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_content = .center,
        .gap = .{ .row = 20, .column = 10 },
    });
    doc.setRoot(root);

    const nodes: [6]*dom.Node = blk: {
        var list: [6]*dom.Node = undefined;
        for (&list) |*slot| {
            slot.* = try testBox(&doc, root, .{
                .width = .{ .cells = 20 },
                .height = .{ .cells = 20 },
            });
        }
        break :blk list;
    };
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    for (nodes, 0..) |node, index| {
        const expected_y: f64 = if (index < 3) 20 else 60;
        try expectClose(expected_y, boxRect(&tree, node).floatY());
    }
}

test "taffy flex: align-content center spans three wrapped lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 120, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 120 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_content = .center,
    });
    doc.setRoot(root);

    var nodes: [6]*dom.Node = undefined;
    for (&nodes) |*slot| {
        slot.* = try testBox(&doc, root, .{
            .width = .{ .cells = 50 },
            .height = .{ .cells = 10 },
        });
    }
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    for (nodes, 0..) |node, index| {
        const expected_y: f64 = 35 + @as(f64, @floatFromInt(index / 2)) * 10;
        try expectClose(expected_y, boxRect(&tree, node).floatY());
    }
}

test "taffy flex: align-content stretch grows wrapped rows" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 150, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 150 },
        .height = .{ .cells = 100 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_content = .stretch,
    });
    doc.setRoot(root);

    var nodes: [5]*dom.Node = undefined;
    for (&nodes) |*slot| {
        slot.* = try testBox(&doc, root, .{ .width = .{ .cells = 50 } });
    }
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(0, boxRect(&tree, nodes[0]).floatY());
    try expectClose(50, boxRect(&tree, nodes[0]).floatH());
    try expectClose(50, boxRect(&tree, nodes[3]).floatY());
}

test "taffy flex: row gap aligns items at flex-end" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 200 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .height = .{ .cells = 200 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_items = .flex_end,
        .gap = .{ .row = 20, .column = 10 },
    });
    doc.setRoot(root);

    var nodes: [6]*dom.Node = undefined;
    for (&nodes) |*slot| {
        slot.* = try testBox(&doc, root, .{ .width = .{ .cells = 20 } });
    }
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    for (nodes, 0..) |node, index| {
        const expected_y: f64 = if (index < 3) 90 else 200;
        try expectClose(expected_y, boxRect(&tree, node).floatY());
    }
}

test "taffy flex: auto bottom margin with align-items center" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 200, .rows = 200 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 200 },
        .height = .{ .cells = 200 },
        .display = .flex,
        .align_items = .center,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .width = .{ .cells = 50 },
        .height = .{ .cells = 50 },
        .margin = .{ .bottom = .auto },
    });
    const b = try testBox(&doc, root, .{
        .width = .{ .cells = 50 },
        .height = .{ .cells = 50 },
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(0, boxRect(&tree, a).floatY());
    try expectClose(75, boxRect(&tree, b).floatY());
}

test "taffy flex: grow factors below one leave free space" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 500, .rows = 200 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 500 },
        .height = .{ .cells = 200 },
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{
        .flex_basis = .{ .cells = 40 },
        .flex_grow = 0.2,
        .flex_shrink = 0,
    });
    const b = try testBox(&doc, root, .{
        .flex_grow = 0.2,
        .flex_shrink = 0,
    });
    const c = try testBox(&doc, root, .{
        .flex_grow = 0.4,
        .flex_shrink = 0,
    });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(132, boxRect(&tree, a).floatW());
    try expectClose(92, boxRect(&tree, b).floatW());
    try expectClose(184, boxRect(&tree, c).floatW());
    try expectClose(408, boxRect(&tree, c).floatX() + boxRect(&tree, c).floatW());
}

test "taffy flex: border on the container insets content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 80 },
        .height = .{ .cells = 80 },
        .border = style_mod.EdgeDecl.all(10),
        .display = .flex,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .width = .{ .cells = 10 }, .flex_grow = 1 });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(10, boxRect(&tree, a).floatX());
    try expectClose(10, boxRect(&tree, a).floatY());
    try expectClose(80, boxRect(&tree, a).floatW());
    try expectClose(80, boxRect(&tree, a).floatH());
}

test "taffy flex: column with auto height sizes to its content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 100, .rows = 100 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 100 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(root);

    const a = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    const b = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    const c = try testBox(&doc, root, .{ .height = .{ .cells = 10 } });
    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    try expectClose(30, boxRect(&tree, root).floatH());
    try expectClose(0, boxRect(&tree, a).floatY());
    try expectClose(10, boxRect(&tree, b).floatY());
    try expectClose(20, boxRect(&tree, c).floatY());
}

test "layout: elementFromPoint hits later wrapped lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 10 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{ .width = .{ .cells = 5 } });
    _ = try root.appendChild(line);
    _ = try line.appendChild(try doc.createText("one two three"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    try std.testing.expectEqual(line, tree.elementFromPoint(ui.LayoutUnit.fromInt(0), ui.LayoutUnit.fromInt(0)).?);
    try std.testing.expectEqual(line, tree.elementFromPoint(ui.LayoutUnit.fromInt(0), ui.LayoutUnit.fromInt(1)).?);
    try std.testing.expectEqual(line, tree.elementFromPoint(ui.LayoutUnit.fromInt(0), ui.LayoutUnit.fromInt(2)).?);
    try std.testing.expectEqual(root, tree.elementFromPoint(ui.LayoutUnit.fromInt(0), ui.LayoutUnit.fromInt(3)).?);
}

test "layout: non-atomic inline elements fragment across wrapped lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 12, .rows = 6 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("foo "));

    const span = try doc.createElement(.span);
    try span.setStyle(.{ .display = .inline_ });
    _ = try root.appendChild(span);
    const inner = try doc.createText("bar baz");
    _ = try span.appendChild(inner);
    _ = try root.appendChild(try doc.createText(" qux"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const span_box = tree.find(span).?;
    const inner_box = tree.find(inner).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 2), span_box.asElementConst().inline_fragments.len);
    try std.testing.expectEqual(@as(usize, 2), inner_box.text_fragments.len);
    try std.testing.expectEqualStrings("bar", inner_box.text_fragments[0].text);
    try std.testing.expectEqualStrings("baz", inner_box.text_fragments[1].text);
    try std.testing.expectEqual(@as(f64, 2), span_box.rect.h.toFloat());
}

test "layout: bare text in a flex container wraps as its anonymous item" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
        .display = .flex,
    });
    doc.setRoot(root);
    const text = try doc.createText("one two three");
    _ = try root.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 3), text_box.text_fragments.len);
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, root).floatH());
}

test "layout: text-align aligns each wrapped line independently" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 12, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 3 },
        .text_align = .center,
    });
    doc.setRoot(root);
    const text = try doc.createText("a bb");
    _ = try root.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const fragments = tree.find(text).?.asTextConst().text_fragments;
    try std.testing.expectEqual(@as(usize, 2), fragments.len);
    try std.testing.expectEqual(@as(f64, 1), fragments[0].x.toFloat());
    try std.testing.expectEqual(@as(f64, 0.5), fragments[1].x.toFloat());
}

test "layout: flex column item auto height follows wrapped text" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(root);
    const item = try testBox(&doc, root, .{});
    const text = try doc.createText("one two three");
    _ = try item.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const text_box = tree.find(text).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 3), text_box.text_fragments.len);
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, item).floatW());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, item).floatH());
    try std.testing.expectEqual(@as(f64, 3), boxRect(&tree, root).floatH());
}

test "layout: inline element padding joins the line and fragment box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 12, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 6 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("x "));

    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .display = .inline_,
        .padding = .{ .left = 1, .right = 1 },
    });
    _ = try root.appendChild(span);
    _ = try span.appendChild(try doc.createText("abcd"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    const span_box = tree.find(span).?.asElementConst();
    try std.testing.expectEqual(@as(usize, 1), span_box.inline_fragments.len);
    try std.testing.expectEqual(@as(f64, 6), span_box.inline_fragments[0].w.toFloat());
    try std.testing.expectEqual(@as(f64, 1), span_box.inline_fragments[0].y.toFloat());
}

test "layout: text-align inherits into a nested block" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .text_align = .center,
    });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    try child.setStyle(.{ .width = .{ .cells = 10 } });
    _ = try root.appendChild(child);
    const text = try doc.createText("abc");
    _ = try child.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    // 10-cell line, 3-cell text, centred by the inherited text-align.
    try std.testing.expectEqual(@as(f64, 3.5), boxRect(&tree, text).floatX());
}

test "layout: intrinsic cache invalidates after a retained subtree rebuild" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .display = .flex,
        .align_items = .flex_start,
    });
    doc.setRoot(root);

    const first = try testBox(&doc, root, .{});
    _ = try testText(&doc, first, "abc", .{});
    const second = try testBox(&doc, root, .{});
    const second_text = try testText(&doc, second, "de", .{});
    _ = try testText(&doc, second, "fg", .{});

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);
    try std.testing.expectEqual(@as(f64, 4), tree.find(second).?.rect.w.toFloat());

    // A retained row rebuild keeps the DOM nodes but replaces the boxes'
    // children and style. The ancestor flex container's cached max-content
    // width must be dropped, then re-solved through layoutSubtree.
    try second_text.setTextContent("defghi");
    _ = try tree.rebuildSubtree(root);
    const root_box = tree.find(root).?;
    try layoutSubtree(&tree, &doc, root_box);
    try std.testing.expectEqual(@as(f64, 8), tree.find(second).?.rect.w.toFloat());
}

test "layout: layoutSubtree marks a full rebuild when scratch crosses its budget" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 5 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 5 },
    });
    doc.setRoot(root);
    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
    });
    _ = try root.appendChild(line);
    _ = try line.appendChild(try doc.createText("hello"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);
    try std.testing.expect(!tree.needs_rebuild);

    tree.setLayoutScratchLimit(1);
    try layoutSubtree(&tree, &doc, tree.find(line).?);
    try std.testing.expect(tree.needs_rebuild);
    try std.testing.expect(tree.needs_layout);

    // The full rebuild + solve clears the flag and replaces scratch.
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);
    try std.testing.expect(!tree.needs_rebuild);
}

test "layout: a replaced image uses its intrinsic cell size" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    // Absolutely positioned with no width/height: a replaced box takes its
    // intrinsic size instead of filling the containing block.
    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 2 },
    });
    try img.setImage(.{ .image_id = 5, .width = 4, .height = 2 });
    _ = try root.appendChild(img);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    const rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 1), rect.floatX());
    try std.testing.expectEqual(@as(f64, 2), rect.floatY());
    try std.testing.expectEqual(@as(f64, 4), rect.floatW());
    try std.testing.expectEqual(@as(f64, 2), rect.floatH());
}

test "layout: an explicit width scales a replaced image's height" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 2 },
    });
    try img.setImage(.{ .image_id = 5, .width = 4, .height = 2 });
    _ = try root.appendChild(img);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // The intrinsic 2:1 ratio gives an auto height of one cell.
    const rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 2), rect.floatW());
    try std.testing.expectEqual(@as(f64, 1), rect.floatH());
}

test "layout: an explicit height scales a replaced image's width" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .height = .{ .cells = 1 },
    });
    try img.setImage(.{ .image_id = 5, .width = 4, .height = 2 });
    _ = try root.appendChild(img);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    const rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 2), rect.floatW());
    try std.testing.expectEqual(@as(f64, 1), rect.floatH());
}

test "layout: an inline image is atomic and raises the line box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{ .width = .{ .cells = 10 } });
    _ = try root.appendChild(line);

    const before = try doc.createText("aa");
    _ = try line.appendChild(before);
    const img = try doc.createElement(.img);
    try img.setImage(.{ .image_id = 5, .width = 4, .height = 2 });
    _ = try line.appendChild(img);
    const after = try doc.createText("bb");
    _ = try line.appendChild(after);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // The image is one atomic inline item on its own rows; the text on the
    // same line sits on the image's baseline row (its bottom edge).
    const image_rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 2), image_rect.floatX());
    try std.testing.expectEqual(@as(f64, 0), image_rect.floatY());
    try std.testing.expectEqual(@as(f64, 4), image_rect.floatW());
    try std.testing.expectEqual(@as(f64, 2), image_rect.floatH());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, before).floatY());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, after).floatY());
    try std.testing.expectEqual(@as(f64, 6), boxRect(&tree, after).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, line).floatH());
}

test "layout: inline image with a definite height shares the row with styled text" {
    var doc = try dom.Document.init(std.testing.allocator, .{ .cols = 12, .rows = 5 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("• "));
    const img = try doc.createElement(.img);
    try img.setImage(.{ .image_id = 5, .width = 8, .height = 4 });
    try img.setStyle(.{ .height = .{ .cells = 1 } });
    _ = try root.appendChild(img);
    _ = try root.appendChild(try doc.createText(" "));
    const link = try doc.createElement(.span);
    try link.setStyle(.{ .underline = true });
    _ = try link.appendChild(try doc.createText("Linux"));
    _ = try root.appendChild(link);
    const key = try doc.createText(" P");
    try key.setStyle(.{ .bold = true });
    _ = try root.appendChild(key);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, img).floatX());
    try std.testing.expectEqual(@as(f64, 2), boxRect(&tree, img).floatW());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, link).floatX());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, key).floatX());
    try std.testing.expectEqual(@as(f64, 0), boxRect(&tree, key).floatY());
}

test "layout: a narrow line scales an inline image to fit" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{ .width = .{ .cells = 3 } });
    _ = try root.appendChild(line);

    const img = try doc.createElement(.img);
    try img.setImage(.{ .image_id = 5, .width = 4, .height = 2 });
    _ = try line.appendChild(img);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // Shrink-to-fit caps the used width at the line width; the auto height
    // follows the intrinsic ratio.
    const rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 3), rect.floatW());
    try std.testing.expectEqual(@as(f64, 2), rect.floatH());
}

test "layout: a replaced image is capped to the placeholder grid" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 400, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setImage(.{ .image_id = 5, .width = 400, .height = 5 });
    _ = try root.appendChild(img);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();

    // The diacritic table addresses 297 cells; a larger placement cannot
    // address the image.
    const rect = boxRect(&tree, img);
    try std.testing.expectEqual(@as(f64, 297), rect.floatW());
    try std.testing.expectEqual(@as(f64, 5), rect.floatH());
}

test "layout: an image without content lays out its alt text" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{ .width = .{ .cells = 10 } });
    _ = try root.appendChild(line);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "logo");
    _ = try line.appendChild(img);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    // The alt fallback is one ownerless text box in the element box, and the
    // element takes the alt text's inline width.
    const img_box = tree.find(img).?;
    try std.testing.expect(tree.imageFor(img_box) == null);
    try std.testing.expectEqual(@as(usize, 1), img_box.childCount());
    const alt_box = img_box.firstChild().?;
    try std.testing.expectEqual(ui.box.Kind.text, alt_box.kind());
    try std.testing.expectEqualStrings("logo", alt_box.asTextConst().text);
    try std.testing.expect(alt_box.owner == null);
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, img).floatW());
    try std.testing.expectEqual(@as(f64, 1), boxRect(&tree, img).floatH());
}

test "layout: flex item translation preserves nested text fragments and percent-height child" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 10 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 40 },
        .height = .{ .cells = 10 },
        .display = .flex,
        .justify_content = .flex_end,
        .align_items = .center,
        .gap = .{ .column = 2 },
    });
    doc.setRoot(root);

    // Item 1: wrapped text translated to right/center by flex Pass 3.
    const item1 = try doc.createElement(.div);
    try item1.setStyle(.{ .width = .{ .cells = 10 } });
    const text_node = try doc.createText("hello world");
    _ = try item1.appendChild(text_node);
    _ = try root.appendChild(item1);

    // Item 2: auto height with a percent-height descendant (must re-layout
    // against definite stretched cross size rather than translating blindly).
    const item2 = try doc.createElement(.div);
    try item2.setStyle(.{ .width = .{ .cells = 10 }, .align_self = .stretch });
    const pct = try doc.createElement(.div);
    try pct.setStyle(.{ .height = .{ .percent = 50 }, .width = .{ .cells = 10 } });
    _ = try item2.appendChild(pct);
    _ = try root.appendChild(item2);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try layoutTree(&tree, &doc);

    // Total main = 10 + 2 + 10 = 22 -> flex_end starts at x = 40 - 22 = 18.
    try std.testing.expectEqual(@as(f64, 18), boxRect(&tree, item1).floatX());
    try std.testing.expectEqual(@as(f64, 4), boxRect(&tree, item1).floatY()); // (10 - 2) / 2
    const text_box = tree.find(text_node).?.asTextConst();
    try std.testing.expectEqual(@as(usize, 2), text_box.text_fragments.len);
    try std.testing.expectEqual(@as(f64, 18), text_box.text_fragments[0].x.toFloat());
    try std.testing.expectEqual(@as(f64, 4), text_box.text_fragments[0].y.toFloat());
    try std.testing.expectEqual(@as(f64, 18), text_box.text_fragments[1].x.toFloat());
    try std.testing.expectEqual(@as(f64, 5), text_box.text_fragments[1].y.toFloat());

    // Item 2 stretches to height 10, so its 50% child must resolve to height 5.
    try std.testing.expectEqual(@as(f64, 30), boxRect(&tree, item2).floatX());
    try std.testing.expectEqual(@as(f64, 10), boxRect(&tree, item2).floatH());
    try std.testing.expectEqual(@as(f64, 5), boxRect(&tree, pct).floatH());
}

test "layout: absolute inline boxes keep multiple styled text runs on one line" {
    const testing = std.testing;
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(root);
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    const matched = try doc.createText("Aud");
    try matched.setStyle(.{ .bold = true });
    _ = try span.appendChild(matched);
    _ = try span.appendChild(try doc.createText("ioDiagnostics.cs"));
    _ = try root.appendChild(span);

    try surface.paintFrame();
    const row = try surface.grid().rowText(testing.allocator, 0);
    defer testing.allocator.free(row);
    try testing.expectEqualStrings("AudioDiagnostics.cs", std.mem.trimEnd(u8, row, " "));
    // Out-of-flow boxes are blockified, as CSS Display requires.
    try testing.expectEqual(ui.Display.block, surface.box_tree.find(span).?.styleConst().display);
}

test "layout: fractional flex columns paint shared snapped edges without gaps" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .display = .flex,
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(row);
    const colors = [_]ui.Color{
        .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },
        .{ .r = 0, .g = 0, .b = 255 },
    };
    var children: [3]*dom.Node = undefined;
    for (colors, &children) |color, *child| {
        child.* = try testBox(doc, row, .{ .flex_grow = 1, .flex_basis = .{ .cells = 0 }, .background = color });
    }
    try surface.paintFrame();
    try std.testing.expectEqual(children[0].boundingRect().right(), children[1].boundingRect().x);
    try std.testing.expectEqual(children[1].boundingRect().right(), children[2].boundingRect().x);
    try std.testing.expectEqual(ui.LayoutUnit.fromInt(100), children[2].boundingRect().right());
    const grid = surface.grid();
    for (0..100) |col| {
        const index: usize = if (col < 33) 0 else if (col < 67) 1 else 2;
        try std.testing.expectEqual(ui.cell.packColor(colors[index]), grid.bg[grid.index(col, 0)]);
        try std.testing.expectEqual(children[index], (try surface.elementFromPoint(col, 0)).?);
    }
}

test "layout: a flex item max-content sums adjacent bare text runs" {
    const testing = std.testing;
    var surface = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .display = .flex,
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
    });
    _ = try root.appendChild(row);

    const star = try doc.createText("  ");
    try star.setStyle(.{ .white_space = .pre });
    _ = try row.appendChild(star);
    const label = try doc.createText("label");
    try label.setStyle(.{ .white_space = .pre });
    _ = try row.appendChild(label);

    try surface.paintFrame();
    const row_box = surface.box_tree.find(row).?;
    try testing.expectEqual(@as(usize, 1), row_box.childCount());
    const item = row_box.firstChild().?;
    try testing.expectEqual(ui.box.Kind.anonymous_flex_item, item.kind());
    // The bare text run is one inline formatting context inside the flex item.
    try testing.expectEqual(@as(usize, 1), item.childCount());
    try testing.expectEqual(ui.box.Kind.anonymous_inline, item.firstChild().?.kind());
    // The two runs form one seven-cell inline formatting context: the item
    // measures their sum and the block layout keeps them on one line.
    try testing.expectEqual(@as(f64, 7), item.rect.floatW());

    const line = try surface.grid().rowText(testing.allocator, 0);
    defer testing.allocator.free(line);
    try testing.expect(std.mem.indexOf(u8, line, "label") != null);
}

test "layout: block children reset an inline max-content run" {
    const testing = std.testing;
    var doc = try dom.Document.init(testing.allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const shrink = try doc.createElement(.div);
    try shrink.setStyle(.{ .display = .inline_block });
    _ = try root.appendChild(shrink);

    const first = try doc.createText("ab");
    try first.setStyle(.{ .white_space = .pre });
    _ = try shrink.appendChild(first);
    const block = try doc.createElement(.div);
    try block.setStyle(.{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    _ = try shrink.appendChild(block);
    const second = try doc.createText("cd");
    try second.setStyle(.{ .white_space = .pre });
    _ = try shrink.appendChild(second);

    var tree = try layoutDocument(&doc);
    defer tree.deinit();
    // The inline runs are two cells each; the block child is three. A block
    // child ends the run, so the shrink-to-fit width is max(2, 3, 2).
    try testing.expectEqual(@as(f64, 3), boxRect(&tree, shrink).floatW());
}

test "layout: native tables share columns, wrap cells and paint rules outside DOM text" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 16, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const table = try doc.createElement(.table);
    doc.setRoot(table);
    try table.setStyle(.{ .width = .{ .percent = 100 } });
    const head = try table.appendChild(try doc.createElement(.thead));
    const header = try head.appendChild(try doc.createElement(.tr));
    const title = try header.appendChild(try doc.createElement(.th));
    _ = try title.appendText("Item");
    _ = try (try header.appendChild(try doc.createElement(.th))).appendText("N");
    const body = try table.appendChild(try doc.createElement(.tbody));
    const row = try body.appendChild(try doc.createElement(.tr));
    const label = try row.appendChild(try doc.createElement(.td));
    _ = try label.appendText("alpha beta");
    const number = try row.appendChild(try doc.createElement(.td));
    _ = try number.appendText("2");
    try window.paintFrame();
    try expectListRow(&window, 0, "┌──────────┬───┐");
    try expectListRow(&window, 1, "│ Item     │ N │");
    try expectListRow(&window, 2, "├──────────┼───┤");
    try expectListRow(&window, 3, "│ alpha    │ 2 │");
    try expectListRow(&window, 4, "│ beta     │   │");
    try expectListRow(&window, 5, "└──────────┴───┘");
    try testing.expectEqual(number, (try window.elementFromPoint(13, 3)).?);
    try testing.expectEqual(number, (try window.elementFromPoint(14, 3)).?);
    const text = try table.textContentAlloc(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("ItemNalpha beta2", text);
    try label.setTextContent("x");
    try window.paintFrame();
    try testing.expectEqual(@as(usize, 5), table.boundingRect().h.snap());
}

test "layout: constrained tables interpolate columns between min and max content" {
    const testing = std.testing;
    var doc = try dom.Document.init(testing.allocator, .{ .cols = 52, .rows = 30 });
    defer doc.deinit();
    const table = try doc.createElement(.table);
    doc.setRoot(table);
    try table.setStyle(.{ .width = .{ .percent = 100 } });
    const head = try table.appendChild(try doc.createElement(.thead));
    const header = try head.appendChild(try doc.createElement(.tr));
    const first = try header.appendChild(try doc.createElement(.th));
    _ = try first.appendText("Tests");
    const second = try header.appendChild(try doc.createElement(.th));
    _ = try second.appendText("What they verify");
    const body = try table.appendChild(try doc.createElement(.tbody));
    const first_row = try body.appendChild(try doc.createElement(.tr));
    _ = try (try first_row.appendChild(try doc.createElement(.td))).appendText("Two-factor authentication");
    _ = try (try first_row.appendChild(try doc.createElement(.td))).appendText(
        "The enrolled agent reaches verification and signs in with a valid authenticator code.",
    );
    const second_row = try body.appendChild(try doc.createElement(.tr));
    _ = try (try second_row.appendChild(try doc.createElement(.td))).appendText("Password policy");
    _ = try (try second_row.appendChild(try doc.createElement(.td))).appendText(
        "Expiration, minimum length, weak and reused passwords, wrong-password rejection, lockout and administrator unlock in cleanup.",
    );
    var tree = try layoutDocument(&doc);
    defer tree.deinit();
    // The 45 content cells interpolate between 27 min-content cells (14 + 13)
    // and 150 max-content cells (25 + 125): the 18 extra cells split 2/16, so
    // the short column stays near its min-content width instead of taking an
    // equal half of the table.
    try testing.expectEqual(@as(usize, 16), tree.find(first).?.contentRect().w.snap());
    try testing.expectEqual(@as(usize, 29), tree.find(second).?.contentRect().w.snap());
}

test "layout: details toggle, quote bars and rules are generated by the UI" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 10, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const details = try doc.createElement(.details);
    doc.setRoot(details);
    const summary = try details.appendChild(try doc.createElement(.summary));
    _ = try summary.appendText("More");
    const quote = try details.appendChild(try doc.createElement(.blockquote));
    quote.setFocusable(true);
    _ = try quote.appendText("aa");
    _ = try quote.appendChild(try doc.createElement(.br));
    _ = try quote.appendText("bb");
    _ = try details.appendChild(try doc.createElement(.hr));
    try window.paintFrame();
    try testing.expect(!doc.focus(quote));
    try expectListRow(&window, 0, "▸ More");
    try expectListRow(&window, 1, "");
    var click = ui.MouseEvent{ .kind = .click, .button = .left };
    doc.dispatchMouse(summary, &click);
    try window.paintFrame();
    try expectListRow(&window, 0, "▾ More");
    try expectListRow(&window, 1, "│ aa");
    try expectListRow(&window, 2, "│ bb");
    try expectListRow(&window, 3, "──────────");
    try testing.expect(doc.focus(quote));
    try testing.expect(doc.focus(summary));
    click = .{ .kind = .click, .button = .left };
    doc.dispatchMouse(summary, &click);
    try window.paintFrame();
    try expectListRow(&window, 0, "▸ More");
    try expectListRow(&window, 1, "");
    try testing.expect(!doc.focus(quote));
}

test "layout: flex wrapping definite-height items, percent-height children, baseline and replaced image" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 12 });
    defer window.deinit();
    const doc = window.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .cells = 20 },
        .height = .{ .cells = 12 },
        .display = .flex,
        .flex_wrap = .wrap,
        .align_content = .flex_start,
        .align_items = .stretch,
    });
    doc.setRoot(root);

    // Card 1: definite width & height with a 50% height child
    const card1 = try root.appendChild(try doc.createElement(.div));
    try card1.setStyle(.{ .width = .{ .cells = 10 }, .height = .{ .cells = 4 } });
    const inner_pct = try card1.appendChild(try doc.createElement(.div));
    try inner_pct.setStyle(.{ .height = .{ .percent = 50 } });
    _ = try inner_pct.appendText("half");

    // Card 2: definite height with align-self: baseline + padding_top
    const card2 = try root.appendChild(try doc.createElement(.div));
    try card2.setStyle(.{
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
        .padding = .{ .top = 2 },
        .align_self = .baseline,
    });
    _ = try card2.appendText("base");

    // Card 3 (wraps to row 2): replaced image with definite height and auto width
    const img = try root.appendChild(try doc.createElement(.img));
    try img.setImage(.{ .image_id = 1, .width = 4, .height = 2 });
    try img.setStyle(.{ .height = .{ .cells = 4 } });

    try window.paintFrame();

    try testing.expectEqual(@as(f64, 0), card1.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 0), card1.boundingRect().y.toFloat());
    try testing.expectEqual(@as(f64, 10), card1.boundingRect().w.toFloat());
    try testing.expectEqual(@as(f64, 4), card1.boundingRect().h.toFloat());
    try testing.expectEqual(@as(f64, 2), inner_pct.boundingRect().h.toFloat());

    try testing.expectEqual(@as(f64, 10), card2.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 5), card2.boundingRect().h.toFloat());

    // Row 2 starts below max(card1=4, card2=5) = 5; image aspect ratio scales 4x2 -> 8x4
    try testing.expectEqual(@as(f64, 0), img.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 5), img.boundingRect().y.toFloat());
    try testing.expectEqual(@as(f64, 8), img.boundingRect().w.toFloat());
    try testing.expectEqual(@as(f64, 4), img.boundingRect().h.toFloat());
}

test "layout: flex column nowrap and wrap with definite width, stretch, min/max-width and auto margins" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 10 });
    defer window.deinit();
    const doc = window.document();

    const col = try doc.createElement(.div);
    try col.setStyle(.{
        .width = .{ .cells = 20 },
        .height = .{ .cells = 10 },
        .display = .flex,
        .flex_direction = .column,
    });
    doc.setRoot(col);

    // Stretched auto-width child clamped by max_width
    const stretched = try col.appendChild(try doc.createElement(.div));
    try stretched.setStyle(.{ .height = .{ .cells = 2 }, .max_width = .{ .cells = 12 } });
    _ = try stretched.appendText("clamped");

    // Definite-width child centered via horizontal auto margins
    const centered = try col.appendChild(try doc.createElement(.div));
    try centered.setStyle(.{
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .margin = .{ .left = .auto, .right = .auto },
    });
    _ = try centered.appendText("mid");

    // Stretched flex-grow child whose final height differs from Pass 1 content height
    const grown = try col.appendChild(try doc.createElement(.div));
    try grown.setStyle(.{ .flex_grow = 1 });
    _ = try grown.appendText("grow");

    try window.paintFrame();

    try testing.expectEqual(@as(f64, 12), stretched.boundingRect().w.toFloat());
    try testing.expectEqual(@as(f64, 2), stretched.boundingRect().h.toFloat());
    try testing.expectEqual(@as(f64, 6), centered.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 8), centered.boundingRect().w.toFloat());
    try testing.expectEqual(@as(f64, 20), grown.boundingRect().w.toFloat());
    try testing.expectEqual(@as(f64, 6), grown.boundingRect().h.toFloat());
}

test "layout: out-of-flow boxes inside display:contents, addSubtree and rebuildSubtree" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 10 });
    defer window.deinit();
    const doc = window.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .relative, .width = .{ .cells = 20 }, .height = .{ .cells = 10 } });
    doc.setRoot(root);

    // Case 1: absolute child promoted through display:contents
    const wrapper = try root.appendChild(try doc.createElement(.div));
    try wrapper.setStyle(.{ .display = .contents });
    const badge = try wrapper.appendChild(try doc.createElement(.div));
    try badge.setStyle(.{ .position = .absolute, .left = .{ .cells = 5 }, .top = .{ .cells = 3 }, .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    _ = try badge.appendText("ok");

    // Case 2: static branch that later gains an absolute child via addSubtree / rebuildSubtree
    const branch = try root.appendChild(try doc.createElement(.div));
    try branch.setStyle(.{ .width = .{ .cells = 20 }, .height = .{ .cells = 4 } });
    const leaf = try branch.appendChild(try doc.createElement(.div));
    try leaf.setStyle(.{ .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });

    try window.paintFrame();
    try testing.expectEqual(@as(f64, 5), badge.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 3), badge.boundingRect().y.toFloat());

    // Mutate leaf from static -> absolute via incremental rebuildSubtree
    window.box_tree.setAutoInvalidate(false);
    try leaf.setStyle(.{ .position = .absolute, .left = .{ .cells = 9 }, .top = .{ .cells = 6 }, .width = .{ .cells = 3 }, .height = .{ .cells = 1 } });
    _ = try window.box_tree.rebuildSubtree(leaf);
    window.box_tree.needs_layout = true;
    try window.paintFrame();
    try testing.expectEqual(@as(f64, 9), leaf.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 6), leaf.boundingRect().y.toFloat());

    // Append a new absolute node via addSubtree under a previously static container
    const added = try doc.createElement(.div);
    try added.setStyle(.{ .position = .absolute, .left = .{ .cells = 12 }, .top = .{ .cells = 7 }, .width = .{ .cells = 5 }, .height = .{ .cells = 1 } });
    _ = try branch.appendChild(added);
    _ = try window.box_tree.addSubtree(added);
    window.box_tree.needs_layout = true;
    try window.paintFrame();
    try testing.expectEqual(@as(f64, 12), added.boundingRect().x.toFloat());
    try testing.expectEqual(@as(f64, 7), added.boundingRect().y.toFloat());
}

test "layout: nested multi-line inline elements produce exact fragment rects alongside many siblings" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 14, .rows = 10 });
    defer window.deinit();
    const doc = window.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .cells = 14 }, .white_space = .normal });
    doc.setRoot(root);

    // 10 flat sibling spans on line 1 (exceeds the old >8 hash-map threshold)
    for (0..10) |_| {
        const s = try root.appendChild(try doc.createElement(.span));
        _ = try s.appendText("x");
    }
    _ = try root.appendText(" ");

    // Nested multi-line inline element: <span>aa <b>bb cc dd</b> ee</span>
    const outer = try root.appendChild(try doc.createElement(.span));
    _ = try outer.appendText("aa ");
    const inner = try outer.appendChild(try doc.createElement(.span));
    _ = try inner.appendText("bb cc dd");
    _ = try outer.appendText(" ee");

    try window.paintFrame();

    const outer_box = window.box_tree.find(outer).?.asElementConst();
    const inner_box = window.box_tree.find(inner).?.asElementConst();
    // Line 0: "xxxxxxxxxx aa" (outer fragment x=11..13, y=0)
    // Line 1: "bb cc dd ee"   (outer fragment x=0..11, y=1; inner fragment x=0..8, y=1)
    try testing.expectEqual(@as(usize, 2), outer_box.inline_fragments.len);
    try testing.expectEqual(@as(f64, 11), outer_box.inline_fragments[0].x.toFloat());
    try testing.expectEqual(@as(f64, 2), outer_box.inline_fragments[0].w.toFloat());
    try testing.expectEqual(@as(f64, 0), outer_box.inline_fragments[0].y.toFloat());
    try testing.expectEqual(@as(f64, 0), outer_box.inline_fragments[1].x.toFloat());
    try testing.expectEqual(@as(f64, 11), outer_box.inline_fragments[1].w.toFloat());
    try testing.expectEqual(@as(f64, 1), outer_box.inline_fragments[1].y.toFloat());

    try testing.expectEqual(@as(usize, 1), inner_box.inline_fragments.len);
    try testing.expectEqual(@as(f64, 0), inner_box.inline_fragments[0].x.toFloat());
    try testing.expectEqual(@as(f64, 8), inner_box.inline_fragments[0].w.toFloat());
    try testing.expectEqual(@as(f64, 1), inner_box.inline_fragments[0].y.toFloat());
}
