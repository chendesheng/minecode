const std = @import("std");
const ui = @import("ui");
const dom = ui.dom;
const Document = dom.Document;
const ScrollView = ui.scroll_view.ScrollView;

test "scroll view clamps, translates and tracks a thumb" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .left = 1,
        .top = 1,
        .width = 20,
        .height = 8,
        .content_height = 30,
    });

    try testing.expect(view.has_scrollbar);
    try testing.expectEqual(@as(usize, 19), view.viewportWidth());
    try testing.expectEqual(@as(usize, 22), view.maxScroll());
    try testing.expect(view.thumb != null);
    try testing.expectEqual(@as(f32, 0), view.content.style().translate_y);

    var wheel = dom.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_y = 3 };
    doc.dispatchMouse(view.rootNode(), &wheel);
    try testing.expect(wheel.default_prevented);
    try testing.expectEqual(@as(usize, 3), view.scrollTop());
    try testing.expectEqual(@as(f32, -3), view.content.style().translate_y);

    _ = view.scrollBy(-100);
    try testing.expectEqual(@as(usize, 0), view.scrollTop());
    _ = view.scrollBy(1000);
    try testing.expectEqual(@as(usize, 22), view.scrollTop());
    try testing.expectEqual(@as(f32, -22), view.content.style().translate_y);

    const thumb_top = switch (view.thumb.?.style().top.?) {
        .cells => |value| value,
        else => -1,
    };
    try testing.expectEqual(@as(f64, 6), thumb_top);
}

test "vertical-only scroll view content does not overflow horizontally" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 8,
        .content_height = 30,
    });

    try testing.expect(view.has_scrollbar);
    try testing.expect(!view.has_horizontal_scrollbar);
    try testing.expectEqual(@as(usize, 19), view.viewportWidth());
    try testing.expectEqual(@as(usize, 19), view.contentExtentWidth());
    try testing.expectEqual(@as(usize, 0), view.maxScrollX());
    var wheel = dom.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_x = 1 };
    doc.dispatchMouse(view.rootNode(), &wheel);
    try testing.expectEqual(@as(usize, 0), view.scrollLeft());
    try testing.expectEqual(@as(f32, 0), view.content.style().translate_x);

    // Retained vertical-only views reconfigured in place behave the same way.
    try view.reconfigure(.{
        .width = 20,
        .height = 8,
        .content_height = 30,
    });
    try testing.expectEqual(@as(usize, 19), view.viewportWidth());
    try testing.expectEqual(@as(usize, 19), view.contentExtentWidth());
    try testing.expectEqual(@as(usize, 0), view.maxScrollX());
    doc.dispatchMouse(view.rootNode(), &wheel);
    try testing.expectEqual(@as(usize, 0), view.scrollLeft());
    try testing.expectEqual(@as(f32, 0), view.content.style().translate_x);
}

test "scrolling past a long line leaves the first screen row clear for a shorter heading" {
    const t = std.testing;
    var window = try ui.Window.init(t.allocator, .{ .cols = 32, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var view: ScrollView = undefined;
    try view.init(doc, root, .{ .width = doc.cols, .height = doc.rows, .content_height = 4 });
    const content = view.contentNode();
    const code = try content.appendChild(try doc.createElement(.pre));
    _ = try code.appendText("an underline-ish style");
    const heading = try content.appendChild(try doc.createElement(.h6));
    _ = try heading.appendText("h6 Heading");
    const paragraph = try content.appendChild(try doc.createElement(.p));
    try paragraph.setStyle(.{ .margin = .{ .top = .{ .cells = 1 } } });
    _ = try paragraph.appendText("After");

    for ([_]usize{ 0, 1, 2, 1 }, [_][]const u8{ "an underline-ish style", "h6 Heading", "", "h6 Heading" }) |offset, expected| {
        _ = view.scrollTo(offset);
        try window.paintFrame();
        const first = try window.grid().rowText(t.allocator, 0);
        defer t.allocator.free(first);
        try t.expectEqualStrings(expected, std.mem.trimEnd(u8, first, " "));
    }
}

test "scroll view preserves offsets and recomputes thumbs across extent changes" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 20 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 11,
        .height = 11,
        .content_width = 20,
        .content_height = 20,
        .horizontal_scrollbar = true,
    });
    try testing.expect(view.scrollTo(10));
    try testing.expect(view.scrollToX(10));

    view.setContentSize(30, 30);
    try testing.expectEqual(@as(usize, 10), view.scrollTop());
    try testing.expectEqual(@as(usize, 10), view.scrollLeft());
    try testing.expectEqual(@as(f32, -10), view.content.style().translate_y);
    try testing.expectEqual(@as(f32, -10), view.content.style().translate_x);
    try testing.expectEqual(@as(f64, 3), view.thumb.?.style().top.?.cells);
    try testing.expectEqual(@as(f64, 3), view.horizontal_thumb.?.style().left.?.cells);

    view.setViewportRect(0, 0, 16, 16);
    try testing.expectEqual(@as(usize, 10), view.scrollTop());
    try testing.expectEqual(@as(usize, 10), view.scrollLeft());
    try testing.expectEqual(@as(f64, 5), view.thumb.?.style().top.?.cells);
    try testing.expectEqual(@as(f64, 5), view.horizontal_thumb.?.style().left.?.cells);

    view.setContentSize(20, 20);
    try testing.expectEqual(@as(usize, 5), view.scrollTop());
    try testing.expectEqual(@as(usize, 5), view.scrollLeft());
    try testing.expectEqual(@as(f32, -5), view.content.style().translate_y);
    try testing.expectEqual(@as(f32, -5), view.content.style().translate_x);
    try testing.expectEqual(@as(f64, 4), view.thumb.?.style().top.?.cells);
    try testing.expectEqual(@as(f64, 4), view.horizontal_thumb.?.style().left.?.cells);
}

