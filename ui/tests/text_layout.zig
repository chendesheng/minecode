const std = @import("std");
const ui = @import("ui");
const box = ui.box;
const dom = ui.dom;
const linebreak = ui.linebreak;
const style = ui.style;
const Leaf = ui.text_layout.Leaf;
const Wrapped = ui.text_layout.Wrapped;
const layoutRun = ui.text_layout.layoutRun;
const Unit = ui.LayoutUnit;

test "text_layout: normal wraps at UAX14 opportunities" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 8 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const text_node = try doc.createText("one two three");
    _ = try root.appendChild(text_node);

    var tree = try box.BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    const text_box = tree.find(text_node).?;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const leaves = [_]Leaf{.{ .text = .{
        .box = text_box,
        .data = text_box.asTextConst().text,
        .text_style = .{},
    } }};
    const wrapped = try layoutRun(.{
        .allocator = arena.allocator(),
        .doc = &doc,
        .tables = &tables,
        .text_style = .{},
        .text_align = .left,
        .max_width = Unit.fromInt(5),
        .tab_size = 4,
        .origin_x = Unit.fromInt(0),
        .origin_y = Unit.fromInt(0),
    }, &leaves);
    try std.testing.expectEqual(@as(usize, 3), wrapped.lines.len);
    try std.testing.expectEqualStrings("one", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("two", wrapped.lines[1].segments[0].text);
    try std.testing.expectEqualStrings("three", wrapped.lines[2].segments[0].text);
}

fn testWrap(
    allocator: std.mem.Allocator,
    doc: *const dom.Document,
    tables: *const linebreak.LineBreakTables,
    data: []const u8,
    ts: style.TextStyle,
    width: f64,
    text_align: style.TextAlign,
) !Wrapped {
    var dummy = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = data,
        .text_style = ts,
    } }};
    return layoutRun(.{
        .allocator = allocator,
        .doc = doc,
        .tables = tables,
        .text_style = ts,
        .text_align = text_align,
        .max_width = Unit.fromFloat(width),
        .tab_size = 4,
        .origin_x = Unit.fromInt(0),
        .origin_y = Unit.fromInt(0),
    }, &leaves);
}

test "text_layout: nowrap and pre do not soft wrap" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const nowrap = try testWrap(arena.allocator(), &doc, &tables, "one two three", .{
        .white_space = .nowrap,
    }, 5, .left);
    try std.testing.expectEqual(@as(usize, 1), nowrap.lines.len);
    try std.testing.expectEqualStrings("one two three", nowrap.lines[0].segments[0].text);

    const pre = try testWrap(arena.allocator(), &doc, &tables, "  a  b", .{
        .white_space = .pre,
    }, 3, .left);
    try std.testing.expectEqual(@as(usize, 1), pre.lines.len);
    try std.testing.expectEqualStrings("  a  b", pre.lines[0].segments[0].text);
}

test "text_layout: normal collapses spaces and trims line edges" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "  a   b  ", .{}, 20, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqualStrings("a b", wrapped.lines[0].segments[0].text);
}

test "text_layout: last fitting break, otherwise the unbreakable word overflows" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "abcdef ghi", .{}, 3, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("abcdef", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 6), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqualStrings("ghi", wrapped.lines[1].segments[0].text);
}

test "text_layout: overflow-wrap breaks a long word" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "abcdef", .{
        .overflow_wrap = .break_word,
    }, 3, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("abc", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("def", wrapped.lines[1].segments[0].text);
}

test "text_layout: emergency wrapping prefers ordinary word breaks" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    for ([_]style.TextStyle{
        .{ .overflow_wrap = .break_word },
        .{ .overflow_wrap = .anywhere },
        .{ .word_break = .break_word },
    }) |text_style| {
        const wrapped = try testWrap(arena.allocator(), &doc, &tables, "one two longer", text_style, 5, .left);
        try std.testing.expectEqual(@as(usize, 4), wrapped.lines.len);
        for (wrapped.lines, [_][]const u8{ "one", "two", "longe", "r" }) |line, expected| {
            try std.testing.expectEqualStrings(expected, line.segments[0].text);
        }
    }
    const all = try testWrap(arena.allocator(), &doc, &tables, "one two", .{ .word_break = .break_all }, 5, .left);
    try std.testing.expectEqualStrings("one t", all.lines[0].segments[0].text);
}

