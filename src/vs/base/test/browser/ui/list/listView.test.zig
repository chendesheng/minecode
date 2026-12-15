// Port of the core viewport cases of
// `src/vs/base/test/browser/ui/list/listView.test.ts`, adapted to DOM rows
// painted through a test-owned `ui.Window`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const ListView = @import("../../../../browser/ui/list/listView.zig").ListView;

const Item = struct {
    label: u21,
    height: f64 = 1,
    template_id: usize = 0,
};

fn getHeight(_: *anyopaque, element: list.Element) f64 {
    const item: *const Item = @ptrCast(@alignCast(element));
    return item.height;
}

fn getTemplateId(_: *anyopaque, element: list.Element) usize {
    const item: *const Item = @ptrCast(@alignCast(element));
    return item.template_id;
}

var renderer_context: u8 = 0;

fn domTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn domItemElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const item: *const Item = @ptrCast(@alignCast(element));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(item.label, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
}

fn itemRenderer() list.DomRenderer {
    return .{
        .context = @ptrCast(&renderer_context),
        .render_template = domTemplate,
        .render_element = domItemElement,
    };
}

fn makeView(allocator: std.mem.Allocator) ListView {
    return ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = getHeight,
        .get_template_id = getTemplateId,
    });
}

const WindowFixture = struct {
    window: ui.Window,
    root: *ui.Node,

    fn init(self: *WindowFixture, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
        self.window = try ui.Window.init(allocator, .{ .cols = cols, .rows = rows });
        errdefer self.window.deinit();
        const doc = self.window.document();
        self.root = try doc.createElement(.div);
        try self.root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = @floatFromInt(rows) },
        });
        doc.setRoot(self.root);
    }

    fn deinit(self: *WindowFixture) void {
        self.window.deinit();
    }

    fn paint(self: *WindowFixture, view: *ListView, rect: ui.Rect) !void {
        try view.renderDom(self.window.document(), self.root, rect, null);
        try self.window.paintFrame();
    }
};

test "ListView: empty viewport" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());
    try testing.expectEqual(@as(usize, 0), view.count());
    try testing.expectEqual(@as(f64, 0), view.maxScroll());
    try testing.expectEqual(@as(?list.Element, null), view.elementAt(0));

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 3));
    try testing.expect(view.domRowCount() == 0);
}

test "ListView: renders visible rows and clips the viewport" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
        .{ .label = 'd' },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    try testing.expectEqual(@as(usize, 4), view.count());
    view.setViewportHeight(3);
    try testing.expectEqual(@as(f64, 1), view.maxScroll());
    try testing.expectEqual(items[1].label, @as(*const Item, @ptrCast(@alignCast(view.elementAt(1).?))).label);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer view.deinit();
    view.setDomRenderer(itemRenderer());
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 3));
    const grid = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 1)]);
    try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 2)]);

    view.scrollBy(1);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 3));
    const grid2 = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'b'), grid2.cluster[grid2.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'c'), grid2.cluster[grid2.index(0, 1)]);
    try testing.expectEqual(@as(u32, 'd'), grid2.cluster[grid2.index(0, 2)]);
}

test "ListView: selection reveals the row" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
        .{ .label = 'd' },
        .{ .label = 'e' },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer view.deinit();
    view.setDomRenderer(itemRenderer());
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 3));
    try testing.expectEqual(@as(f64, 0), view.scroll_top);

    view.setSelection(4);
    try testing.expectEqual(@as(usize, 4), view.selection().?);
    try testing.expectEqual(@as(f64, 2), view.scroll_top);

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 3));
    const grid2 = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'c'), grid2.cluster[grid2.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'e'), grid2.cluster[grid2.index(0, 2)]);
}

test "ListView: dynamic row heights participate in geometry" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{
        .{ .label = 'a', .height = 2 },
        .{ .label = 'b', .height = 2 },
        .{ .label = 'c', .height = 2 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    view.setViewportHeight(5);
    try testing.expectEqual(@as(f64, 1), view.maxScroll());
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer view.deinit();
    view.setDomRenderer(itemRenderer());
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 5));
    const grid = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 2)]);
    try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 4)]);

    view.scrollBy(2);
    try testing.expectEqual(@as(f64, 1), view.scroll_top);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 5));
    const grid2 = fixture.window.grid();
    try testing.expectEqual(@as(u32, 'b'), grid2.cluster[grid2.index(0, 1)]);
    try testing.expectEqual(@as(u32, 'c'), grid2.cluster[grid2.index(0, 3)]);
}

test "ListView: splice replaces and deletes rows" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    defer view.deinit();

    var a = Item{ .label = 'a' };
    var b = Item{ .label = 'b' };
    var c = Item{ .label = 'c' };
    var refs = [_]list.Element{ @ptrCast(&a), @ptrCast(&b) };
    try view.splice(0, 0, &refs);
    try testing.expectEqual(@as(usize, 2), view.count());

    var replacement = [_]list.Element{@ptrCast(&c)};
    try view.splice(1, 1, &replacement);
    try testing.expectEqual(@as(usize, 2), view.count());
    try testing.expectEqual(c.label, @as(*const Item, @ptrCast(@alignCast(view.elementAt(1).?))).label);

    try view.splice(0, 2, &.{});
    try testing.expectEqual(@as(usize, 0), view.count());
}