test "scroll view without overflow has no scrollbar" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 10,
        .content_height = 4,
    });

    try testing.expect(!view.has_scrollbar);
    try testing.expectEqual(@as(usize, 20), view.viewportWidth());
    try testing.expect(view.thumb == null);
    try testing.expect(!view.scrollBy(5));
    try testing.expectEqual(@as(usize, 0), view.scrollTop());
}

test "scroll view honours wide scrollbars and initial scroll" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 8,
        .content_height = 30,
        .initial_scroll = 100,
        .scrollbar_width = 2,
    });

    try testing.expectEqual(@as(usize, 18), view.viewportWidth());
    try testing.expectEqual(@as(usize, 22), view.scrollTop());
    const thumb_width = switch (view.thumb.?.style().width.?) {
        .cells => |value| value,
        else => -1,
    };
    try testing.expectEqual(@as(f64, 2), thumb_width);
}

test "scroll view keeps configured bar widths on resize" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 8,
        .content_width = 60,
        .content_height = 30,
        .scrollbar_width = 2,
        .horizontal_scrollbar = true,
        .horizontal_scrollbar_height = 2,
    });

    try testing.expect(view.has_scrollbar);
    try testing.expect(view.has_horizontal_scrollbar);
    try testing.expectEqual(@as(usize, 18), view.viewportWidth());

    view.setViewportRect(1, 2, 30, 10);

    try testing.expectEqual(@as(usize, 28), view.viewportWidth());
    try testing.expectEqual(@as(usize, 8), view.viewport_height);

    const track_left = switch (view.track.?.style().left.?) {
        .cells => |value| value,
        else => -1,
    };
    const track_width = switch (view.track.?.style().width.?) {
        .cells => |value| value,
        else => -1,
    };
    try testing.expectEqual(@as(f64, 28), track_left);
    try testing.expectEqual(@as(f64, 2), track_width);

    const horizontal_top = switch (view.horizontal_track.?.style().top.?) {
        .cells => |value| value,
        else => -1,
    };
    const horizontal_height = switch (view.horizontal_track.?.style().height.?) {
        .cells => |value| value,
        else => -1,
    };
    try testing.expectEqual(@as(f64, 8), horizontal_top);
    try testing.expectEqual(@as(f64, 2), horizontal_height);
}

