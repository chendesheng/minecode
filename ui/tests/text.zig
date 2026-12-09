const std = @import("std");
const ui = @import("ui");
const testing = std.testing;

const white = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
    .bg = ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 }),
};

test "text: wcwidth policy covers CJK, ambiguous and emoji scalars" {
    try testing.expectEqual(@as(usize, 0), ui.text.width(""));
    try testing.expectEqual(@as(usize, 3), ui.text.width("abc"));
    try testing.expectEqual(@as(usize, 6), ui.text.width("可视化"));
    try testing.expectEqual(@as(usize, 5), ui.text.width("世界!"));
    try testing.expectEqual(@as(usize, 7), ui.text.width("↓3K ★ 5"));
    try testing.expectEqual(@as(usize, 2), ui.text.width("📚"));
    try testing.expectEqual(@as(usize, 2), ui.text.width("🇬🇷"));
    try testing.expectEqual(@as(usize, 2), ui.text.width("👨\u{200D}👩\u{200D}👧"));
    try testing.expectEqual(@as(usize, 2), ui.text.width("e\u{0301}x"));

    try testing.expectEqual(@as(usize, 66), ui.text.width(
        "可视化 Go 编译助手：交叉编译、CGO/Zig 可移植 Linux、竞态检测、Bui…",
    ));
}

test "text: default document measure follows the same cell policy" {
    try testing.expectEqual(@as(u2, 1), ui.dom.defaultMeasureWidth('a'));
    try testing.expectEqual(@as(u2, 1), ui.dom.defaultMeasureWidth(0x2605)); // ★ ambiguous
    try testing.expectEqual(@as(u2, 2), ui.dom.defaultMeasureWidth(0x4e16)); // 世
    try testing.expectEqual(@as(u2, 2), ui.dom.defaultMeasureWidth(0xff01)); // fullwidth !
    try testing.expectEqual(@as(u2, 2), ui.dom.defaultMeasureWidth(0x1f4da)); // 📚
    try testing.expectEqual(@as(u2, 0), ui.dom.defaultMeasureWidth(0x0301)); // combining acute
}

