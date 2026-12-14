const std = @import("std");
const ui = @import("ui");
const dom = ui.dom;
const style_mod = ui.style;
const Kind = ui.box.Kind;
const BoxTree = ui.box.BoxTree;

test "BoxTree: principal, text and anonymous boxes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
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

    const text = try doc.createText("hello");
    _ = try root.appendChild(text);

    const block = try doc.createElement(.div);
    try block.setStyle(.{ .position = .absolute, .width = .{ .cells = 4 }, .height = .{ .cells = 1 } });
    _ = try root.appendChild(block);

    const hidden = try doc.createElement(.div);
    try hidden.setStyle(.{ .display = .none });
    _ = try root.appendChild(hidden);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    try std.testing.expectEqual(Kind.initial_containing_block, tree.root.kind());
    try std.testing.expect(tree.root.owner == null);

    const root_box = tree.find(root).?;
    try std.testing.expectEqual(Kind.element, root_box.kind());
    try std.testing.expectEqual(root, root_box.owner.?);

    try std.testing.expectEqual(@as(usize, 2), tree.root.firstChild().?.childCount());
    const run = tree.root.firstChild().?.firstChild().?;
    try std.testing.expectEqual(Kind.anonymous_inline, run.kind());
    try std.testing.expect(run.owner == null);
    try std.testing.expectEqual(@as(usize, 1), run.childCount());
    try std.testing.expectEqual(Kind.text, run.firstChild().?.kind());

    try std.testing.expect(tree.find(hidden) == null);
}

test "BoxTree: display:contents promotes children into the inline run" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("a"));

    const contents = try doc.createElement(.span);
    try contents.setStyle(.{ .display = .contents });
    _ = try root.appendChild(contents);
    _ = try contents.appendChild(try doc.createText("b"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    const root_box = tree.find(root).?;
    try std.testing.expectEqual(@as(usize, 1), root_box.childCount());
    const run = root_box.firstChild().?;
    try std.testing.expectEqual(Kind.anonymous_inline, run.kind());
    try std.testing.expectEqual(@as(usize, 2), run.childCount());
    try std.testing.expect(tree.find(contents) == null);
}

test "BoxTree: flex text runs become anonymous flex items" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .display = .flex });
    doc.setRoot(root);
    _ = try root.appendChild(try doc.createText("a"));

    const item = try doc.createElement(.div);
    _ = try root.appendChild(item);

    _ = try root.appendChild(try doc.createText("b"));

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    const root_box = tree.find(root).?;
    try std.testing.expectEqual(@as(usize, 3), root_box.childCount());
    try std.testing.expectEqual(Kind.anonymous_flex_item, root_box.childAt(0).?.kind());
    try std.testing.expectEqual(Kind.element, root_box.childAt(1).?.kind());
    try std.testing.expectEqual(Kind.anonymous_flex_item, root_box.childAt(2).?.kind());
    // The flex item wraps its bare text in one inline run, like a block.
    try std.testing.expectEqual(@as(usize, 1), root_box.childAt(0).?.childCount());
    try std.testing.expectEqual(Kind.anonymous_inline, root_box.childAt(0).?.firstChild().?.kind());
}

test "BoxTree: style, text and tree mutations rebuild" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const text = try doc.createText("x");
    _ = try root.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    defer doc.setObserver(null);
    doc.setObserver(tree.observer());
    try tree.rebuild(&doc);
    tree.clearNeedsLayout();
    try std.testing.expect(!tree.needs_layout);
    try std.testing.expect(!tree.needs_rebuild);

    try root.setStyle(.{ .color = .{ .r = 1, .g = 2, .b = 3 } });
    try std.testing.expect(tree.needs_rebuild);
    try std.testing.expect(tree.needs_layout);
    try tree.rebuild(&doc);
    try std.testing.expectEqual(@as(?style_mod.Color, .{ .r = 1, .g = 2, .b = 3 }), tree.find(root).?.styleConst().color);

    tree.clearNeedsLayout();
    try text.setTextContent("y");
    try std.testing.expect(tree.needs_rebuild);
    try tree.rebuild(&doc);
    try std.testing.expectEqualStrings("y", tree.find(text).?.asTextConst().text);

    tree.clearNeedsLayout();
    _ = try root.appendChild(try doc.createText("z"));
    try std.testing.expect(tree.needs_rebuild);
}

