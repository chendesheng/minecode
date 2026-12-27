const std = @import("std");
const ui = @import("ui");
const box = ui.box;
const cell = ui.cell;
const cell_border = ui.cell_border;
const dom = ui.dom;
const layout = ui.layout;
const style_mod = ui.style;
const CellGrid = cell.CellGrid;
const Rect = style_mod.Rect;
const paintDocument = ui.paint.paintDocument;
const paintTree = ui.paint.paintTree;
const drawText = ui.paint.drawText;

fn measureCodepoint(cp: u21) u2 {
    return if (cp == 0x4e2d) 2 else 1;
}

test "paint: text and backgrounds" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = .{ .r = 1, .g = 2, .b = 3 },
    });
    doc.setRoot(root);

    const text = try doc.createText("hi");
    try text.setStyle(.{ .color = .{ .r = 10, .g = 20, .b = 30 }, .bold = true });
    _ = try root.appendChild(text);

    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("hi      ", row);
    try std.testing.expectEqual(@as(u32, 'h'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'i'), grid.cluster[1]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 10, .g = 20, .b = 30 }), grid.fg[0]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 1, .g = 2, .b = 3 }), grid.bg[0]);
    try std.testing.expect((grid.attrs[0] & cell.Attr.bold) != 0);
    try std.testing.expectEqual(cell.packColor(.{ .r = 1, .g = 2, .b = 3 }), grid.bg[7]);
}

test "paint: diagonal background respects clipping, existing color and foreground content" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 3 });
    defer doc.deinit();
    const bg: ui.Color = .{ .r = 18, .g = 20, .b = 22 };
    const fg: ui.Color = .{ .r = 55, .g = 60, .b = 65 };
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .cells = 6 }, .height = .{ .cells = 2 }, .overflow = .hidden, .background = bg });
    doc.setRoot(root);
    const panel = try doc.createElement(.div);
    try panel.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 10000 },
        .color = fg,
        .background_pattern = .diagonal,
        .border = .{ .left = 1 },
    });
    _ = try root.appendChild(panel);
    _ = try panel.appendChild(try doc.createText("x"));
    var grid = try CellGrid.init(allocator, 8, 3);
    defer grid.deinit();
    try paintDocument(&doc, &grid);
    for ([_][]const u8{ " │x╱╱╱", " │╱╱╱╱", "" }, 0..) |expected, y| {
        const row = try grid.rowText(allocator, y);
        defer allocator.free(row);
        try std.testing.expectEqualStrings(expected, row);
    }
    try std.testing.expectEqual(cell.packColor(fg), grid.fg[grid.index(4, 1)]);
    try std.testing.expectEqual(cell.packColor(bg), grid.bg[grid.index(4, 1)]);
}

test "paint: clipping by a widths box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try root.appendChild(line);

    const text = try doc.createText("abcdef");
    _ = try line.appendChild(text);

    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("abc", row);
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[3]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[4]);
}

test "paint: wide glyph writes a continuation cell" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{
        .cols = 6,
        .rows = 1,
        .measure_width = measureCodepoint,
    });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const text = try doc.createText("中x");
    _ = try root.appendChild(text);

    var grid = try CellGrid.init(allocator, 6, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 0x4e2d), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[2]);

    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("中x", row);
}

test "paint: drawText clips negative rows after rounding to cell coordinates" {
    const t = std.testing;
    var doc = try dom.Document.init(t.allocator, .{ .cols = 8, .rows = 1 });
    defer doc.deinit();
    var grid = try CellGrid.init(t.allocator, 8, 1);
    defer grid.deinit();
    const clip = Rect.fromFloats(0, 0, 8, 1);
    drawText(&doc, &grid, "中", 0, -0.75, .{}, false, clip);
    try t.expectEqual(0, grid.cluster[0]);
    drawText(&doc, &grid, "A", 0, -0.5, .{}, false, clip);
    try t.expectEqual(@as(u32, 'A'), grid.cluster[0]);
}

test "paint: drawText clips ASCII runs at negative x and the clip edges" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{
        .cols = 8,
        .rows = 2,
        .measure_width = measureCodepoint,
    });
    defer doc.deinit();
    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();

    const red = cell.packColor(.{ .r = 200, .g = 10, .b = 10 });
    const blue = cell.packColor(.{ .r = 10, .g = 10, .b = 200 });
    const full = ui.Rect.fromFloats(0, 0, 8, 1);

    // Negative x keeps the measured width: the first two glyphs are clipped,
    // not collapsed into column zero.
    drawText(&doc, &grid, "abcdef", -2, 0, .{ .fg = red }, false, full);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[3]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[4]);
    try std.testing.expectEqual(red, grid.fg[3]);

    // The run is clipped once at both edges of a narrower clip rectangle.
    grid.clear();
    drawText(&doc, &grid, "abcdef", 0, 0, .{}, false, ui.Rect.fromFloats(2, 0, 3, 1));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[2]);
    try std.testing.expectEqual(@as(u32, 'd'), grid.cluster[3]);
    try std.testing.expectEqual(@as(u32, 'e'), grid.cluster[4]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[5]);

    // Negative x combined with a clip that starts mid-run.
    grid.clear();
    drawText(&doc, &grid, "abcdef", -3, 0, .{}, false, ui.Rect.fromFloats(1, 0, 3, 1));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'e'), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[2]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[3]);

    // A wide glyph writes its empty continuation cell; a clip that cuts the
    // pair drops the whole glyph, like the old per-codepoint path.
    grid.clear();
    drawText(&doc, &grid, "中x", 0, 0, .{}, false, full);
    try std.testing.expectEqual(@as(u32, 0x4e2d), grid.cluster[0]);
    try std.testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[1]);
    try std.testing.expectEqual(@as(usize, 0), grid.widthAt(1, 0));
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[2]);
    grid.clear();
    drawText(&doc, &grid, "中x", 0, 0, .{}, false, ui.Rect.fromFloats(0, 0, 1, 1));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[2]);

    // Tabs expand to the next stop and are written as one background-preserving
    // span; a tab that starts before the clip only writes its visible part.
    grid.clear();
    drawText(&doc, &grid, "a\tb", 0, 0, .{}, false, full);
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[3]);
    try std.testing.expectEqual(@as(u32, 'b'), grid.cluster[4]);
    grid.clear();
    drawText(&doc, &grid, "x\ty", -2, 0, .{}, false, full);
    try std.testing.expectEqual(@as(u32, 'y'), grid.cluster[0]);

    // keep_background reads the destination background before writing, for a
    // whole ASCII run as well.
    grid.clear();
    grid.bg[grid.index(0, 1)] = blue;
    grid.bg[grid.index(1, 1)] = blue;
    const row1_clip = ui.Rect.fromFloats(0, 1, 8, 1);
    drawText(&doc, &grid, "ab", 0, 1, .{ .fg = red, .bg = red }, true, row1_clip);
    try std.testing.expectEqual(blue, grid.bg[grid.index(0, 1)]);
    try std.testing.expectEqual(blue, grid.bg[grid.index(1, 1)]);
    try std.testing.expectEqual(red, grid.fg[grid.index(0, 1)]);
    drawText(&doc, &grid, "cd", 2, 1, .{ .fg = red, .bg = red }, false, row1_clip);
    try std.testing.expectEqual(red, grid.bg[grid.index(2, 1)]);
}