test "text_layout: text-align offsets every line" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "a bb", .{}, 3, .center);
    try std.testing.expectEqual(@as(f64, 1), wrapped.lines[0].segments[0].x.toFloat());
    try std.testing.expectEqual(@as(f64, 0.5), wrapped.lines[1].segments[0].x.toFloat());
}

test "text_layout: pre-line keeps newlines but collapses spaces" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "a   b\nc", .{
        .white_space = .pre_line,
    }, 20, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("a b", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("c", wrapped.lines[1].segments[0].text);
}

fn wideMeasurer(cp: u21) u2 {
    return if (cp == 0x4e2d) 2 else 1;
}

fn flatMeasurer(_: u21) u2 {
    return 1;
}

test "text_layout: CJK opportunities break before a wide glyph" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{
        .cols = 20,
        .rows = 4,
        .measure_width = wideMeasurer,
    });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "中中", .{}, 2, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("中", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[0].width.toFloat());
}

test "text_layout: pre keeps newlines and expands tabs" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "a\tb\nc", .{
        .white_space = .pre,
    }, 20, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("a   b", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 5), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqualStrings("c", wrapped.lines[1].segments[0].text);
}

test "text_layout: keep-all suppresses soft wrapping across spaces" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "one two three", .{
        .word_break = .keep_all,
    }, 5, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqualStrings("one two three", wrapped.lines[0].segments[0].text);
}

test "text_layout: overflow-wrap anywhere splits a long word" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "abcd", .{
        .overflow_wrap = .anywhere,
    }, 2, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("ab", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("cd", wrapped.lines[1].segments[0].text);
}

test "text_layout: a text leaf override adds break-anywhere candidates" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var first = box.LayoutBox{ .bits = .{ .kind = .text } };
    var second = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{
        .{ .text = .{ .box = &first, .data = "ab ", .text_style = .{} } },
        .{ .text = .{ .box = &second, .data = "cdef", .text_style = .{ .overflow_wrap = .break_word } } },
    };
    const wrapped = try layoutRun(.{
        .allocator = arena.allocator(),
        .doc = &doc,
        .tables = &tables,
        .text_style = .{},
        .text_align = .left,
        .max_width = Unit.fromInt(3),
        .tab_size = 4,
        .origin_x = Unit.fromInt(0),
        .origin_y = Unit.fromInt(0),
    }, &leaves);
    try std.testing.expectEqual(@as(usize, 3), wrapped.lines.len);
    try std.testing.expectEqualStrings("ab", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("cde", wrapped.lines[1].segments[0].text);
    try std.testing.expectEqualStrings("f", wrapped.lines[2].segments[0].text);
}

test "text_layout: break-spaces keeps trailing spaces in the line width" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "a  ", .{
        .white_space = .break_spaces,
    }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqual(@as(f64, 3), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqualStrings("a  ", wrapped.lines[0].segments[0].text);
}

test "text_layout: pre-wrap preserves spaces and still wraps" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "aa  bb", .{
        .white_space = .pre_wrap,
    }, 4, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("aa", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("bb", wrapped.lines[1].segments[0].text);
}

test "text_layout: tabs collapse and participate in normal wrapping" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "a\tb", .{}, 2, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("a", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("b", wrapped.lines[1].segments[0].text);
}

fn testRun(
    allocator: std.mem.Allocator,
    doc: *const dom.Document,
    tables: *const linebreak.LineBreakTables,
    leaves: []const Leaf,
    ts: style.TextStyle,
    width: f64,
    text_align: style.TextAlign,
) !Wrapped {
    return layoutRun(.{
        .allocator = allocator,
        .doc = doc,
        .tables = tables,
        .text_style = ts,
        .text_align = text_align,
        .max_width = Unit.fromFloat(width),
        .tab_size = 4,
        .origin_x = Unit.fromInt(0),
        .origin_y = Unit.fromInt(0),
    }, leaves);
}

test "text_layout: single pre line bypasses wrapping with one segment" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var dummy = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = "hello world",
        .text_style = .{ .white_space = .pre },
    } }};
    // The width is below the text width on purpose: `pre` never wraps.
    const wrapped = try testRun(
        arena.allocator(),
        &doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        5,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines[0].segments.len);
    try std.testing.expectEqualStrings("hello world", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 11), wrapped.lines[0].segments[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 11), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 11), wrapped.max_line_width.toFloat());
    try std.testing.expectEqual(@as(f64, 0), wrapped.lines[0].segments[0].x.toFloat());
    try std.testing.expectEqual(@as(f64, 0), wrapped.lines[0].segments[0].y.toFloat());
    try std.testing.expectEqual(@as(f64, 0), wrapped.lines[0].text_top.toFloat());
    try std.testing.expectEqual(@as(f64, 1), wrapped.height.toFloat());
    try std.testing.expect(!wrapped.wrapped);
}