test "scroll view scrollbar drags with pointer capture and reports user scroll" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 8 },
    });
    doc.setRoot(root);

    const State = struct {
        updates: usize = 0,
        top: usize = 0,
        fn onScroll(context: ?*anyopaque, _: usize, top: usize) void {
            const state: *@This() = @ptrCast(@alignCast(context orelse return));
            state.updates += 1;
            state.top = top;
        }
    };
    var state = State{};
    var view: ScrollView = undefined;
    try view.init(doc, root, .{
        .width = 10,
        .height = 4,
        .content_height = 10,
        .on_scroll = .{ .context = &state, .callback = State.onScroll },
    });
    // Track column is x=9..10; thumb starts at row 0 with height 1.
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 9, .y = 0 };
    _ = try window.dispatchMouseAt(&down);
    try testing.expect(doc.pointer_capture != null);
    try testing.expectEqual(@as(usize, 0), view.scrollTop());

    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = 9, .y = 3 };
    _ = try window.dispatchMouseAt(&move);
    try testing.expectEqual(@as(usize, 6), view.scrollTop());
    try testing.expectEqual(@as(usize, 6), state.top);
    try testing.expect(state.updates > 0);

    // Pointer capture keeps the drag alive outside the viewport.
    var outside = ui.MouseEvent{ .kind = .move, .button = .left, .x = 19, .y = 7 };
    _ = try window.dispatchMouseAt(&outside);
    try testing.expectEqual(@as(usize, 6), view.scrollTop());
    try testing.expect(doc.pointer_capture != null);

    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 19, .y = 7 };
    _ = try window.dispatchMouseAt(&up);
    try testing.expect(doc.pointer_capture == null);
    try testing.expect(view.scrollbar_drag == null);

    // A track press centers the slider and can continue dragging.
    _ = view.scrollTo(0);
    var track_down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&track_down);
    try testing.expect(view.scrollTop() > 0);
    try testing.expect(view.scrollbar_drag != null);
    var track_up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&track_up);
    try testing.expect(view.scrollbar_drag == null);

    // scrollByPage pages on a track press, then continues as a drag.
    _ = view.scrollTo(0);
    view.scroll_by_page = true;
    var paged_down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&paged_down);
    try testing.expectEqual(@as(usize, 4), view.scrollTop());
    var paged_up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&paged_up);
    try testing.expectEqual(@as(usize, 4), view.scrollTop());
}

test "scroll view fitWidth reserves the bar in its own column" {
    const testing = std.testing;

    const grown = ScrollView.fitWidth(30, 1, true, 80);
    try testing.expectEqual(@as(usize, 33), grown.width);
    try testing.expectEqual(@as(usize, 31), grown.body_width);
    try testing.expectEqual(@as(usize, 30), grown.content_width);

    const plain = ScrollView.fitWidth(30, 1, false, 80);
    try testing.expectEqual(@as(usize, 32), plain.width);
    try testing.expectEqual(@as(usize, 30), plain.body_width);
    try testing.expectEqual(@as(usize, 30), plain.content_width);

    // At the maximum width the bar keeps its column and the content narrows.
    const narrow = ScrollView.fitWidth(30, 1, true, 30);
    try testing.expectEqual(@as(usize, 30), narrow.width);
    try testing.expectEqual(@as(usize, 28), narrow.body_width);
    try testing.expectEqual(@as(usize, 27), narrow.content_width);
}

test "scroll view scrolls horizontally with wheel and bar" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 8,
        .content_width = 50,
        .content_height = 7,
        .horizontal_scrollbar = true,
    });

    try testing.expect(view.has_horizontal_scrollbar);
    try testing.expectEqual(@as(usize, 7), view.viewport_height);
    try testing.expectEqual(@as(usize, 30), view.maxScrollX());
    try testing.expectEqual(@as(usize, 0), view.scrollLeft());
    try testing.expectEqual(@as(f32, 0), view.content.style().translate_x);
    try testing.expect(view.horizontal_thumb != null);

    var wheel = dom.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_x = 4 };
    doc.dispatchMouse(view.rootNode(), &wheel);
    try testing.expect(wheel.default_prevented);
    try testing.expectEqual(@as(usize, 4), view.scrollLeft());
    try testing.expectEqual(@as(f32, -4), view.content.style().translate_x);

    _ = view.scrollToX(1000);
    try testing.expectEqual(@as(usize, 30), view.scrollLeft());
    _ = view.scrollToX(0);
    try testing.expectEqual(@as(usize, 0), view.scrollLeft());
}

