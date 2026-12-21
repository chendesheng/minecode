const std = @import("std");
const testing = std.testing;
const ui = @import("ui");

const Counter = struct {
    templates: usize = 0,
    elements: usize = 0,
    disposed: usize = 0,
    disposed_elements: usize = 0,
    last_index: usize = 0,
};

const Template = struct {
    text: *ui.Node,
};

fn makeRenderer(counter: *Counter) ui.RowRenderer {
    return .{
        .context = @ptrCast(counter),
        .render_template = renderTemplate,
        .render_element = renderElement,
        .dispose_element = disposeElement,
        .dispose_template = disposeTemplate,
    };
}

fn renderTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const counter: *Counter = @ptrCast(@alignCast(context));
    counter.templates += 1;
    const template = try container.ownerDocument().arena.allocator().create(Template);
    const text = try container.appendText("x");
    template.* = .{ .text = text };
    return @ptrCast(template);
}

fn renderElement(
    context: *anyopaque,
    _: ui.list_view_dom.Element,
    index: usize,
    template_ptr: *anyopaque,
    _: ui.RowDetails,
) anyerror!void {
    const counter: *Counter = @ptrCast(@alignCast(context));
    const template: *Template = @ptrCast(@alignCast(template_ptr));
    counter.elements += 1;
    counter.last_index = index;
    var buffer: [8]u8 = undefined;
    const label = std.fmt.bufPrint(&buffer, "{d}", .{index}) catch "?";
    try template.text.setTextContent(label);
}

fn disposeElement(context: *anyopaque, _: ui.list_view_dom.Element, _: usize, _: *anyopaque) void {
    const counter: *Counter = @ptrCast(@alignCast(context));
    counter.disposed_elements += 1;
}

fn disposeTemplate(context: *anyopaque, _: *anyopaque) void {
    const counter: *Counter = @ptrCast(@alignCast(context));
    counter.disposed += 1;
}

var element_sentinel: u8 = 0;

fn placement(index: usize, element: *const anyopaque) ui.RowPlacement {
    return .{ .index = index, .element = element, .top = @floatFromInt(index), .height = 1 };
}

const RowIdentity = struct {
    node: *ui.Node,
    template: *anyopaque,
};

fn rowIdentity(host: *ui.RowHost, index: usize) ?RowIdentity {
    for (host.rows.items) |row| {
        if (row.index == index) return .{ .node = row.node, .template = row.template };
    }
    return null;
}

test "RowHost: materializes the visible window and recycles stable rows" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    var counter = Counter{};
    var host = try ui.RowHost.init(allocator, &doc, root, makeRenderer(&counter), .{
        .width = 10,
        .height = 3,
        .content_height = 5,
    });
    defer host.deinit();
    defer host.destroy();

    const elements = [_]*const anyopaque{ @ptrCast(&element_sentinel), @ptrCast(&element_sentinel), @ptrCast(&element_sentinel) };
    var window = [_]ui.RowPlacement{
        .{ .index = 0, .element = elements[0], .top = 0 },
        .{ .index = 1, .element = elements[1], .top = 1 },
        .{ .index = 2, .element = elements[2], .top = 2 },
    };
    try host.render(5, 0, &window, .{});
    try testing.expectEqual(@as(usize, 3), counter.templates);
    try testing.expectEqual(@as(usize, 3), host.rowCount());

    // A stationary repaint reuses every template and element binding.
    try host.render(5, 0, &window, .{});
    try testing.expectEqual(@as(usize, 3), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);

    // Scrolling one row disposes the leaving row and creates only the
    // entering one.
    window[0] = .{ .index = 1, .element = elements[0], .top = 1 };
    window[1] = .{ .index = 2, .element = elements[1], .top = 2 };
    window[2] = .{ .index = 3, .element = elements[2], .top = 3 };
    try host.render(5, 1, window[0..], .{});
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 1), counter.disposed);
    try testing.expectEqual(@as(usize, 3), host.rowCount());

    // The scrollbar appears when the content overflows and disappears when it
    // fits, toggling in place without leaking row bookkeeping.
    try testing.expect(host.scroll_view.hasVerticalScrollbar());
    try host.render(2, 0, window[0..2], .{});
    try testing.expect(!host.scroll_view.hasVerticalScrollbar());
    try testing.expectEqual(@as(usize, 2), host.rowCount());
}

test "RowHost: paints rows at their content positions" {
    const allocator = testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 8, .rows = 3 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 8 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    var counter = Counter{};
    var host = try ui.RowHost.init(allocator, doc, root, makeRenderer(&counter), .{
        .width = 8,
        .height = 3,
        .content_height = 4,
    });
    defer host.deinit();
    defer host.destroy();

    const elements = [_]*const anyopaque{ @ptrCast(&element_sentinel), @ptrCast(&element_sentinel), @ptrCast(&element_sentinel) };
    const window = [_]ui.RowPlacement{
        .{ .index = 0, .element = elements[0], .top = 0 },
        .{ .index = 1, .element = elements[1], .top = 1 },
        .{ .index = 2, .element = elements[2], .top = 2 },
    };
    try host.render(4, 0, &window, .{});
    try surface.paintFrame();
    const grid = surface.grid();
    try testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, '2'), grid.cluster[grid.index(0, 2)]);

    // The scrollbar owns its own column on the right.
    try testing.expectEqual(@as(usize, 7), host.contentWidth());
}