test "text_layout: single line fast path covers nowrap and keep-all" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var dummy = box.LayoutBox{ .bits = .{ .kind = .text } };
    const nowrap_leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = "one two three",
        .text_style = .{ .white_space = .nowrap },
    } }};
    const nowrap = try testRun(
        arena.allocator(),
        &doc,
        &tables,
        &nowrap_leaves,
        .{ .white_space = .nowrap },
        3,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), nowrap.lines.len);
    try std.testing.expectEqualStrings("one two three", nowrap.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 13), nowrap.lines[0].width.toFloat());

    const keep_all_leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = "one two three",
        .text_style = .{ .word_break = .keep_all },
    } }};
    const keep_all = try testRun(
        arena.allocator(),
        &doc,
        &tables,
        &keep_all_leaves,
        .{ .word_break = .keep_all },
        3,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), keep_all.lines.len);
    try std.testing.expectEqualStrings("one two three", keep_all.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 13), keep_all.lines[0].width.toFloat());
}

test "text_layout: single line fast path measures wide glyphs from captured widths" {
    const allocator = std.testing.allocator;
    var wide_doc = try dom.Document.init(allocator, .{
        .cols = 20,
        .rows = 4,
        .measure_width = wideMeasurer,
    });
    defer wide_doc.deinit();
    var default_doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer default_doc.deinit();
    var flat_doc = try dom.Document.init(allocator, .{
        .cols = 20,
        .rows = 4,
        .measure_width = flatMeasurer,
    });
    defer flat_doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var dummy = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = "中中",
        .text_style = .{ .white_space = .pre },
    } }};

    const wide = try testRun(
        arena.allocator(),
        &wide_doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        2,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), wide.lines.len);
    try std.testing.expectEqualStrings("中中", wide.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 4), wide.lines[0].segments[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 4), wide.lines[0].width.toFloat());

    // The default terminal policy measures both glyphs as wide too; the fast
    // path must use the widths captured for the document, not re-measure.
    const default_result = try testRun(
        arena.allocator(),
        &default_doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        2,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), default_result.lines.len);
    try std.testing.expectEqual(@as(f64, 4), default_result.lines[0].width.toFloat());

    // A host measurer that treats the glyphs as narrow is honored as-is.
    const flat = try testRun(
        arena.allocator(),
        &flat_doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        2,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), flat.lines.len);
    try std.testing.expectEqual(@as(f64, 2), flat.lines[0].width.toFloat());
}

test "text_layout: preserving tabs expand and keep the run column across leaves" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var first = box.LayoutBox{ .bits = .{ .kind = .text } };
    var second = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{
        .{ .text = .{ .box = &first, .data = "a\tb", .text_style = .{ .white_space = .pre } } },
        .{ .text = .{ .box = &second, .data = "\tc", .text_style = .{ .white_space = .pre } } },
    };
    const wrapped = try testRun(
        arena.allocator(),
        &doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        40,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines[0].segments.len);
    try std.testing.expectEqualStrings("a   b", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 5), wrapped.lines[0].segments[0].width.toFloat());
    // Column 5 after the first leaf, so the second tab advances to stop 8.
    try std.testing.expectEqualStrings("   c", wrapped.lines[0].segments[1].text);
    try std.testing.expectEqual(@as(f64, 5), wrapped.lines[0].segments[1].x.toFloat());
    try std.testing.expectEqual(@as(f64, 4), wrapped.lines[0].segments[1].width.toFloat());
    try std.testing.expectEqual(@as(f64, 9), wrapped.lines[0].width.toFloat());
}

test "text_layout: mixed pre and normal leaves keep the boundary collapse" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var pre_box = box.LayoutBox{ .bits = .{ .kind = .text } };
    var normal_box = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{
        .{ .text = .{ .box = &pre_box, .data = "a ", .text_style = .{ .white_space = .pre } } },
        .{ .text = .{ .box = &normal_box, .data = " b", .text_style = .{} } },
    };
    // The run is not fully suppressed (`normal` can wrap), so this exercises
    // the general pipeline with the captured widths.
    const wrapped = try testRun(arena.allocator(), &doc, &tables, &leaves, .{}, 20, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines[0].segments.len);
    try std.testing.expectEqualStrings("a ", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[0].segments[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 0), wrapped.lines[0].segments[0].x.toFloat());
    // The normal leaf's leading space collapses against the pre leaf's space.
    try std.testing.expectEqualStrings("b", wrapped.lines[0].segments[1].text);
    try std.testing.expectEqual(@as(f64, 1), wrapped.lines[0].segments[1].width.toFloat());
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[0].segments[1].x.toFloat());
    try std.testing.expectEqual(@as(f64, 3), wrapped.lines[0].width.toFloat());
    try std.testing.expect(!wrapped.wrapped);
}