const DomCounter = struct {
    templates: usize = 0,
    elements: usize = 0,
    disposed: usize = 0,
    disposed_elements: usize = 0,
};

fn countTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const counter: *DomCounter = @ptrCast(@alignCast(context));
    counter.templates += 1;
    _ = try container.appendText("row");
    return context;
}

fn domElement(
    context: *anyopaque,
    _: list.Element,
    _: usize,
    _: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const counter: *DomCounter = @ptrCast(@alignCast(context));
    counter.elements += 1;
}

fn domDisposeTemplate(context: *anyopaque, _: *anyopaque) void {
    const counter: *DomCounter = @ptrCast(@alignCast(context));
    counter.disposed += 1;
}

fn domDisposeElement(context: *anyopaque, _: list.Element, _: usize, _: *anyopaque) void {
    const counter: *DomCounter = @ptrCast(@alignCast(context));
    counter.disposed_elements += 1;
}

test "ListView: DOM rows reuse their template while the window is stable" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
        .{ .label = 'd' },
        .{ .label = 'e' },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var counter = DomCounter{};
    view.setDomRenderer(.{
        .context = @ptrCast(&counter),
        .render_template = countTemplate,
        .render_element = domElement,
        .dispose_template = domDisposeTemplate,
        .dispose_element = domDisposeElement,
    });

    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    defer view.deinit();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 10 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 3), counter.templates);
    try testing.expectEqual(@as(usize, 3), counter.elements);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());

    // A repaint over the same window reuses every row template.
    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 3), counter.templates);
    try testing.expectEqual(@as(usize, 6), counter.elements);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());

    // Scrolling removes the row that left the window and creates only the
    // entering row; the shared rows keep their templates.
    view.scrollBy(1);
    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 4), counter.templates);
    try testing.expectEqual(@as(usize, 1), counter.disposed);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());

    // Replacing an element disposes its old template and element binding; the
    // other visible rows keep their nodes.
    counter.disposed_elements = 0;
    var replacement = Item{ .label = 'f' };
    try view.splice(2, 1, &.{@ptrCast(&replacement)});
    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 1), counter.disposed_elements);
    try testing.expectEqual(@as(usize, 5), counter.templates);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());
}

const TemplateCounter = struct {
    templates: [2]usize = .{ 0, 0 },
    elements: [2]usize = .{ 0, 0 },
    disposed_templates: [2]usize = .{ 0, 0 },
    disposed_elements: [2]usize = .{ 0, 0 },
};

const TemplateContext = struct {
    counter: *TemplateCounter,
    id: usize,
};

fn switchTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *TemplateContext = @ptrCast(@alignCast(context));
    self.counter.templates[self.id] += 1;
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn switchElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *TemplateContext = @ptrCast(@alignCast(context));
    self.counter.elements[self.id] += 1;
    const item: *const Item = @ptrCast(@alignCast(element));
    const text: *ui.Node = @ptrCast(@alignCast(template));
    var buffer: [16]u8 = undefined;
    const value = std.fmt.bufPrint(&buffer, "{c}{d}", .{ @as(u8, @intCast(item.label)), self.id }) catch return error.InvalidCodepoint;
    try text.setTextContent(value);
}

fn switchDisposeElement(context: *anyopaque, _: list.Element, _: usize, _: *anyopaque) void {
    const self: *TemplateContext = @ptrCast(@alignCast(context));
    self.counter.disposed_elements[self.id] += 1;
}

fn switchDisposeTemplate(context: *anyopaque, _: *anyopaque) void {
    const self: *TemplateContext = @ptrCast(@alignCast(context));
    self.counter.disposed_templates[self.id] += 1;
}