test "paint: border box and box-drawing glyphs" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 9, .rows = 6 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
        .border_color = .{ .r = 200, .g = 200, .b = 200 },
    });
    doc.setRoot(root);

    var grid = try CellGrid.init(allocator, 9, 6);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    // Border box: 3 + 2 padding + 2 border = 7 columns, 1 + 2 + 2 = 5 rows.
    try std.testing.expectEqual(@as(u32, '┌'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, '┐'), grid.cluster[6]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[1 * 9]);
    try std.testing.expectEqual(@as(u32, '└'), grid.cluster[4 * 9]);
    try std.testing.expectEqual(@as(u32, '┘'), grid.cluster[4 * 9 + 6]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 200, .g = 200, .b = 200 }), grid.fg[0]);
}

test "paint: box-drawing borders clip at the snapped boundary" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 3 },
        .overflow = .hidden,
    });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    const child_style: style_mod.Style = .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 7 },
        .height = .{ .cells = 1 },
        .border = style_mod.EdgeDecl.all(1),
        .border_color = .{ .r = 200, .g = 200, .b = 200 },
    };
    try child.setStyle(child_style);
    _ = try root.appendChild(child);

    var grid = try CellGrid.init(allocator, 10, 3);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    // The top-left corner is inside the clip; the dashes are cut at x = 7,
    // the exclusive right edge.
    try std.testing.expectEqual(@as(u32, '┌'), grid.cluster[grid.index(2, 0)]);
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[grid.index(3, 0)]);
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[grid.index(6, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(7, 0)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(2, 1)]);
    try std.testing.expectEqual(@as(u32, '└'), grid.cluster[grid.index(2, 2)]);
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[grid.index(6, 2)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(7, 2)]);
    // The right edge at x = 10 is outside the grid and the clip.
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(9, 1)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(9, 2)]);

    // A box whose left corner sits left of the clip starts with a dash at the
    // clip's inclusive left edge; its corner glyph is dropped.
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = -2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 7 },
        .height = .{ .cells = 1 },
        .border = style_mod.EdgeDecl.all(1),
        .border_color = .{ .r = 200, .g = 200, .b = 200 },
    });
    var clipped = try CellGrid.init(allocator, 10, 3);
    defer clipped.deinit();
    try paintDocument(&doc, &clipped);
    try std.testing.expectEqual(@as(u32, '─'), clipped.cluster[clipped.index(2, 0)]);
    try std.testing.expectEqual(@as(u32, '─'), clipped.cluster[clipped.index(6, 0)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.cluster[clipped.index(7, 0)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.cluster[clipped.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.cluster[clipped.index(1, 1)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.cluster[clipped.index(2, 1)]);
}

test "paint: cell borders are attributes on the box edge, not glyphs" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .border = style_mod.EdgeDecl.all(1),
        .border_color = .{ .r = 200, .g = 100, .b = 50 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("abc"));

    var tree = try box.BoxTree.init(allocator);
    defer tree.deinit();
    tree.cell_borders = true;
    try tree.rebuild(&doc);
    try layout.layoutTree(&tree, &doc);

    var grid = try CellGrid.init(allocator, 6, 3);
    defer grid.deinit();
    try paintTree(&tree, &doc, &grid);

    // The border consumes no cells: the 3x1 content box is the whole border box.
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'b'), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[2]);

    const corner = grid.borderSetAt(0, 0);
    var mask: u12 = 0;
    for (corner.groups[0..corner.count]) |group| mask |= group.mask;
    try std.testing.expectEqual(cell_border.Segment.top | cell_border.Segment.bottom | cell_border.Segment.left, mask);
    for (corner.groups[0..corner.count]) |group| {
        try std.testing.expect(group.stroke.color.eql(.{ .rgb = .{ .r = 200, .g = 100, .b = 50 } }));
        try std.testing.expectEqual(cell_border.Placement.centered, group.stroke.placement);
    }
}