test "RowHost: sticky rows live in an overlay above the scrolling content" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 4 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);

    var counter = Counter{};
    var host = try ui.RowHost.init(allocator, &doc, root, makeRenderer(&counter), .{
        .width = 10,
        .height = 4,
        .content_height = 10,
    });
    defer host.deinit();
    defer host.destroy();

    const element: *const anyopaque = @ptrCast(&element_sentinel);
    const window = [_]ui.RowPlacement{placement(0, element)};
    try host.render(10, 0, &window, .{});
    const sticky = [_]ui.StickyRow{
        .{ .index = 3, .element = element, .top = 0 },
        .{ .index = 4, .element = element, .top = 1, .last = true },
    };
    try host.renderSticky(&sticky);
    try testing.expectEqual(@as(usize, 2), host.stickyRowCount());
    const overlay = host.sticky_root orelse return error.MissingOverlay;
    try testing.expect(overlay.parent == host.root);
    // The overlay covers only the pinned rows, leaving rows below hittable.
    try testing.expectEqual(@as(f32, 2), overlay.style().height.?.cells);
    var children: usize = 0;
    var child = overlay.firstChild();
    while (child) |node| : (child = node.nextSibling()) children += 1;
    try testing.expectEqual(@as(usize, 2), children);

    // The same sticky window reuses its nodes.
    try host.renderSticky(&sticky);
    try testing.expectEqual(@as(usize, 2), host.stickyRowCount());

    try host.renderSticky(&.{});
    try testing.expectEqual(@as(usize, 0), host.stickyRowCount());
    try testing.expect(host.sticky_root == null);
}

test "RowHost: placement template id selects renderer and disposes changed templates" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    var counter0 = Counter{};
    var counter1 = Counter{};
    var renderer0 = makeRenderer(&counter0);
    renderer0.template_id = 0;
    var renderer1 = makeRenderer(&counter1);
    renderer1.template_id = 1;

    var host = try ui.RowHost.init(allocator, &doc, root, renderer0, .{
        .width = 10,
        .height = 3,
        .content_height = 2,
    });
    defer host.deinit();
    defer host.destroy();
    try host.setRenderers(&.{ renderer0, renderer1 });

    const element: *const anyopaque = @ptrCast(&element_sentinel);
    var placements = [_]ui.RowPlacement{
        .{ .index = 0, .element = element, .top = 0, .template_id = 0 },
        .{ .index = 1, .element = element, .top = 1, .template_id = 1 },
    };
    try host.render(2, 0, &placements, .{});
    try testing.expectEqual(@as(usize, 1), counter0.templates);
    try testing.expectEqual(@as(usize, 1), counter1.templates);
    try testing.expectEqual(@as(usize, 2), host.rowCount());

    // Stable placement ids reuse both renderer templates.
    try host.render(2, 0, &placements, .{});
    try testing.expectEqual(@as(usize, 1), counter0.templates);
    try testing.expectEqual(@as(usize, 1), counter1.templates);
    try testing.expectEqual(@as(usize, 2), counter0.elements);
    try testing.expectEqual(@as(usize, 2), counter1.elements);

    // The same element changing its delegate template id disposes the old
    // element/template pair and recreates the row with the newly selected one.
    placements[0].template_id = 1;
    try host.render(2, 0, &placements, .{});
    try testing.expectEqual(@as(usize, 1), counter0.disposed_elements);
    try testing.expectEqual(@as(usize, 1), counter0.disposed);
    try testing.expectEqual(@as(usize, 0), counter1.disposed);
    try testing.expectEqual(@as(usize, 2), counter1.templates);
    try testing.expectEqual(@as(usize, 2), host.rowCount());

    placements[0].template_id = 0;
    try host.render(2, 0, &placements, .{});
    try testing.expectEqual(@as(usize, 1), counter1.disposed_elements);
    try testing.expectEqual(@as(usize, 1), counter1.disposed);
    try testing.expectEqual(@as(usize, 2), counter0.templates);
    try testing.expectEqual(@as(usize, 2), host.rowCount());
}