test "BoxTree: flex order sorts children stably" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .display = .flex });
    doc.setRoot(root);

    const first = try doc.createElement(.div);
    try first.setStyle(.{ .order = 2 });
    _ = try root.appendChild(first);

    const second = try doc.createElement(.div);
    try second.setStyle(.{ .order = 0 });
    _ = try root.appendChild(second);

    const third = try doc.createElement(.div);
    try third.setStyle(.{ .order = 0 });
    _ = try root.appendChild(third);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    const root_box = tree.find(root).?;
    try std.testing.expectEqual(@as(usize, 3), root_box.childCount());
    try std.testing.expectEqual(second, root_box.childAt(0).?.owner.?);
    try std.testing.expectEqual(third, root_box.childAt(1).?.owner.?);
    try std.testing.expectEqual(first, root_box.childAt(2).?.owner.?);
}

test "BoxTree: text styles inherit from ancestors and can be overridden" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .white_space = .nowrap, .word_break = .keep_all });
    doc.setRoot(root);
    const plain = try doc.createText("a");
    _ = try root.appendChild(plain);
    const override = try doc.createText("b");
    try override.setStyle(.{ .white_space = .pre, .word_break = .break_all });
    _ = try root.appendChild(override);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    try std.testing.expectEqual(style_mod.WhiteSpace.nowrap, tree.find(plain).?.textStyle().white_space);
    try std.testing.expectEqual(style_mod.WordBreak.keep_all, tree.find(plain).?.textStyle().word_break);
    try std.testing.expectEqual(style_mod.WhiteSpace.pre, tree.find(override).?.textStyle().white_space);
    try std.testing.expectEqual(style_mod.WordBreak.break_all, tree.find(override).?.textStyle().word_break);
}

test "BoxTree: pointer inherits through elements and text boxes" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    try root.setStyle(.{ .pointer = .text });
    doc.setRoot(root);

    const plain = try doc.createText("a");
    _ = try root.appendChild(plain);

    const child = try doc.createElement(.div);
    try child.setStyle(.{ .pointer = .pointer });
    _ = try root.appendChild(child);
    const linked = try doc.createText("b");
    _ = try child.appendChild(linked);

    const reset = try doc.createElement(.div);
    try reset.setStyle(.{ .pointer = .default });
    _ = try root.appendChild(reset);
    const plain_again = try doc.createText("c");
    _ = try reset.appendChild(plain_again);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    try std.testing.expectEqual(style_mod.Pointer.default, tree.root.pointer());
    try std.testing.expectEqual(style_mod.Pointer.text, tree.find(root).?.pointer());
    try std.testing.expectEqual(style_mod.Pointer.text, tree.find(plain).?.pointer());
    try std.testing.expectEqual(style_mod.Pointer.pointer, tree.find(child).?.pointer());
    try std.testing.expectEqual(style_mod.Pointer.pointer, tree.find(linked).?.pointer());
    try std.testing.expectEqual(style_mod.Pointer.default, tree.find(reset).?.pointer());
    try std.testing.expectEqual(style_mod.Pointer.default, tree.find(plain_again).?.pointer());
}

test "BoxTree: translateSubtree refreshes descendant pointers" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 10, .rows = 2 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const text = try doc.createText("a");
    _ = try root.appendChild(text);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    try std.testing.expectEqual(style_mod.Pointer.default, tree.find(text).?.pointer());

    try root.setStyle(.{ .pointer = .text });
    try std.testing.expect(tree.translateSubtree(root, ui.LayoutUnit.zero, ui.LayoutUnit.zero));
    try std.testing.expectEqual(style_mod.Pointer.text, tree.find(text).?.pointer());
}

test "BoxTree: rebuilding a line preserves the box mappings of its reparented run" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const line = try doc.createElement(.div);
    _ = try root.appendChild(line);
    const run = try doc.createElement(.span);
    _ = try line.appendChild(run);
    const run_text = try doc.createText("x");
    _ = try run.appendChild(run_text);
    const gutter = try doc.createElement(.div);
    _ = try root.appendChild(gutter);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    const line_box = tree.find(line).?;

    // The retained line drops its children. Their boxes stay in the tree until
    // `syncBoxes` rebuilds the line.
    line.clearChildren();

    // Reattach the same run before the line's old boxes are rebuilt.
    const row = try gutter.appendChild(run);
    const label = run_text;
    const row_box = (try tree.addSubtree(row)).?;
    try std.testing.expectEqual(row_box, tree.find(row).?);
    try std.testing.expect(tree.find(label) != null);

    // Rebuilding the line drops its stale boxes without unlinking the
    // reattached nodes' current mappings.
    _ = try tree.rebuildSubtree(line);
    try std.testing.expectEqual(@as(usize, 0), line_box.childCount());
    try std.testing.expectEqual(row_box, tree.find(row).?);
    try std.testing.expect(tree.find(label) != null);

    // The reused subtree is still removable: its parent box finds it by the
    // mapping that the line rebuild preserved.
    tree.removeSubtree(row);
    try std.testing.expect(tree.find(row) == null);
    try std.testing.expect(tree.find(label) == null);
}