test "paint: transparent text keeps the background underneath it" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();

    const dark = style_mod.Color{ .r = 1, .g = 2, .b = 3 };
    const panel_fill = style_mod.Color{ .r = 10, .g = 20, .b = 30 };
    const explicit = style_mod.Color{ .r = 40, .g = 50, .b = 60 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = dark,
    });
    doc.setRoot(root);

    // The panel is painted first; the labels are later siblings and overlap it
    // without a background of their own, like the layout example.
    _ = try commonBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .background = panel_fill,
    });

    const first = try commonBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
    });
    const plain = try doc.createText("hi");
    try plain.setStyle(.{ .color = .{ .r = 255, .g = 255, .b = 255 } });
    _ = try first.appendChild(plain);

    const second = try commonBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
    });
    const filled = try doc.createText("xx");
    try filled.setStyle(.{ .background = explicit });
    _ = try second.appendChild(filled);

    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(cell.packColor(panel_fill), grid.bg[0]);
    try std.testing.expectEqual(@as(u32, 'h'), grid.cluster[0]);
    try std.testing.expectEqual(cell.packColor(explicit), grid.bg[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[grid.index(0, 1)]);
}

test "paint: visibility hidden keeps the box but skips its own paint" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 2 },
        .background = .{ .r = 10, .g = 20, .b = 30 },
    });
    doc.setRoot(root);

    const hidden = try commonBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .background = .{ .r = 200, .g = 0, .b = 0 },
        .visibility = .hidden,
    });
    _ = try hidden.appendChild(try doc.createText("xx"));

    // A descendant may opt back in, as the CSS property allows.
    const shown = try commonBox(&doc, hidden, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .visibility = .visible,
    });
    _ = try shown.appendChild(try doc.createText("o"));

    var grid = try CellGrid.init(allocator, 6, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    // The hidden box paints no background and no text of its own. The root's
    // background fills the covered cells with spaces.
    try std.testing.expectEqual(cell.packColor(.{ .r = 10, .g = 20, .b = 30 }), grid.bg[0]);
    try std.testing.expect(grid.cluster[1] != 'x');
    // The explicitly visible child still paints.
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[0]);
}

test "paint: ancestor hover visibility reveals a hidden descendant" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    const row = try commonBox(&doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
    });
    try row.setHoverStyle(.{ .visibility = .visible });
    const icon = try commonBox(&doc, row, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .visibility = .hidden,
    });
    _ = try icon.appendChild(try doc.createText("\u{25BE}"));

    var grid = try CellGrid.init(allocator, 6, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);

    // The hover declaration wins over the child's own hidden declaration.
    try std.testing.expect(doc.setHoverTarget(row));
    grid.clear();
    try paintDocument(&doc, &grid);
    try std.testing.expectEqual(@as(u32, 0x25BE), grid.cluster[0]);

    try std.testing.expect(doc.clearHover());
    grid.clear();
    try paintDocument(&doc, &grid);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);
}

fn commonBox(doc: *dom.Document, parent: *dom.Node, style: style_mod.Style) !*dom.Node {
    const node = try doc.createElement(.div);
    try node.setStyle(style);
    _ = try parent.appendChild(node);
    return node;
}

test "paint: overflow hidden clips text and absolute children to the padding box" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 14, .rows = 5 });
    defer doc.deinit();

    const child_fill = style_mod.Color{ .r = 60, .g = 86, .b = 130 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const container = try doc.createElement(.div);
    try container.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
        .overflow = .hidden,
    });
    _ = try root.appendChild(container);
    _ = try container.appendChild(try doc.createText("overflowing"));

    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 4 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
        .background = child_fill,
    });
    _ = try container.appendChild(child);
    _ = try child.appendChild(try doc.createText("childtext"));

    var grid = try CellGrid.init(allocator, 14, 5);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    // The text starts in the container's content box at (3, 2), but is cut at
    // the padding edge x=10; the right border at x=10 still paints.
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[grid.index(3, 2)]);
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[grid.index(9, 2)]);
    try std.testing.expect(grid.cluster[grid.index(11, 2)] == 0);
    // The absolute child starts at (6, 1) and is clipped at the same edge.
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(6, 1)]);
    try std.testing.expect(grid.cluster[grid.index(10, 1)] != 't');
    try std.testing.expect(grid.cluster[grid.index(11, 1)] == 0);
    // Its background is clipped with it: neither the border cell nor the
    // gutter past the padding edge keeps the child's fill.
    try std.testing.expectEqual(cell.packColor(child_fill), grid.bg[grid.index(6, 1)]);
    try std.testing.expectEqual(cell.packColor(child_fill), grid.bg[grid.index(9, 1)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(10, 1)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(11, 1)]);

    // `clip` cuts the same padding box as `hidden`.
    try container.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
        .overflow = .clip,
    });
    var clipped = try CellGrid.init(allocator, 14, 5);
    defer clipped.deinit();
    try paintDocument(&doc, &clipped);
    try std.testing.expectEqual(cell.packColor(child_fill), clipped.bg[clipped.index(9, 1)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.bg[clipped.index(10, 1)]);
    try std.testing.expectEqual(@as(u32, 0), clipped.bg[clipped.index(11, 1)]);

    // With overflow visible the child paints past the border and padding.
    try container.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .padding = style_mod.EdgeDecl.all(1),
        .border = style_mod.EdgeDecl.all(1),
        .overflow = .visible,
    });
    var visible = try CellGrid.init(allocator, 14, 5);
    defer visible.deinit();
    try paintDocument(&doc, &visible);
    try std.testing.expectEqual(@as(u32, 't'), visible.cluster[visible.index(11, 1)]);
    try std.testing.expectEqual(cell.packColor(child_fill), visible.bg[visible.index(11, 1)]);
}

