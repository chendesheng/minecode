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
    // fits, rebuilding the view without leaking row bookkeeping.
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