test "BoxTree: class declarations cascade and inherit computed values" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    const Class = enum(u16) { panel, selected };
    _ = try doc.registerSheet(.{ .styles = &.{
        .{
            .text_align = .center,
            .width = .{ .cells = 10 },
            .padding = .{ .left = 1 },
            .color = .{ .r = 200, .g = 20, .b = 20 },
            .bold = true,
        },
        .{
            .background = .{ .r = 0, .g = 0, .b = 100 },
            .bold = false,
        },
    } });

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .height = .{ .cells = 2 },
    });
    try root.setClasses(&.{ Class.panel, Class.selected });
    doc.setRoot(root);

    const child = try doc.createElement(.div);
    _ = try child.appendChild(try doc.createText("x"));
    _ = try root.appendChild(child);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    const root_box = tree.find(root).?;
    const root_style = root_box.styleConst();
    try std.testing.expectEqual(style_mod.TextAlign.center, root_style.text_align);
    try std.testing.expectEqual(@as(f64, 10), root_style.width().cells.toFloat());
    try std.testing.expectEqual(@as(f64, 1), root_style.padding.left.toFloat());
    try std.testing.expectEqual(@as(u8, 0), root_style.background.?.r);
    try std.testing.expectEqual(@as(?bool, false), root_style.bold());
    try std.testing.expectEqual(@as(u8, 200), root_style.color.?.r);

    const child_box = tree.find(child).?;
    const child_style = child_box.styleConst();
    // Inherited: text alignment. Not inherited: width/background.
    try std.testing.expectEqual(style_mod.TextAlign.center, child_style.text_align);
    try std.testing.expectEqual(style_mod.ComputedDimension.auto, child_style.width());
    try std.testing.expectEqual(@as(?style_mod.Color, null), child_style.background);
}

test "BoxTree: display none and contents resolve from class declarations" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    const Class = enum(u16) { hidden, contents, red };
    _ = try doc.registerSheet(.{ .styles = &.{
        .{ .display = .none },
        .{ .display = .contents, .white_space = .pre, .pointer = .pointer },
        .{ .color = .{ .r = 9, .g = 8, .b = 7 } },
    } });

    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const hidden = try doc.createElement(.div);
    try hidden.setClasses(&.{Class.hidden});
    _ = try root.appendChild(hidden);
    _ = try hidden.appendChild(try doc.createText("hidden"));

    const contents = try doc.createElement(.div);
    try contents.setClasses(&.{ Class.contents, Class.red });
    _ = try contents.appendChild(try doc.createText("shown"));
    _ = try root.appendChild(contents);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);

    try std.testing.expect(tree.find(hidden) == null);
    try std.testing.expect(tree.find(contents) == null);
    // The contents element has no box, but its text child inherits its
    // computed alignment, color declaration and paint delta.
    const text_box = tree.find(contents.firstChild().?).?;
    try std.testing.expectEqual(style_mod.WhiteSpace.pre, text_box.textStyle().white_space);
    try std.testing.expectEqual(style_mod.Pointer.pointer, text_box.pointer());
    try std.testing.expectEqual(@as(u8, 9), tree.paintDeltaFor(text_box).color.?.r);
}

test "BoxTree: inline element children attach directly and repeated rebuilds stay consistent" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 30, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const outer = try doc.createElement(.span);
    const inner = try doc.createElement(.span);
    const t1 = try doc.createText("hi ");
    const t2 = try doc.createText("there");
    _ = try inner.appendChild(t2);
    _ = try outer.appendChild(t1);
    _ = try outer.appendChild(inner);
    _ = try root.appendChild(outer);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    for (0..4) |_| {
        try tree.rebuild(&doc);
        const outer_box = tree.find(outer).?;
        try std.testing.expectEqual(@as(usize, 2), outer_box.childCount());
        try std.testing.expectEqual(ui.box.Kind.text, outer_box.childAt(0).?.kind());
        try std.testing.expectEqual(ui.box.Kind.element, outer_box.childAt(1).?.kind());
    }
}