test "paint: flex row items and gaps" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .display = .flex,
        .gap = .{ .column = 1 },
    });
    doc.setRoot(root);

    const first = try commonBox(&doc, root, .{
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .background = .{ .r = 10, .g = 20, .b = 30 },
    });
    _ = try first.appendChild(try doc.createText("a"));

    const second = try commonBox(&doc, root, .{
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .background = .{ .r = 40, .g = 50, .b = 60 },
    });
    _ = try second.appendChild(try doc.createText("b"));

    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(4, 0)]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 10, .g = 20, .b = 30 }), grid.bg[0]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 40, .g = 50, .b = 60 }), grid.bg[grid.index(4, 0)]);
    // The one-column gap keeps the root background.
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(3, 0)]);
}

test "paint: multiple text nodes keep their own positions" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 1 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
    });
    doc.setRoot(root);
    const a = try doc.createText("hi");
    _ = try root.appendChild(a);
    const b = try doc.createText(" ");
    try b.setStyle(.{ .reverse = true });
    _ = try root.appendChild(b);
    var grid = try CellGrid.init(allocator, 6, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("hi ", row);
}

test "paint: wrapped text paints every line" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);
    const line = try doc.createElement(.div);
    try line.setStyle(.{ .width = .{ .cells = 5 } });
    _ = try root.appendChild(line);
    _ = try line.appendChild(try doc.createText("one two three"));

    var grid = try CellGrid.init(allocator, 8, 3);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const first = try grid.rowText(allocator, 0);
    defer allocator.free(first);
    const second = try grid.rowText(allocator, 1);
    defer allocator.free(second);
    const third = try grid.rowText(allocator, 2);
    defer allocator.free(third);
    try std.testing.expectEqualStrings("one", first);
    try std.testing.expectEqualStrings("two", second);
    try std.testing.expectEqualStrings("three", third);
}

test "paint: inline element background follows each fragment" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 5 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("foo "));

    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .display = .inline_,
        .background = .{ .r = 40, .g = 50, .b = 60 },
    });
    _ = try root.appendChild(span);
    _ = try span.appendChild(try doc.createText("bar baz"));
    _ = try root.appendChild(try doc.createText(" qux"));

    var grid = try CellGrid.init(allocator, 10, 4);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const fill = cell.packColor(.{ .r = 40, .g = 50, .b = 60 });
    try std.testing.expectEqual(fill, grid.bg[grid.index(0, 1)]);
    try std.testing.expectEqual(fill, grid.bg[grid.index(0, 2)]);
    try std.testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 2)]);
}

test "paint: overflow hidden clips wrapped continuation lines" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 6 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);
    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try root.appendChild(line);
    _ = try line.appendChild(try doc.createText("one two three"));

    var grid = try CellGrid.init(allocator, 6, 3);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const first = try grid.rowText(allocator, 0);
    defer allocator.free(first);
    const second = try grid.rowText(allocator, 1);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("one", first);
    try std.testing.expectEqualStrings("", second);
}

test "paint: underline styles reach the cell attributes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 } });
    doc.setRoot(root);
    const text = try doc.createText("abc");
    try text.setStyle(.{ .underline = true, .underline_style = .dotted });
    _ = try root.appendChild(text);

    var grid = try CellGrid.init(allocator, 6, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    var col: usize = 0;
    while (col < 3) : (col += 1) {
        const attrs = grid.attrs[grid.index(col, 0)];
        try std.testing.expect((attrs & cell.Attr.underline) != 0);
        try std.testing.expectEqual(ui.style.UnderlineStyle.dotted, cell.underlineStyleOf(attrs));
    }
}

test "paint: underline color reaches the cell independently of foreground" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 4, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .width = .{ .percent = 100 } });
    doc.setRoot(root);
    const text = try doc.createText("ab");
    const paint = try doc.internPaint(.{
        .color = .{ .r = 10, .g = 20, .b = 30 },
        .underline = true,
        .underline_style = .curly,
        .underline_color = .{ .r = 241, .g = 76, .b = 76 },
    });
    text.setPaintRef(paint);
    _ = try root.appendChild(text);

    var grid = try CellGrid.init(allocator, 4, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    for (0..2) |col| {
        const index = grid.index(col, 0);
        try std.testing.expectEqual(cell.packColor(.{ .r = 10, .g = 20, .b = 30 }), grid.fg[index]);
        try std.testing.expectEqual(cell.packColor(.{ .r = 241, .g = 76, .b = 76 }), grid.underline_fg[index]);
        try std.testing.expectEqual(ui.UnderlineStyle.curly, cell.underlineStyleOf(grid.attrs[index]));
    }
}

test "paint: class cascade inherits color and an explicit false clears bold" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const Class = enum(u16) { panel, selected };
    _ = try doc.registerSheet(.{ .styles = &.{
        .{ .color = .{ .r = 200, .g = 20, .b = 20 }, .bold = true },
        .{ .background = .{ .r = 0, .g = 0, .b = 100 }, .bold = false },
    } });

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 1 },
    });
    try root.setClasses(&.{ Class.panel, Class.selected });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("hi"));

    var grid = try CellGrid.init(allocator, 10, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(cell.packColor(.{ .r = 200, .g = 20, .b = 20 }), grid.fg[grid.index(0, 0)]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 0, .g = 0, .b = 100 }), grid.bg[grid.index(0, 0)]);
    try std.testing.expect((grid.attrs[grid.index(0, 0)] & cell.Attr.bold) == 0);
}