test "text_layout: trailing spaces follow white-space at the run end" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // `pre` keeps its trailing spaces and their width.
    const pre = try testWrap(arena.allocator(), &doc, &tables, "a  ", .{
        .white_space = .pre,
    }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), pre.lines.len);
    try std.testing.expectEqualStrings("a  ", pre.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 3), pre.lines[0].width.toFloat());

    // `pre-wrap` hangs them from the line width but paints them.
    const pre_wrap = try testWrap(arena.allocator(), &doc, &tables, "a  ", .{
        .white_space = .pre_wrap,
    }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), pre_wrap.lines.len);
    try std.testing.expectEqual(@as(f64, 1), pre_wrap.lines[0].width.toFloat());

    // `break-spaces` keeps them like `pre`.
    const break_spaces = try testWrap(arena.allocator(), &doc, &tables, "a  ", .{
        .white_space = .break_spaces,
    }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), break_spaces.lines.len);
    try std.testing.expectEqualStrings("a  ", break_spaces.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 3), break_spaces.lines[0].width.toFloat());

    // Collapsing white-space trims the run-edge space entirely.
    const nowrap = try testWrap(arena.allocator(), &doc, &tables, "a  ", .{
        .white_space = .nowrap,
    }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), nowrap.lines.len);
    try std.testing.expectEqualStrings("a", nowrap.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 1), nowrap.lines[0].width.toFloat());
}

test "text_layout: single line fast path places atomic items" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var before = box.LayoutBox{ .bits = .{ .kind = .text } };
    var atomic_box = box.LayoutBox{ .bits = .{ .kind = .element } };
    var after = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{
        .{ .text = .{ .box = &before, .data = "a", .text_style = .{ .white_space = .pre } } },
        .{ .atomic = .{
            .box = &atomic_box,
            .width = Unit.fromInt(2),
            .height = Unit.fromInt(1),
            .baseline = Unit.fromInt(1),
            .margin_left = Unit.fromInt(0),
            .margin_right = Unit.fromInt(0),
        } },
        .{ .text = .{ .box = &after, .data = "b", .text_style = .{ .white_space = .pre } } },
    };
    const wrapped = try testRun(
        arena.allocator(),
        &doc,
        &tables,
        &leaves,
        .{ .white_space = .pre },
        40,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    const segments = wrapped.lines[0].segments;
    try std.testing.expectEqual(@as(usize, 3), segments.len);
    try std.testing.expectEqualStrings("a", segments[0].text);
    try std.testing.expectEqual(@as(f64, 0), segments[0].x.toFloat());
    try std.testing.expectEqual(@as(f64, 2), segments[1].width.toFloat());
    try std.testing.expectEqual(@as(f64, 1), segments[1].x.toFloat());
    try std.testing.expectEqual(@as(f64, 2), segments[1].advance.toFloat());
    try std.testing.expectEqualStrings("b", segments[2].text);
    try std.testing.expectEqual(@as(f64, 3), segments[2].x.toFloat());
    try std.testing.expectEqual(@as(f64, 4), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 1), wrapped.height.toFloat());
}

test "text_layout: a many-line paragraph keeps line and segment output" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 20 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const words = [_][]const u8{
        "one", "two",   "three", "four", "five",
        "six", "seven", "eight", "nine", "ten",
    };
    const wrapped = try testWrap(
        arena.allocator(),
        &doc,
        &tables,
        "one two three four five six seven eight nine ten",
        .{},
        5,
        .left,
    );
    try std.testing.expectEqual(words.len, wrapped.lines.len);
    for (wrapped.lines, 0..) |line, line_index| {
        try std.testing.expectEqual(@as(usize, 1), line.segments.len);
        try std.testing.expectEqualStrings(words[line_index], line.segments[0].text);
        try std.testing.expectEqual(
            @as(f64, @floatFromInt(words[line_index].len)),
            line.segments[0].width.toFloat(),
        );
        try std.testing.expectEqual(@as(f64, 0), line.segments[0].x.toFloat());
        try std.testing.expectEqual(@as(f64, @floatFromInt(line_index)), line.y.toFloat());
        try std.testing.expectEqual(@as(f64, 1), line.height.toFloat());
    }
    try std.testing.expectEqual(@as(f64, 5), wrapped.max_line_width.toFloat());
    try std.testing.expectEqual(@as(f64, 10), wrapped.height.toFloat());
    try std.testing.expect(wrapped.wrapped);
}