test "BoxTree: rebuildSubtree recycles dropped boxes without growing arena" {
    const allocator = std.testing.allocator;
    var doc = try dom.Document.init(allocator, .{ .cols = 40, .rows = 4 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const line = try doc.createElement(.div);
    _ = try root.appendChild(line);
    const t1 = try doc.createText("prefix ");
    const t2 = try doc.createText("body");
    _ = try line.appendChild(t1);
    _ = try line.appendChild(t2);

    var tree = try BoxTree.init(allocator);
    defer tree.deinit();
    try tree.rebuild(&doc);
    const capacity_before = tree.arena.queryCapacity();

    for (0..200) |_| {
        _ = try tree.rebuildSubtree(line);
    }
    try std.testing.expectEqual(capacity_before, tree.arena.queryCapacity());
    try std.testing.expect(tree.find(t1) != null);
    try std.testing.expect(tree.find(t2) != null);
}

fn refRectContains(rect: style_mod.Rect, x: ui.LayoutUnit, y: ui.LayoutUnit) bool {
    return x.floor() >= rect.x.round() and x.floor() < rect.right().round() and
        y.floor() >= rect.y.round() and y.floor() < rect.bottom().round();
}

fn refHitTestBox(tree: *const BoxTree, current: *const ui.LayoutBox, x: ui.LayoutUnit, y: ui.LayoutUnit, clip: style_mod.Rect) ?*const ui.LayoutBox {
    switch (current.kind()) {
        .text => {
            if (current.owner == null or !current.bits.text_pointer_events) return null;
            if (!refRectContains(clip, x, y)) return null;
            if (current.bits.has_text_layout) {
                for (current.asTextConst().text_fragments) |fragment| {
                    if (refRectContains(.{ .x = fragment.x, .y = fragment.y, .w = fragment.width, .h = ui.LayoutUnit.one }, x, y)) return current;
                }
                return null;
            }
            if (!refRectContains(current.rect, x, y)) return null;
            return current;
        },
        .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
            const elem = current.asElementConst();
            if (current.kind() == .element and elem.style.display == .none) return null;
            if (!refRectContains(clip, x, y)) return null;
            const child_clip = switch (elem.style.overflow) {
                .visible => clip,
                .hidden, .clip => style_mod.Rect.intersect(clip, elem.padding_rect),
            };
            if (!child_clip.isEmpty() and refRectContains(child_clip, x, y)) {
                if (tree.paintOrderOverride(current)) |order| {
                    var index = order.len;
                    while (index > 0) {
                        index -= 1;
                        if (refHitTestBox(tree, order[index], x, y, child_clip)) |hit| return hit;
                    }
                } else {
                    var child = current.lastChild();
                    while (child) |c| : (child = c.previousSibling()) {
                        if (refHitTestBox(tree, c, x, y, child_clip)) |hit| return hit;
                    }
                }
            }
            if (current.owner) |owner| {
                if (current.kind() == .element and elem.style.pointer_events != .none and owner.pointerEvents()) {
                    if (elem.inline_fragments.len > 0) {
                        for (elem.inline_fragments) |fragment| {
                            if (refRectContains(.{ .x = fragment.x, .y = fragment.y, .w = fragment.w, .h = fragment.h }, x, y)) return current;
                        }
                    } else if (refRectContains(current.rect, x, y)) {
                        return current;
                    }
                }
            }
            return null;
        },
    }
}

fn refElementForBox(hit: ?*const ui.LayoutBox) ?*dom.Node {
    const b = hit orelse return null;
    var current: ?*dom.Node = b.owner;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.isElement()) return candidate;
    }
    return null;
}

fn expectWindowHitParity(window: *ui.Window) !void {
    try window.ensureLayout();
    const cols = window.doc.cols;
    const rows = window.doc.rows;
    // Two full passes ensure both uncached/last-hit and any lazy grid cache are exercised.
    for (0..2) |_| {
        for (0..rows) |row| {
            for (0..cols) |col| {
                const x = ui.LayoutUnit.fromUsize(col).add(ui.LayoutUnit.half);
                const y = ui.LayoutUnit.fromUsize(row).add(ui.LayoutUnit.half);
                const expected_box = refHitTestBox(window.box_tree, window.box_tree.root, x, y, window.box_tree.root.rect);
                const expected_el = refElementForBox(expected_box);
                const expected_ptr: ?style_mod.Pointer = if (expected_box) |b| b.pointer() else null;

                try std.testing.expectEqual(expected_el, try window.elementFromPoint(col, row));
                try std.testing.expectEqual(expected_ptr, try window.pointerAt(col, row));
            }
        }
    }
}