test "paint: a replaced image paints placeholder cells with the image id" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();

    const background = ui.Color{ .r = 1, .g = 2, .b = 3 };
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .background = background,
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
    });
    try img.setImage(.{ .image_id = 0x123456, .width = 3, .height = 2 });
    _ = try root.appendChild(img);

    var grid = try CellGrid.init(allocator, 8, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    var buffer: [12]u8 = undefined;
    var row: usize = 0;
    while (row < 2) : (row += 1) {
        var col: usize = 0;
        while (col < 3) : (col += 1) {
            const index = grid.index(1 + col, row);
            try std.testing.expectEqual(@as(u32, ui.image.placeholder_codepoint), grid.cluster[index]);
            try std.testing.expectEqual(@as(u32, 0x123456), grid.fg[index] & 0xFFFFFF);
            try std.testing.expectEqual(cell.packColor(background), grid.bg[index]);
            try std.testing.expectEqualStrings(ui.image.placeholderText(&buffer, row, col), grid.graphemeAt(1 + col, row));
        }
    }

    // Cells outside the image keep the root's background fill, not a
    // placeholder.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 0), grid.fg[0]);
    try std.testing.expectEqual(cell.packColor(background), grid.bg[0]);
}

test "paint: a clipped image keeps its image row and column indices" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 6 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    // Scrolled one row up: grid row 0 shows image row 1.
    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = -1 },
    });
    try img.setImage(.{ .image_id = 7, .width = 2, .height = 2 });
    _ = try root.appendChild(img);

    var grid = try CellGrid.init(allocator, 6, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    var buffer: [12]u8 = undefined;
    try std.testing.expectEqualStrings(ui.image.placeholderText(&buffer, 1, 0), grid.graphemeAt(0, 0));
    try std.testing.expectEqualStrings(ui.image.placeholderText(&buffer, 1, 1), grid.graphemeAt(1, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 7), grid.fg[grid.index(1, 0)] & 0xFFFFFF);
}

test "paint: an overflow clip truncates a replaced image" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 3 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    const clip_box = try doc.createElement(.div);
    try clip_box.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try root.appendChild(clip_box);

    // Explicitly sized so the clipping box, not shrink-to-fit, decides the
    // image's size.
    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 2 },
    });
    try img.setImage(.{ .image_id = 9, .width = 4, .height = 2 });
    _ = try clip_box.appendChild(img);

    var grid = try CellGrid.init(allocator, 8, 3);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    var buffer: [12]u8 = undefined;
    try std.testing.expectEqualStrings(ui.image.placeholderText(&buffer, 0, 0), grid.graphemeAt(1, 0));
    try std.testing.expectEqualStrings(ui.image.placeholderText(&buffer, 0, 1), grid.graphemeAt(2, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(3, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(4, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(1, 1)]);
}

test "paint: an image without content paints its alt text" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 8 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setAttribute("alt", "logo");
    _ = try root.appendChild(img);

    var grid = try CellGrid.init(allocator, 8, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("logo", row);
}

test "paint: a hidden replaced image paints nothing" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 4, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 4 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setStyle(.{ .visibility = .hidden });
    try img.setImage(.{ .image_id = 3, .width = 2, .height = 2 });
    _ = try root.appendChild(img);

    var grid = try CellGrid.init(allocator, 4, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 0), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 0), grid.fg[0]);
}

test "paint: an out-of-flow child of an empty box still paints" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .cells = 6 },
        .height = .{ .cells = 2 },
    });
    doc.setRoot(root);

    // The parent has no in-flow content, so its auto height is zero; the
    // absolutely positioned child escapes it and must still paint.
    const empty = try doc.createElement(.div);
    _ = try root.appendChild(empty);

    const child = try doc.createElement(.div);
    try child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .background = .{ .r = 4, .g = 5, .b = 6 },
    });
    _ = try empty.appendChild(child);

    var grid = try CellGrid.init(allocator, 6, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    const filled = cell.packColor(.{ .r = 4, .g = 5, .b = 6 });
    try std.testing.expectEqual(filled, grid.bg[grid.index(1, 0)]);
    try std.testing.expectEqual(filled, grid.bg[grid.index(2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(3, 0)]);
}

test "paint: default measure paints a CJK glyph as a wide cell" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("中x"));

    var grid = try CellGrid.init(allocator, 6, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 0x4e2d), grid.cluster[0]);
    try std.testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[1]);
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[2]);
}

test "paint: default measure keeps a ZWJ emoji cluster in one glyph" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    const family = "👨\u{200D}👩\u{200D}👧";
    _ = try root.appendChild(try doc.createText(family ++ "x"));

    var grid = try CellGrid.init(allocator, 8, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 0x1f468), grid.cluster[0]);
    try std.testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[1]);
    try std.testing.expectEqualStrings(family, grid.graphemeAt(0, 0));
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[2]);
}

test "paint: default measure composes a combining mark into its base cell" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 8, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("e\u{0301}x"));

    var grid = try CellGrid.init(allocator, 8, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 'e'), grid.cluster[0]);
    try std.testing.expectEqual(@as(usize, 1), grid.widthAt(0, 0));
    try std.testing.expectEqualStrings("e\u{0301}", grid.graphemeAt(0, 0));
    try std.testing.expectEqual(@as(u32, 'x'), grid.cluster[1]);
}

test "paint: default measure does not split a wide glyph at the clip edge" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    });
    _ = try root.appendChild(line);
    const text = try doc.createText("中中中");
    try text.setStyle(.{ .white_space = .nowrap });
    _ = try line.appendChild(text);

    var grid = try CellGrid.init(allocator, 6, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    try std.testing.expectEqual(@as(u32, 0x4e2d), grid.cluster[0]);
    try std.testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[2]);
}