test "ListView: delegate template id changes select and dispose the matching template" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{ .{ .label = 'a' }, .{ .label = 'b', .template_id = 1 } };
    var refs = [_]list.Element{ @ptrCast(&items[0]), @ptrCast(&items[1]) };
    try view.splice(0, 0, &refs);

    var counter = TemplateCounter{};
    var context0 = TemplateContext{ .counter = &counter, .id = 0 };
    var context1 = TemplateContext{ .counter = &counter, .id = 1 };
    try view.setDomRenderers(&.{
        .{
            .context = @ptrCast(&context0),
            .template_id = 0,
            .render_template = switchTemplate,
            .render_element = switchElement,
            .dispose_template = switchDisposeTemplate,
            .dispose_element = switchDisposeElement,
        },
        .{
            .context = @ptrCast(&context1),
            .template_id = 1,
            .render_template = switchTemplate,
            .render_element = switchElement,
            .dispose_template = switchDisposeTemplate,
            .dispose_element = switchDisposeElement,
        },
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 2);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 2));
    try testing.expectEqual(@as(usize, 1), counter.templates[0]);
    try testing.expectEqual(@as(usize, 1), counter.templates[1]);
    try testing.expectEqual(@as(usize, 1), counter.elements[0]);
    try testing.expectEqual(@as(usize, 1), counter.elements[1]);
    {
        const grid = fixture.window.grid();
        const first = try grid.rowText(allocator, 0);
        defer allocator.free(first);
        const second = try grid.rowText(allocator, 1);
        defer allocator.free(second);
        try testing.expect(std.mem.startsWith(u8, first, "a0"));
        try testing.expect(std.mem.startsWith(u8, second, "b1"));
    }

    // Changing the delegate template id for the same visible element disposes
    // the old element/template pair and creates the newly selected template.
    items[0].template_id = 1;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 2));
    try testing.expectEqual(@as(usize, 1), counter.disposed_elements[0]);
    try testing.expectEqual(@as(usize, 1), counter.disposed_templates[0]);
    try testing.expectEqual(@as(usize, 2), counter.templates[1]);
    try testing.expectEqual(@as(usize, 0), counter.disposed_templates[1]);
    try testing.expectEqual(@as(usize, 2), view.domRowCount());
    {
        const grid = fixture.window.grid();
        const first = try grid.rowText(allocator, 0);
        defer allocator.free(first);
        try testing.expect(std.mem.startsWith(u8, first, "a1"));
        const second = try grid.rowText(allocator, 1);
        defer allocator.free(second);
        try testing.expect(std.mem.startsWith(u8, second, "b1"));
    }

    // Switching back reuses the other template id again and replaces only the
    // changed row; the unchanged row keeps its template binding.
    items[0].template_id = 0;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 2));
    try testing.expectEqual(@as(usize, 2), counter.templates[0]);
    try testing.expectEqual(@as(usize, 1), counter.disposed_templates[1]);
    try testing.expectEqual(@as(usize, 1), counter.disposed_templates[0]);
    try testing.expectEqual(@as(usize, 2), counter.elements[0]);
    try testing.expectEqual(@as(usize, 1), counter.disposed_elements[1]);
}

test "ListView: event targeting stops at the rows container and scrollable boundary" {
    const allocator = testing.allocator;
    var view = makeView(allocator);

    var items = [_]Item{ .{ .label = 'a' }, .{ .label = 'b' } };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);
    var counter = DomCounter{};
    view.setDomRenderer(.{
        .context = &counter,
        .render_template = countTemplate,
        .render_element = domElement,
    });

    var doc = try ui.Document.init(allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    defer view.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const outer_row = try doc.createElement(.div);
    try outer_row.setAttribute("data-index", "41");
    _ = try root.appendChild(outer_row);
    try view.renderDom(&doc, outer_row, ui.Rect.fromFloats(0, 0, 10, 3), null);

    const host = &view.dom_host.?;
    const rows_container = host.scroll_view.contentNode();
    const viewport = host.scroll_view.viewport;
    // A data-index above the rows container belongs to the viewport, not to
    // an item of this list. The walk stops at the container boundary.
    try viewport.setAttribute("data-index", "17");
    const gap = try doc.createElement(.span);
    _ = try rows_container.appendChild(gap);
    var event = ui.MouseEvent{ .kind = .down, .x = 0, .y = 0, .target = gap, .current_target = root };
    try testing.expectEqual(@as(?usize, null), view.getItemIndexFromEventTarget(&event));

    // The outer indexed row contains the nested list but is outside its
    // scrollable element, so it cannot become the nested list's selection.
    const outside = try doc.createElement(.span);
    _ = try outer_row.appendChild(outside);
    event.target = outside;
    event.current_target = root;
    try testing.expectEqual(@as(?usize, null), view.getItemIndexFromEventTarget(&event));

    // A target inside a real row still resolves through a nested node.
    const first_row = host.rows.items[0].node;
    const nested = try doc.createElement(.span);
    _ = try first_row.appendChild(nested);
    event.target = nested;
    try testing.expectEqual(@as(?usize, 0), view.getItemIndexFromEventTarget(&event));
}

test "ListView: all rows get disposed" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const container = try doc.createElement(.div);
    doc.setRoot(container);

    var counter = DomCounter{};
    var items: [100]Item = @splat(.{ .label = 'a' });
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = item;
    {
        var view = makeView(allocator);
        defer view.deinit();
        view.setDomRenderer(.{
            .context = &counter,
            .render_template = countTemplate,
            .render_element = domElement,
            .dispose_template = domDisposeTemplate,
            .dispose_element = domDisposeElement,
        });
        try testing.expectEqual(@as(usize, 0), counter.templates);
        try view.splice(0, 0, &refs);
        try view.renderDom(&doc, container, ui.Rect.fromFloats(0, 0, 20, 10), null);
        try testing.expectEqual(@as(usize, 10), counter.templates);
        try testing.expect(container.firstChild() != null);
    }
    try testing.expectEqual(counter.templates, counter.disposed_elements);
    try testing.expectEqual(counter.templates, counter.disposed);
    try testing.expect(container.firstChild() == null);
}