test "BoxTree: hit test parity across overflow, z-index, pointer-events, inline fragments, contents and img alt-text" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 24, .rows = 8 });
    defer window.deinit();
    const doc = window.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .pointer = .default,
    });
    doc.setRoot(root);

    // 1. Bordered overflow:hidden box whose child spills beyond padding_rect.
    const clipped = try doc.createElement(.div);
    try clipped.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 3 },
        .border = style_mod.EdgeDecl.all(1),
        .border_style = .single,
        .overflow = .hidden,
        .pointer = .cell,
    });
    const clipped_child = try doc.createElement(.div);
    try clipped_child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 4 },
        .pointer = .pointer,
    });
    _ = try clipped.appendChild(clipped_child);
    _ = try root.appendChild(clipped);

    // 2. overflow:visible box with a spilling child and a 0x0 box with an absolute child.
    const vis_parent = try doc.createElement(.div);
    try vis_parent.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 8 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .overflow = .visible,
        .pointer = .grab,
    });
    const vis_spill = try doc.createElement(.div);
    try vis_spill.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .pointer = .crosshair,
    });
    _ = try vis_parent.appendChild(vis_spill);
    _ = try root.appendChild(vis_parent);

    const zero_parent = try doc.createElement(.div);
    try zero_parent.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 14 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 0 },
        .height = .{ .cells = 0 },
    });
    const zero_child = try doc.createElement(.div);
    try zero_child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .pointer = .help,
    });
    _ = try zero_parent.appendChild(zero_child);
    _ = try root.appendChild(zero_parent);

    // 3. z_index stacking order.
    const z_front = try doc.createElement(.div);
    try z_front.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 18 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 2 },
        .z_index = 5,
        .pointer = .move,
    });
    const z_back = try doc.createElement(.div);
    try z_back.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 19 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 2 },
        .z_index = 1,
        .pointer = .copy,
    });
    _ = try root.appendChild(z_front);
    _ = try root.appendChild(z_back);

    // 4. pointer_events: false overlay with an element child and a text child.
    const underlay = try doc.createElement(.div);
    try underlay.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .pointer = .text,
    });
    _ = try root.appendChild(underlay);

    const pass_through = try doc.createElement(.div);
    try pass_through.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 2 },
        .pointer = .wait,
    });
    pass_through.setPointerEvents(false);
    const active_child = try doc.createElement(.div);
    try active_child.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 5 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .pointer = .pointer,
    });
    _ = try pass_through.appendChild(active_child);
    _ = try pass_through.appendChild(try doc.createText("hi"));
    _ = try root.appendChild(pass_through);

    // 5. display:contents + wrapped inline fragments + fractional offset.
    const inline_host = try doc.createElement(.div);
    try inline_host.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 9.6 },
        .top = .{ .cells = 3 },
        .width = .{ .cells = 6.4 },
        .height = .{ .cells = 3 },
        .white_space = .normal,
    });
    const contents = try doc.createElement(.span);
    try contents.setStyle(.{ .display = .contents, .pointer = .pointer });
    const inline_span = try doc.createElement(.span);
    _ = try inline_span.appendChild(try doc.createText("one two three"));
    _ = try contents.appendChild(inline_span);
    _ = try inline_host.appendChild(contents);
    _ = try root.appendChild(inline_host);

    // 6. Broken img with alt text (ownerless text box falls through to img element).
    const img = try doc.createElement(.img);
    try img.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 17 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
        .pointer = .zoom_in,
    });
    try img.setAttribute("alt", "ALT");
    _ = try root.appendChild(img);

    try expectWindowHitParity(&window);
    try std.testing.expectEqual(img, (try window.elementFromPoint(18, 4)).?);
    try std.testing.expectEqual(style_mod.Pointer.zoom_in, (try window.pointerAt(18, 4)).?);
    // Border cell hits clipped container itself, not clipped_child.
    try std.testing.expectEqual(clipped, (try window.elementFromPoint(0, 0)).?);
    try std.testing.expectEqual(clipped_child, (try window.elementFromPoint(1, 1)).?);
    // Spilling child outside vis_parent and 0x0 zero_parent.
    try std.testing.expectEqual(vis_spill, (try window.elementFromPoint(11, 1)).?);
    try std.testing.expectEqual(zero_child, (try window.elementFromPoint(15, 1)).?);
    // Out of bounds returns null.
    try std.testing.expectEqual(@as(?*dom.Node, null), try window.elementFromPoint(30, 0));
    try std.testing.expectEqual(@as(?style_mod.Pointer, null), try window.pointerAt(0, 30));
}