test "paint: overlay background hides a wide glyph cut at its left edge" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 6, .rows = 1 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const text_color: ui.Color = .{ .r = 220, .g = 220, .b = 220 };
    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .color = text_color,
        .white_space = .nowrap,
    });
    _ = try root.appendChild(line);
    _ = try line.appendChild(try doc.createText("a中x"));

    const overlay_bg: ui.Color = .{ .r = 30, .g = 33, .b = 39 };
    const overlay = try doc.createElement(.div);
    try overlay.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .background = overlay_bg,
    });
    _ = try root.appendChild(overlay);
    _ = try overlay.appendChild(try doc.createText("XY"));

    var grid = try CellGrid.init(allocator, 6, 1);
    defer grid.deinit();
    try paintDocument(&doc, &grid);

    // The overlay starts on the wide glyph's continuation cell, so the base is
    // hidden instead of leaving a two-cell glyph followed by an extra space.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[1]);
    try std.testing.expectEqual(@as(usize, 1), grid.widthAt(1, 0));
    try std.testing.expectEqual(@as(u32, 0), grid.grapheme[1]);
    try std.testing.expectEqual(cell.packColor(text_color), grid.fg[1]);
    // Overlay content stays at its layout columns and keeps its background.
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try std.testing.expectEqual(@as(u32, 'X'), grid.cluster[2]);
    try std.testing.expectEqual(@as(u32, 'Y'), grid.cluster[3]);
    try std.testing.expectEqual(cell.packColor(overlay_bg), grid.bg[4]);

    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("a XY ", row);

    const encoded = try ui.ansi.encode(allocator, null, &grid, .{ .synchronized = false });
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "中") == null);
}

test "paint: text overflow ellipsis is a display-only inline line operation" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 6, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .background = .{ .r = 20, .g = 30, .b = 40 },
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .white_space = .pre,
        .color = .{ .r = 180, .g = 190, .b = 200 },
    });
    doc.setRoot(root);
    const first = try doc.createText("ab");
    _ = try root.appendChild(first);
    const span = try doc.createElement(.span);
    try span.setStyle(.{ .color = .{ .r = 210, .g = 50, .b = 60 } });
    _ = try root.appendChild(span);
    _ = try span.appendChild(try doc.createText("c👩‍💻def"));
    _ = try root.appendChild(try doc.createText("\nshort\n0123456789"));

    try surface.paintFrame();
    var grid = surface.grid();
    const row0 = try grid.rowText(allocator, 0);
    defer allocator.free(row0);
    try std.testing.expectEqualStrings("abc👩‍💻…", row0);
    try std.testing.expectEqualStrings("👩‍💻", grid.graphemeAt(3, 0));
    try std.testing.expectEqual(cell.packColor(.{ .r = 180, .g = 190, .b = 200 }), grid.fg[grid.index(5, 0)]);
    try std.testing.expectEqual(cell.packColor(.{ .r = 20, .g = 30, .b = 40 }), grid.bg[grid.index(5, 0)]);
    try std.testing.expectEqual(@as(u32, 't'), grid.cluster[grid.index(4, 1)]);
    try std.testing.expectEqual(@as(u32, '…'), grid.cluster[grid.index(5, 2)]);
    // The DOM still has every character and the next layout can reveal them.
    const content = try root.textContentAlloc(allocator);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("abc👩‍💻def\nshort\n0123456789", content);
    try surface.resize(12, 4);
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[grid.index(7, 0)]);
    try std.testing.expectEqual(@as(u32, '9'), grid.cluster[grid.index(9, 2)]);
}

test "paint: text overflow uses the content edge only for clipping blocks" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 12, .rows = 6 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const label = try doc.createElement(.div);
    _ = try root.appendChild(label);
    _ = try label.appendChild(try doc.createText("abcdef"));
    var label_style: ui.Style = .{
        .width = .{ .cells = 4 },
        .padding = .{ .left = 1, .right = 1 },
        .white_space = .nowrap,
        .overflow = .visible,
        .text_overflow = .ellipsis,
    };
    try label.setStyle(label_style);

    try surface.paintFrame();
    var grid = surface.grid();
    // Visible overflow must paint the complete string despite text-overflow.
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[grid.index(6, 0)]);
    try std.testing.expectEqual(@as(u32, 'd'), grid.cluster[grid.index(4, 0)]);

    label_style.overflow = .hidden;
    try label.setStyle(label_style);
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, '…'), grid.cluster[grid.index(4, 0)]);
    // The right padding is not consumed by the overflowing text or marker.
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(5, 0)]);

    label_style.text_overflow = .clip;
    try label.setStyle(label_style);
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'd'), grid.cluster[grid.index(4, 0)]);

    // The style is not a vertical line clamp; natural wrapping stays intact.
    label_style.padding = null;
    label_style.text_overflow = .ellipsis;
    label_style.white_space = .normal;
    try label.setStyle(label_style);
    try label.setTextContent("ab cd");
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 'd'), grid.cluster[grid.index(1, 1)]);

    // An unbreakable word still horizontally overflows even with normal wrap.
    try label.setTextContent("abcdef");
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, '…'), grid.cluster[grid.index(3, 0)]);

    // The first grapheme clips rather than being replaced by an ellipsis.
    label_style.width = .{ .cells = 1 };
    try label.setStyle(label_style);
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);

    // Don't split a two-cell grapheme to make room at the end of the line.
    label_style.width = .{ .cells = 3 };
    label_style.white_space = .nowrap;
    try label.setStyle(label_style);
    try label.setTextContent("a中中");
    try surface.paintFrame();
    grid = surface.grid();
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try std.testing.expectEqual(@as(u32, '…'), grid.cluster[grid.index(1, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(2, 0)]);
}