test "text: icon width reserves two cells for private-use artwork" {
    // Private-use scalars carry Nerd Font/Codicon artwork. The terminal
    // advances the ambiguous codepoint as one cell, but an icon control
    // reserves the em-square artwork: two cells.
    try testing.expectEqual(@as(usize, 1), ui.text.width("\u{eab1}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("\u{eab1}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("\u{eab1}\u{fe0f}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("\u{eab1}\u{0301}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("\u{f0001}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("\u{100001}"));
    try testing.expectEqual(@as(usize, 4), ui.text.iconWidth("a\u{eab1}b"));
    try testing.expectEqual(@as(usize, 1), ui.text.iconWidth("\u{2605}"));
    try testing.expectEqual(@as(usize, 2), ui.text.iconWidth("Aa"));
}

test "text: ASCII runs preserve adjacent combining and emoji clusters" {
    var grid = try ui.CellGrid.init(testing.allocator, 24, 1);
    defer grid.deinit();

    const value = "abe\u{0301}cd👩\u{200D}💻ef🇬🇷gh";
    const result = ui.text.drawEllipsis(&grid, 0, 0, 24, value, white);
    try testing.expect(!result.truncated);
    try testing.expectEqual(ui.text.width(value), result.used);
    try testing.expectEqualStrings("e\u{0301}", grid.graphemeAt(2, 0));
    try testing.expectEqualStrings("👩\u{200D}💻", grid.graphemeAt(5, 0));
    try testing.expectEqualStrings("🇬🇷", grid.graphemeAt(9, 0));
}

test "text: document measureText is grapheme-cluster aware" {
    var doc = try ui.Document.init(testing.allocator, .{ .cols = 20, .rows = 2, .tab_size = 4 });
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 6), doc.measureText("可视化"));
    try testing.expectEqual(@as(usize, 2), doc.measureText("👨\u{200D}👩\u{200D}👧"));
    try testing.expectEqual(@as(usize, 4), doc.measureText("\t"));
    try testing.expectEqual(@as(usize, 5), doc.measureText("ab\tc"));
}

test "text: ellipsis clips CJK inside the requested width" {
    var grid = try ui.CellGrid.init(testing.allocator, 12, 1);
    defer grid.deinit();

    const result = ui.text.drawEllipsis(&grid, 0, 0, 6, "中中中中", white);
    try testing.expect(result.truncated);
    try testing.expectEqual(@as(usize, 5), result.used);

    try testing.expectEqual(@as(u32, '中'), grid.cluster[0]);
    try testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try testing.expectEqual(@as(u32, 0), grid.cluster[1]); // continuation
    try testing.expectEqual(@as(u32, '中'), grid.cluster[2]);
    try testing.expectEqual(@as(u32, ui.text.ellipsis), grid.cluster[4]);
    try testing.expectEqual(@as(u32, ' '), grid.cluster[5]);
    for (6..12) |col| try testing.expectEqual(@as(u32, 0), grid.cluster[col]);
}

test "text: ellipsis keeps mixed emoji clusters intact" {
    var grid = try ui.CellGrid.init(testing.allocator, 12, 1);
    defer grid.deinit();

    const result = ui.text.drawEllipsis(&grid, 0, 0, 3, "a📚b", white);
    try testing.expect(result.truncated);
    try testing.expectEqual(@as(usize, 2), result.used);
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[0]);
    try testing.expectEqual(@as(u32, ui.text.ellipsis), grid.cluster[1]);
    try testing.expectEqual(@as(u32, ' '), grid.cluster[2]);
    try testing.expectEqual(@as(u32, 0), grid.cluster[3]);
}

test "text: combining sequence is one cell and keeps its glyph" {
    var grid = try ui.CellGrid.init(testing.allocator, 8, 1);
    defer grid.deinit();

    const result = ui.text.drawEllipsis(&grid, 0, 0, 4, "e\u{0301}x", white);
    try testing.expect(!result.truncated);
    try testing.expectEqual(@as(usize, 2), result.used);
    try testing.expectEqual(@as(u32, 'e'), grid.cluster[0]);
    try testing.expectEqual(@as(usize, 1), grid.widthAt(0, 0));
    try testing.expectEqualStrings("e\u{0301}", grid.graphemeAt(0, 0));
    try testing.expectEqual(@as(u32, 'x'), grid.cluster[1]);
    try testing.expectEqual(@as(u32, 0), grid.cluster[2]);
}

test "text: ZWJ emoji sequence is one two-cell glyph" {
    var grid = try ui.CellGrid.init(testing.allocator, 8, 1);
    defer grid.deinit();

    const family = "👨\u{200D}👩\u{200D}👧";
    const result = ui.text.drawEllipsis(&grid, 0, 0, 4, family, white);
    try testing.expect(!result.truncated);
    try testing.expectEqual(@as(usize, 2), result.used);
    try testing.expectEqual(@as(u32, 0x1f468), grid.cluster[0]);
    try testing.expectEqual(@as(usize, 2), grid.widthAt(0, 0));
    try testing.expectEqual(@as(u32, 0), grid.cluster[1]); // continuation
    try testing.expectEqualStrings(family, grid.graphemeAt(0, 0));
    try testing.expectEqual(@as(u32, 0), grid.cluster[2]);
}

test "text: wide glyph at the edge is not split" {
    var grid = try ui.CellGrid.init(testing.allocator, 8, 1);
    defer grid.deinit();

    // Width 5 cannot hold a third 2-cell glyph, so the second glyph is
    // replaced by the ellipsis and no half glyph is written.
    const result = ui.text.drawEllipsis(&grid, 1, 0, 5, "中中中", white);
    try testing.expect(result.truncated);
    try testing.expectEqual(@as(usize, 3), result.used);
    try testing.expectEqual(@as(u32, '中'), grid.cluster[1]);
    try testing.expectEqual(@as(usize, 2), grid.widthAt(1, 0));
    try testing.expectEqual(@as(u32, 0), grid.cluster[2]);
    try testing.expectEqual(@as(u32, ui.text.ellipsis), grid.cluster[3]);
    try testing.expectEqual(@as(u32, ' '), grid.cluster[4]);
}

test "text: control bytes take one cell instead of composing" {
    var grid = try ui.CellGrid.init(testing.allocator, 8, 1);
    defer grid.deinit();

    const result = ui.text.drawEllipsis(&grid, 0, 0, 6, "中\n文", white);
    try testing.expect(!result.truncated);
    try testing.expectEqual(@as(usize, 5), result.used);
    try testing.expectEqual(@as(u32, '中'), grid.cluster[0]);
    try testing.expectEqual(@as(u32, ' '), grid.cluster[2]);
    try testing.expectEqual(@as(usize, 1), grid.widthAt(2, 0));
    try testing.expectEqual(@as(u32, '文'), grid.cluster[3]);
    try testing.expectEqual(@as(u32, 0), grid.cluster[4]);
}