test "BoxTree: pointer-events passes through nested drag labels and allows opt-in descendants" {
    var window = try ui.Window.init(std.testing.allocator, .{ .cols = 16, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const back = try root.appendChild(try doc.createElement(.div));
    try back.setStyle(.{ .width = .{ .cells = 12 }, .height = .{ .cells = 2 }, .pointer = .text });
    const overlay = try root.appendChild(try doc.createElement(.div));
    try overlay.setStyle(.{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .left = .{ .cells = 0 },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 2 },
        .pointer_events = .none,
        .pointer = .move,
    });
    const label = try overlay.appendChild(try doc.createElement(.span));
    _ = try label.appendText("drag");
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(back, (try window.elementFromPoint(1, 0)).?);
    try std.testing.expectEqual(style_mod.Pointer.text, (try window.pointerAt(1, 0)).?);
    try label.setStyle(.{ .pointer_events = .auto });
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(label, (try window.elementFromPoint(1, 0)).?);
    try std.testing.expectEqual(back, (try window.elementFromPoint(9, 1)).?);
    try label.setStyle(.{});
    try std.testing.expectEqual(back, (try window.elementFromPoint(1, 0)).?);
}

test "BoxTree: hit test invalidates after setPointerEvents, incremental subtree edits, resize and clear" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 16, .rows = 6 });
    defer window.deinit();
    const doc = window.document();

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const back = try doc.createElement(.div);
    try back.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 2 },
        .pointer = .text,
    });
    const front = try doc.createElement(.div);
    try front.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 4 },
        .height = .{ .cells = 2 },
        .pointer = .pointer,
    });
    _ = try root.appendChild(back);
    _ = try root.appendChild(front);

    // Populate any lazy hit cache first.
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(front, (try window.elementFromPoint(3, 0)).?);

    // setPointerEvents must invalidate hit testing without dirtying layout/rebuild.
    front.setPointerEvents(false);
    try std.testing.expect(!window.box_tree.needs_rebuild);
    try std.testing.expect(!window.box_tree.needs_layout);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(back, (try window.elementFromPoint(3, 0)).?);

    front.setPointerEvents(true);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(front, (try window.elementFromPoint(3, 0)).?);

    // Retained/incremental subtree mode: translateSubtree, addSubtree + layoutSubtree,
    // rebuildSubtree + layoutSubtree, removeSubtree.
    window.box_tree.setAutoInvalidate(false);
    try std.testing.expect(window.box_tree.translateSubtree(front, ui.LayoutUnit.fromInt(4), ui.LayoutUnit.fromInt(3)));
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(front, (try window.elementFromPoint(7, 3)).?);
    try std.testing.expectEqual(back, (try window.elementFromPoint(3, 0)).?);

    const added = try doc.createElement(.div);
    try added.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 5 },
        .height = .{ .cells = 1 },
        .pointer = .grab,
    });
    _ = try root.appendChild(added);
    const added_box = (try window.box_tree.addSubtree(added)).?;
    try ui.layout.layoutSubtree(window.box_tree, doc, added_box);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(added, (try window.elementFromPoint(2, 4)).?);

    try added.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 5 },
        .width = .{ .cells = 6 },
        .height = .{ .cells = 1 },
        .pointer = .help,
    });
    const rebuilt_box = (try window.box_tree.rebuildSubtree(added)).?;
    try ui.layout.layoutSubtree(window.box_tree, doc, rebuilt_box);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(added, (try window.elementFromPoint(4, 5)).?);

    window.box_tree.removeSubtree(added);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(root, (try window.elementFromPoint(4, 5)).?);

    // Resize and document clear.
    window.box_tree.setAutoInvalidate(true);
    try window.resize(12, 4);
    try expectWindowHitParity(&window);

    doc.clear();
    const root2 = try doc.createElement(.div);
    try root2.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root2);
    try expectWindowHitParity(&window);
    try std.testing.expectEqual(root2, (try window.elementFromPoint(1, 1)).?);
}