test "paint: text overflow hides a non-fitting atomic inline item without changing geometry" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 12, .rows = 2 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .cells = 6 },
        .white_space = .nowrap,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("ab"));
    const atomic = try doc.createElement(.span);
    try atomic.setStyle(.{
        .display = .inline_block,
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .background = .{ .r = 230, .g = 50, .b = 40 },
    });
    _ = try root.appendChild(atomic);
    _ = try atomic.appendChild(try doc.createText("WXYZ"));
    _ = try root.appendChild(try doc.createText("tail"));

    var grid = try CellGrid.init(allocator, 12, 2);
    defer grid.deinit();
    try paintDocument(&doc, &grid);
    try std.testing.expectEqual(@as(u32, '…'), grid.cluster[grid.index(2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(3, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(3, 0)]);
    var tree = try ui.layout.layoutDocument(&doc);
    defer tree.deinit();
    try std.testing.expectEqual(@as(f64, 4), tree.find(atomic).?.rect.w.toFloat());
    try std.testing.expectEqual(@as(f64, 2), tree.find(atomic).?.rect.x.toFloat());
}

test "selectable text rows paint and copy a reverse multiline range" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 12, .rows = 3 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .user_select = .text });
    root.setFocusable(true);
    doc.setRoot(root);
    const first = try doc.createElement(.div);
    const second = try doc.createElement(.div);
    for ([_]*ui.Node{ first, second }) |row| {
        try row.setStyle(.{ .display = .block, .height = .{ .cells = 1 }, .white_space = .pre });
        try ui.text_selection.markRow(row);
        _ = try root.appendChild(row);
    }
    _ = try first.appendChild(try doc.createText("a界b"));
    _ = try second.appendChild(try doc.createText("é!x"));
    try surface.paintFrame();
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 2, .y = 1 };
    doc.dispatchMouse(second, &down);
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 1, .y = 0 };
    doc.dispatchMouse(first, &up);
    try std.testing.expect(!doc.text_selection.selection.dragging);
    try surface.paintFrame();
    const grid = surface.grid();
    const selected = ui.cell.packColor(.{ .r = 38, .g = 79, .b = 120 });
    try std.testing.expectEqual(selected, grid.bg[grid.index(1, 0)]);
    try std.testing.expectEqual(selected, grid.bg[grid.index(2, 0)]);
    try std.testing.expectEqual(selected, grid.bg[grid.index(1, 1)]);
    try std.testing.expect(grid.bg[grid.index(0, 0)] != selected);
    try std.testing.expect(grid.bg[grid.index(2, 1)] != selected);
    const copied = try ui.text_selection.copy(root, doc.text_selection.selection, a);
    defer a.free(copied);
    try std.testing.expectEqualStrings("界b\né!", copied);
    try std.testing.expectEqual(@as(usize, 1), try ui.text_selection.boundary("a界b", 2));
    root.clearTextSelection();
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 0), doc.selected_text_rows);
}

test "user-select defaults to none and only an opted-in subtree copies and flashes its text" {
    const a = std.testing.allocator;
    var runtime = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    var surface = try ui.Window.init(a, .{ .cols = 16, .rows = 5 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    root.setFocusable(true);
    doc.setRoot(root);

    const ordinary = try root.appendChild(try doc.createElement(.div));
    try ordinary.setStyle(.{ .height = .{ .cells = 1 } });
    _ = try ordinary.appendText("ordinary");
    const selectable = try root.appendChild(try doc.createElement(.div));
    try selectable.setStyle(.{ .user_select = .text });
    selectable.setFocusable(true);
    const line1 = try selectable.appendChild(try doc.createElement(.div));
    _ = try line1.appendText("fi");
    const inline_control = try line1.appendChild(try doc.createElement(.span));
    try inline_control.setStyle(.{ .user_select = .none });
    _ = try inline_control.appendText("[X]");
    _ = try line1.appendText("rst");
    const control = try selectable.appendChild(try doc.createElement(.div));
    try control.setStyle(.{ .user_select = .none });
    _ = try control.appendText("BUTTON");
    const line2 = try selectable.appendChild(try doc.createElement(.div));
    _ = try line2.appendText("second");
    try surface.paintFrame();

    try std.testing.expectEqual(ui.UserSelect.none, ordinary.computedStyle().user_select);
    try std.testing.expectEqual(ui.UserSelect.text, line1.computedStyle().user_select);
    try std.testing.expectEqual(ui.UserSelect.none, control.computedStyle().user_select);
    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 0, .y = ordinary.boundingRect().y.snap() };
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 4, .y = down.y };
    doc.dispatchMouse(ordinary, &down);
    doc.dispatchMouse(ordinary, &up);
    try std.testing.expect(!doc.text_selection.selection.nonempty());

    down.y = line1.boundingRect().y.snap();
    up.y = line2.boundingRect().y.snap();
    up.x = 6;
    doc.dispatchMouse(line1, &down);
    doc.dispatchMouse(line2, &up);
    try std.testing.expect(selectable.hasTextSelection());
    const Copy = struct {
        called: bool = false,
        fn write(context: *anyopaque, value: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try std.testing.expectEqualStrings("first\nsecond", value);
            self.called = true;
        }
    };
    var clipboard: Copy = .{};
    doc.selection_clipboard = .{ .context = &clipboard, .write = Copy.write };
    const copy = doc.dispatchKey(.{ .char = 'c' }, .{ .ctrl = true });
    try std.testing.expect(copy.default_prevented);
    try std.testing.expect(clipboard.called);
    try surface.paintFrame();
    const selected = ui.cell.packColor(.{ .r = 38, .g = 79, .b = 120 });
    const grid = surface.grid();
    const control_x = inline_control.boundingRect().x.snap();
    const control_y = inline_control.boundingRect().y.snap();
    try std.testing.expect(grid.bg[grid.index(control_x, control_y)] != selected);

    const support: ui.text_selection.CopySupport = .{ .feedback = .{
        .host = .{ .scheduler = &runtime, .repaint = .{ .context = &clipboard, .notify = struct {
            fn repaint(_: *anyopaque) void {}
        }.repaint } },
    } };
    doc.copy_support = &support;
    _ = doc.dispatchKey(.insert, .{ .ctrl = true });
    try surface.paintFrame();
    const flashed = ui.cell.packColor(support.feedback.?.colors.background);
    try std.testing.expectEqual(flashed, grid.bg[grid.index(0, control_y)]);
    try std.testing.expect(grid.bg[grid.index(control_x, control_y)] != flashed);

    // Reordering an attached scope is not a deletion of its selection.
    _ = try root.appendChild(ordinary);
    _ = try root.appendChild(selectable);
    try std.testing.expect(selectable.hasTextSelection());

    down.y = control.boundingRect().y.snap();
    up.y = down.y;
    doc.dispatchMouse(control, &down);
    doc.dispatchMouse(control, &up);
    try std.testing.expect(!selectable.hasTextSelection());
    // A focused control outside the selected scope must never copy it.
    down.y = line1.boundingRect().y.snap();
    up.y = line2.boundingRect().y.snap();
    doc.dispatchMouse(line1, &down);
    doc.dispatchMouse(line2, &up);
    try std.testing.expect(selectable.hasTextSelection());
    _ = doc.focus(root);
    try std.testing.expect(!selectable.hasTextSelection());
}