test "scroll view splits wheel axes and honors external callbacks" {
    const testing = std.testing;
    var doc = try Document.init(testing.allocator, .{ .cols = 40, .rows = 12 });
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

    const State = struct {
        scroll_left: usize = 0,
        scroll_top: usize = 0,
        calls: usize = 0,
        fn onScroll(context: ?*anyopaque, left: usize, top: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.calls += 1;
            self.scroll_left = left;
            self.scroll_top = top;
        }
    };
    var state = State{};

    var view: ScrollView = undefined;
    try view.init(&doc, root, .{
        .width = 20,
        .height = 8,
        .content_width = 50,
        .content_height = 30,
        .horizontal_scrollbar = true,
        .on_scroll = .{ .context = &state, .callback = State.onScroll },
    });

    var wheel = dom.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_x = 2, .delta_y = 1 };
    doc.dispatchMouse(view.rootNode(), &wheel);
    try testing.expectEqual(@as(usize, 2), state.scroll_left);
    try testing.expectEqual(@as(usize, 1), state.scroll_top);
    try testing.expectEqual(@as(usize, 1), state.calls);

    // Programmatic scrolling does not notify; hosts sync their own authority.
    _ = view.scrollToX(5);
    _ = view.scrollBy(2);
    try testing.expectEqual(@as(usize, 1), state.calls);

    // A wheel that cannot move either axis is left for the host.
    _ = view.scrollToX(0);
    _ = view.scrollTo(0);
    var blocked = dom.MouseEvent{ .kind = .wheel, .x = 2, .y = 2, .delta_x = -1, .delta_y = -1 };
    doc.dispatchMouse(view.rootNode(), &blocked);
    try testing.expect(!blocked.default_prevented);
    try testing.expectEqual(@as(usize, 1), state.calls);
}

test "horizontal scrollbar captures drags and can be removed without disabling scrolling" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 8 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var view: ScrollView = undefined;
    try view.init(doc, root, .{
        .width = 10,
        .height = 3,
        .content_width = 30,
        .content_height = 2,
        .scrollbar = false,
        .horizontal_scrollbar = true,
    });
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = 2 };
    _ = try window.dispatchMouseAt(&down);
    try testing.expect(view.horizontal_track.?.hasPointerCapture());
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = 19, .y = 7 };
    _ = try window.dispatchMouseAt(&move);
    try testing.expectEqual(20, view.scrollLeft());
    try view.setHorizontalScrollbar(false, null, view.thumb_color);
    try testing.expect(doc.pointer_capture == null);
    try testing.expect(view.horizontal_track == null);
    try testing.expectEqual(3, view.viewport_height);
    try testing.expect(view.scrollToX(4));
    try testing.expectEqual(4, view.scrollLeft());

    try view.setHorizontalScrollbar(true, null, view.thumb_color);
    const track = view.horizontal_track.?;
    view.setVisibility(.hidden, .hidden);
    try testing.expectEqual(.none, track.style().display.?);
    try testing.expect(view.scrollToX(0));
    view.setVisibility(.hidden, .visible);
    try testing.expectEqual(.block, track.style().display.?);
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&press);
    try testing.expectEqual(20, view.scrollLeft());
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&up);
    try testing.expect(!view.isScrollbarDragging());
}

test "horizontal scrollbar paints lower half blocks with the track and thumb foregrounds" {
    const testing = std.testing;
    var window = try ui.Window.init(testing.allocator, .{ .cols = 20, .rows = 6 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const track = ui.scroll_view.default_track_color;
    const thumb = ui.scroll_view.default_thumb_color;
    const background = ui.Color{ .r = 10, .g = 20, .b = 30 };
    var view: ScrollView = undefined;
    try view.init(doc, root, .{
        .width = 10,
        .height = 3,
        .content_width = 20,
        .content_height = 2,
        .horizontal_scrollbar = true,
        .background = background,
        .track_color = track,
        .thumb_color = thumb,
    });
    try window.paintFrame();
    const grid = window.grid();
    for (0..10) |x| {
        const i = grid.index(x, 2);
        try testing.expectEqual(@as(u32, '▄'), grid.cluster[i]);
        try testing.expectEqual(ui.cell.packColor(if (x < 5) thumb else track), grid.fg[i]);
        try testing.expectEqual(ui.cell.packColor(background), grid.bg[i]);
    }

    view.setViewportRect(0, 0, 12, 3);
    view.setContentSize(36, 2);
    try testing.expect(view.scrollToX(view.maxScrollX()));
    try window.paintFrame();
    const resized = window.grid();
    for (0..12) |x| {
        const i = resized.index(x, 2);
        try testing.expectEqual(@as(u32, '▄'), resized.cluster[i]);
        try testing.expectEqual(ui.cell.packColor(if (x < 8) track else thumb), resized.fg[i]);
    }

    // A transparent track leaves the preview background visible.
    view.setScrollbarColors(null, thumb, null, null);
    try window.paintFrame();
    const transparent = window.grid();
    try testing.expect(transparent.cluster[transparent.index(0, 2)] != '▄');
    try testing.expectEqual(@as(u32, '▄'), transparent.cluster[transparent.index(11, 2)]);
}