/// Counts `alloc` requests; resize/remap are forwarded untouched so shrinking
/// a list in place is not counted as a new allocation.
const CountingAllocator = struct {
    child: std.mem.Allocator,
    allocations: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.child.rawAlloc(len, alignment, return_address);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.child.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.child.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
    }
};

fn countPreLineAllocations(
    doc: *const dom.Document,
    tables: *const linebreak.LineBreakTables,
    buffer: []u8,
    data: []const u8,
) !usize {
    var fba = std.heap.FixedBufferAllocator.init(buffer);
    var counting = CountingAllocator{ .child = fba.allocator() };
    var dummy = box.LayoutBox{ .bits = .{ .kind = .text } };
    const leaves = [_]Leaf{.{ .text = .{
        .box = &dummy,
        .data = data,
        .text_style = .{ .white_space = .pre },
    } }};
    const wrapped = try testRun(
        counting.allocator(),
        doc,
        tables,
        &leaves,
        .{ .white_space = .pre },
        80,
        .left,
    );
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqualStrings(data, wrapped.lines[0].segments[0].text);
    return counting.allocations;
}

test "text_layout: a single pre line has bounded allocations" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 80, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();

    var short_buffer: [64 * 1024]u8 = undefined;
    var long_buffer: [64 * 1024]u8 = undefined;
    const short = try countPreLineAllocations(&doc, &tables, &short_buffer, "hello");
    const long = try countPreLineAllocations(
        &doc,
        &tables,
        &long_buffer,
        "hello world, this pre line is much longer but must not allocate more",
    );
    // The single-leaf ASCII fast path allocates only the text copy, segment
    // slice and single line: no widths, items, prefix, or break allocations.
    try std.testing.expectEqual(@as(usize, 3), short);
    // The count does not grow with the run length: buffers are sized up front
    // and the single line is placed without per-line break or prefix lists.
    try std.testing.expectEqual(short, long);
}

test "text_layout: default measure wraps CJK at wide-glyph boundaries" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "中中中", .{}, 4, .left);
    try std.testing.expectEqual(@as(usize, 2), wrapped.lines.len);
    try std.testing.expectEqualStrings("中中", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 4), wrapped.lines[0].width.toFloat());
    try std.testing.expectEqualStrings("中", wrapped.lines[1].segments[0].text);
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[1].width.toFloat());
}

test "text_layout: default measure keeps emoji clusters unbroken" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const family = "👨\u{200D}👩\u{200D}👧";
    const wrapped = try testWrap(arena.allocator(), &doc, &tables, family, .{}, 2, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqualStrings(family, wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[0].width.toFloat());
}

test "text_layout: default measure counts a combining sequence as one column" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "e\u{0301}e\u{0301}", .{}, 2, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqual(@as(f64, 2), wrapped.lines[0].width.toFloat());
}

test "text_layout: mixed ASCII and Unicode preserve whitespace collapsing" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 30, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const wrapped = try testWrap(arena.allocator(), &doc, &tables, "ab  e\u{0301}  中  cd", .{}, 30, .left);
    try std.testing.expectEqual(@as(usize, 1), wrapped.lines.len);
    try std.testing.expectEqualStrings("ab e\u{0301} 中 cd", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 10), wrapped.lines[0].width.toFloat());
}