test "non-focusable text may opt into selection under a focusable container" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 12, .rows = 2 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    root.setFocusable(true);
    doc.setRoot(root);
    const label = try root.appendChild(try doc.createElement(.div));
    try label.setStyle(.{ .user_select = .text });
    _ = try label.appendText("hello");
    try surface.paintFrame();
    var press: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 0, .y = 0 };
    var release: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 5, .y = 0 };
    doc.dispatchMouse(label, &press);
    doc.dispatchMouse(label, &release);
    try std.testing.expectEqual(root, doc.focusedElement().?);
    try std.testing.expect(label.hasTextSelection());
    const Copy = struct {
        called: bool = false,
        fn write(ctx: *anyopaque, value: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqualStrings("hello", value);
            self.called = true;
        }
    };
    var clipboard: Copy = .{};
    doc.selection_clipboard = .{ .context = &clipboard, .write = Copy.write };
    const event = doc.dispatchKey(.{ .char = 'c' }, .{ .ctrl = true });
    try std.testing.expect(event.default_prevented);
    try std.testing.expect(clipboard.called);
}

test "positioned siblings use the same stacking order for painting and hit testing" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 4, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const parent = try doc.createElement(.div);
    doc.setRoot(parent);
    const front = try doc.createElement(.div);
    try front.setStyle(.{ .position = .absolute, .z_index = 2, .width = .{ .cells = 2 }, .height = .{ .cells = 1 }, .background = .{ .r = 0, .g = 255, .b = 0 } });
    _ = try parent.appendChild(front);
    const back = try doc.createElement(.div);
    try back.setStyle(.{ .position = .absolute, .width = .{ .cells = 2 }, .height = .{ .cells = 1 }, .background = .{ .r = 255, .g = 0, .b = 0 } });
    _ = try parent.appendChild(back);
    try window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0, .g = 255, .b = 0 }), window.grid().bg[0]);
    try std.testing.expectEqual(front, (try window.elementFromPoint(0, 0)).?);
    front.remove();
    try std.testing.expectEqual(back, (try window.elementFromPoint(0, 0)).?);
}

test "paint: hover applies across display:contents, anonymous runs, paintElement and overflow:visible spill" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 12, .rows = 4 });
    defer window.deinit();
    const doc = window.document();

    const base_bg = ui.Color{ .r = 10, .g = 10, .b = 10 };
    const hover_bg = ui.Color{ .r = 50, .g = 70, .b = 90 };
    const hover_fg = ui.Color{ .r = 250, .g = 210, .b = 80 };
    const spill_bg = ui.Color{ .r = 20, .g = 120, .b = 40 };

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = base_bg,
    });
    doc.setRoot(root);

    // 1. Hovered parent whose text is wrapped in anonymous_inline via display:contents.
    const row = try root.appendChild(try doc.createElement(.div));
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
    });
    try row.setHoverStyle(.{ .background = hover_bg, .color = hover_fg });
    const contents = try row.appendChild(try doc.createElement(.span));
    try contents.setStyle(.{ .display = .contents });
    const inner = try contents.appendChild(try doc.createElement(.span));
    try inner.setHoverStyle(.{ .bold = true });
    _ = try inner.appendText("ok");

    // 2. overflow:visible container positioned above the viewport whose child spills into row 2.
    const offscreen_parent = try root.appendChild(try doc.createElement(.div));
    try offscreen_parent.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = -2 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .overflow = .visible,
    });
    const spill_child = try offscreen_parent.appendChild(try doc.createElement(.div));
    try spill_child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .background = spill_bg,
    });

    try std.testing.expect(try window.updateHoverAt(0, 0));
    try std.testing.expectEqual(inner, doc.hoverTarget().?);
    try window.paintFrame();
    const grid = window.grid();
    try std.testing.expectEqual(ui.cell.packColor(hover_bg), grid.bg[grid.index(0, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(hover_fg), grid.fg[grid.index(0, 0)]);
    try std.testing.expect((grid.attrs[grid.index(0, 0)] & ui.cell.Attr.bold) != 0);
    // Spilling child from off-screen overflow:visible parent must NOT be clip-culled.
    try std.testing.expectEqual(ui.cell.packColor(spill_bg), grid.bg[grid.index(1, 2)]);

    // 3. paintElementInto preserves ancestor hover styles.
    var overlay_grid = try ui.cell.CellGrid.init(allocator, 12, 4);
    defer overlay_grid.deinit();
    try window.paintElementInto(inner, &overlay_grid);
    try std.testing.expectEqual(ui.cell.packColor(hover_fg), overlay_grid.fg[overlay_grid.index(0, 0)]);
    try std.testing.expect((overlay_grid.attrs[overlay_grid.index(0, 0)] & ui.cell.Attr.bold) != 0);
}