test "RowHost: geometry changes retain visible rows and scrollbar toggles keep templates" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 16, .rows = 8 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 16 },
        .height = .{ .cells = 8 },
    });
    doc.setRoot(root);

    var counter = Counter{};
    var host = try ui.RowHost.init(allocator, &doc, root, makeRenderer(&counter), .{
        .width = 12,
        .height = 4,
        .content_height = 8,
    });
    defer host.deinit();
    defer host.destroy();

    var sentinels = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var elements: [8]*const anyopaque = undefined;
    for (&sentinels, 0..) |*sentinel, index| elements[index] = @ptrCast(sentinel);
    var window: [4]ui.RowPlacement = undefined;
    for (&window, 0..) |*item, index| item.* = placement(index, elements[index]);
    try host.render(8, 0, &window, .{});
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expect(host.scroll_view.hasVerticalScrollbar());
    try testing.expectEqual(@as(usize, 11), host.contentWidth());
    const original_root = host.root.?;
    const row0 = rowIdentity(&host, 0).?;
    const row1 = rowIdentity(&host, 1).?;

    // A stationary repaint changes no template, node or root.
    try host.render(8, 0, &window, .{});
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);
    try testing.expectEqual(row0.node, rowIdentity(&host, 0).?.node);
    try testing.expectEqual(row0.template, rowIdentity(&host, 0).?.template);

    // Width and height changes with the same overflow state reflow the same
    // scroll view; every visible row keeps its node and template.
    host.options.width = 14;
    host.options.height = 5;
    try host.render(8, 0, &window, .{});
    try testing.expectEqual(original_root, host.root.?);
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);
    try testing.expectEqual(@as(usize, 13), host.contentWidth());
    try testing.expectEqual(row0.node, rowIdentity(&host, 0).?.node);
    try testing.expectEqual(row0.template, rowIdentity(&host, 0).?.template);

    // Shrinking the content to the viewport height hides the scrollbar
    // without rebuilding the root, rows or templates.
    try host.render(4, 0, &window, .{});
    try testing.expect(!host.scroll_view.hasVerticalScrollbar());
    try testing.expectEqual(original_root, host.root.?);
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);
    try testing.expectEqual(@as(usize, 14), host.contentWidth());
    try testing.expectEqual(row0.node, rowIdentity(&host, 0).?.node);

    // Growing it back shows the scrollbar and keeps the same nodes.
    try host.render(8, 0, &window, .{});
    try testing.expect(host.scroll_view.hasVerticalScrollbar());
    try testing.expectEqual(original_root, host.root.?);
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);
    try testing.expectEqual(row1.node, rowIdentity(&host, 1).?.node);
    try testing.expectEqual(row1.template, rowIdentity(&host, 1).?.template);

    // Moving the window by one row disposes the leaving row and creates only
    // the entering row; the three shared rows keep their nodes and templates.
    const scrolled: [4]ui.RowPlacement = .{
        placement(1, elements[1]),
        placement(2, elements[2]),
        placement(3, elements[3]),
        placement(4, elements[4]),
    };
    try host.render(8, 1, &scrolled, .{});
    try testing.expectEqual(@as(usize, 5), counter.templates);
    try testing.expectEqual(@as(usize, 1), counter.disposed);
    try testing.expect(rowIdentity(&host, 0) == null);
    try testing.expectEqual(row1.node, rowIdentity(&host, 1).?.node);
    try testing.expectEqual(row1.template, rowIdentity(&host, 1).?.template);
    try testing.expect(rowIdentity(&host, 4) != null);
    try testing.expectEqual(@as(usize, 4), host.rowCount());

    // Returning to the first window recreates row 0 with a new template while
    // the row that stayed visible throughout is still the same node.
    try host.render(8, 0, &window, .{});
    try testing.expectEqual(@as(usize, 6), counter.templates);
    try testing.expectEqual(@as(usize, 2), counter.disposed);
    const recreated = rowIdentity(&host, 0).?;
    try testing.expect(recreated.template != row0.template);
    try testing.expect(rowIdentity(&host, 4) == null);
    try testing.expectEqual(row1.node, rowIdentity(&host, 1).?.node);
    try testing.expectEqual(row1.template, rowIdentity(&host, 1).?.template);
}

test "RowHost: scrollbar drag updates the host after init returns by value" {
    const allocator = testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 10 }, .height = .{ .cells = 3 } });
    doc.setRoot(root);

    var counter = Counter{};
    const ScrollCounter = struct {
        calls: usize = 0,
        fn changed(context: ?*anyopaque, _: usize, top: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            if (top > 0) self.calls += 1;
        }
    };
    var scroll_counter = ScrollCounter{};
    var host = try ui.RowHost.init(allocator, doc, root, makeRenderer(&counter), .{
        .width = 10,
        .height = 3,
        .content_height = 10,
        .on_scroll = .{ .context = &scroll_counter, .callback = ScrollCounter.changed },
    });
    defer host.deinit();
    defer host.destroy();

    var elements: [10]*const anyopaque = undefined;
    for (&elements) |*element| element.* = @ptrCast(&element_sentinel);
    var placements: [3]ui.RowPlacement = undefined;
    for (&placements, 0..) |*entry, index| entry.* = placement(index, elements[index]);
    try host.render(10, 0, &placements, .{});
    try window.paintFrame();

    try testing.expect(host.scroll_view.hasVerticalScrollbar());
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = 9, .y = 0 };
    _ = try window.dispatchMouseAt(&down);
    try testing.expect(doc.pointer_capture != null);
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&move);
    try testing.expect(host.scrollTop() > 0);
    try testing.expect(scroll_counter.calls > 0);
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = 9, .y = 2 };
    _ = try window.dispatchMouseAt(&up);
    try testing.expect(doc.pointer_capture == null);
}