test "text_layout: normal single-line fitting runs preserve alignment, edges, atomics and break-spaces" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Leading/trailing collapsible spaces + right align on a single fitting line
    const centered = try testWrap(arena.allocator(), &doc, &tables, "  hello 中  ", .{}, 20, .right);
    try std.testing.expectEqual(@as(usize, 1), centered.lines.len);
    try std.testing.expect(!centered.wrapped);
    try std.testing.expectEqualStrings("hello 中", centered.lines[0].segments[0].text);
    try std.testing.expectEqual(@as(f64, 8), centered.lines[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 12), centered.lines[0].segments[0].x.toFloat());

    // Multi-span with padding edges and an atomic item fitting on one line
    const leaves = [_]Leaf{
        .{ .edge = .{ .padding = Unit.one, .side = .start } },
        .{ .text = .{ .data = "hi ", .text_style = .{} } },
        .{ .atomic = .{ .width = Unit.fromUsize(3), .height = Unit.fromUsize(2), .baseline = Unit.fromUsize(2) } },
        .{ .text = .{ .data = " ok", .text_style = .{} } },
        .{ .edge = .{ .padding = Unit.one, .side = .end } },
    };
    const multi = try layoutRun(.{
        .allocator = arena.allocator(),
        .doc = &doc,
        .tables = &tables,
        .text_style = .{},
        .text_align = .center,
        .max_width = Unit.fromUsize(20),
        .tab_size = 4,
        .origin_x = Unit.zero,
        .origin_y = Unit.zero,
    }, &leaves);
    try std.testing.expectEqual(@as(usize, 1), multi.lines.len);
    try std.testing.expect(!multi.wrapped);
    try std.testing.expectEqual(@as(f64, 11), multi.lines[0].width.toFloat());
    try std.testing.expectEqual(@as(f64, 2), multi.height.toFloat());
    try std.testing.expectEqual(@as(f64, 4.5), multi.lines[0].segments[0].x.toFloat());

    // break-spaces keeps trailing spaces in measured width instead of trimming them
    const bs = try testWrap(arena.allocator(), &doc, &tables, "ab   ", .{ .white_space = .break_spaces }, 10, .left);
    try std.testing.expectEqual(@as(usize, 1), bs.lines.len);
    try std.testing.expect(!bs.wrapped);
    try std.testing.expectEqual(@as(f64, 5), bs.lines[0].width.toFloat());
    try std.testing.expectEqualStrings("ab   ", bs.lines[0].segments[0].text);
}

test "text_layout: pre-line and pre-wrap mixed required newlines, soft wraps and emergency breaks" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();
    var tables = try linebreak.LineBreakTables.init(allocator);
    defer tables.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const sample = "one two three\nfour\nsuperlongword five six seven eight nine";
    const wrapped = try testWrap(
        arena.allocator(),
        &doc,
        &tables,
        sample,
        .{ .white_space = .pre_line, .overflow_wrap = .break_word },
        10,
        .left,
    );
    try std.testing.expect(wrapped.wrapped);
    try std.testing.expectEqual(@as(usize, 7), wrapped.lines.len);
    try std.testing.expectEqualStrings("one two", wrapped.lines[0].segments[0].text);
    try std.testing.expectEqualStrings("three", wrapped.lines[1].segments[0].text);
    try std.testing.expectEqualStrings("four", wrapped.lines[2].segments[0].text);
    try std.testing.expectEqualStrings("superlongw", wrapped.lines[3].segments[0].text);
    try std.testing.expectEqualStrings("ord five", wrapped.lines[4].segments[0].text);
    try std.testing.expectEqualStrings("six seven", wrapped.lines[5].segments[0].text);
    try std.testing.expectEqualStrings("eight nine", wrapped.lines[6].segments[0].text);
}

test "text_layout: maxContentWidth ASCII fast path matches custom measure and whitespace rules" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4, .tab_size = 4 });
    defer doc.deinit();

    // Default measure: printable ASCII, collapsing spaces, tabs, newlines
    try std.testing.expectEqual(@as(f64, 11), ui.text_layout.maxContentWidth(&doc, "hello world", .{}, 4).toFloat());
    try std.testing.expectEqual(@as(f64, 11), ui.text_layout.maxContentWidth(&doc, "hello   \t  world", .{}, 4).toFloat());
    try std.testing.expectEqual(@as(f64, 5), ui.text_layout.maxContentWidth(&doc, "ab\ncdefg\nhi", .{ .white_space = .pre }, 4).toFloat());
    try std.testing.expectEqual(@as(f64, 8), ui.text_layout.maxContentWidth(&doc, "a\tbcde", .{ .white_space = .pre }, 4).toFloat());
    try std.testing.expectEqual(@as(f64, 6), ui.text_layout.maxContentWidth(&doc, "a中b文", .{}, 4).toFloat());

    // Custom measure_width must not be bypassed by the default ASCII fast path
    const doubleWidth = struct {
        fn measure(_: u21) u2 {
            return 2;
        }
    }.measure;
    var custom_doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4, .measure_width = doubleWidth });
    defer custom_doc.deinit();
    try std.testing.expectEqual(@as(f64, 10), ui.text_layout.maxContentWidth(&custom_doc, "abcde", .{}, 4).toFloat());
}
