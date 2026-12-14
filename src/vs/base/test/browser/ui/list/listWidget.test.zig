// Port of the core selection/keyboard/wheel cases of
// `src/vs/base/test/browser/ui/list/listWidget.test.ts`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const ListWidget = @import("../../../../browser/ui/list/listWidget.zig").ListWidget;

const Item = struct {
    label: u21,
};

fn getHeight(_: *anyopaque, _: list.Element) f64 {
    return 1;
}

fn getTallHeight(_: *anyopaque, _: list.Element) f64 {
    return 10;
}

fn getTemplateId(_: *anyopaque, _: list.Element) usize {
    return 0;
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

fn makeWidget(allocator: std.mem.Allocator) ListWidget {
    return ListWidget.init(allocator, .{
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

    fn paint(self: *WindowFixture, widget: *ListWidget, rect: ui.Rect) !void {
        try widget.renderDom(self.window.document(), self.root, rect, null);
        try self.window.paintFrame();
    }
};

test "ListWidget: keyboard selection and activation" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);
    defer widget.deinit();

    var items = [_]Item{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
        .{ .label = 'd' },
        .{ .label = 'e' },
    };
    var elements: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| elements[i] = @ptrCast(item);
    try widget.splice(0, 0, &elements);

    widget.setFocus(true);
    try testing.expectEqual(@as(?usize, null), widget.selection());

    var down = ui.KeyEvent{ .key = .down };
    try testing.expect(widget.handleKey(&down));
    try testing.expectEqual(@as(usize, 1), widget.selection().?);

    var end = ui.KeyEvent{ .key = .end };
    try testing.expect(widget.handleKey(&end));
    try testing.expectEqual(@as(usize, 4), widget.selection().?);

    var up = ui.KeyEvent{ .key = .up };
    try testing.expect(widget.handleKey(&up));
    try testing.expectEqual(@as(usize, 3), widget.selection().?);

    var home = ui.KeyEvent{ .key = .home };
    try testing.expect(widget.handleKey(&home));
    try testing.expectEqual(@as(usize, 0), widget.selection().?);
}

test "ListWidget: wheel scrolls independently and click selects" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);

    var items = [_]Item{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
        .{ .label = 'd' },
        .{ .label = 'e' },
    };
    var elements: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| elements[i] = @ptrCast(item);
    try widget.splice(0, 0, &elements);
    widget.setFocus(true);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    defer widget.deinit();
    widget.view.setDomRenderer(itemRenderer());
    const rect = ui.Rect.fromFloats(0, 0, 10, 3);
    try fixture.paint(&widget, rect);
    try testing.expectEqual(@as(f64, 0), widget.view.scroll_top);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    }

    var wheel = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_y = 1 };
    try testing.expect(widget.handleMouse(&wheel));
    try testing.expectEqual(@as(f64, 2), widget.view.scroll_top);
    try testing.expectEqual(@as(?usize, null), widget.selection());
    try fixture.paint(&widget, rect);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 0)]);
        try testing.expectEqual(@as(u32, 'e'), grid.cluster[grid.index(0, 2)]);
    }

    widget.view.setScrollTop(0);
    var down = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    try testing.expect(widget.handleMouse(&down));
    try testing.expectEqual(@as(usize, 1), widget.selection().?);
}

const DetailState = struct {
    rows: [2]list.DomRowDetails = @splat(.{}),
};

fn detailTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("row")));
}

fn detailElement(
    context: *anyopaque,
    _: list.Element,
    index: usize,
    _: *anyopaque,
    details: list.DomRowDetails,
) anyerror!void {
    const state: *DetailState = @ptrCast(@alignCast(context));
    state.rows[index] = details;
}

test "ListWidget: DOM rows receive selection, focus and hover details" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);

    var items = [_]Item{ .{ .label = 'a' }, .{ .label = 'b' } };
    var elements: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| elements[i] = @ptrCast(item);
    try widget.splice(0, 0, &elements);
    widget.setFocus(true);

    var state = DetailState{};
    widget.view.setDomRenderer(.{
        .context = &state,
        .render_template = detailTemplate,
        .render_element = detailElement,
    });
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 2);
    defer fixture.deinit();
    defer widget.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 10, 2);
    try fixture.paint(&widget, rect);
    try testing.expect(!state.rows[0].selected);
    try testing.expect(state.rows[0].focused);

    widget.setSelection(1);
    try fixture.paint(&widget, rect);
    try testing.expect(!state.rows[0].selected);
    try testing.expect(state.rows[1].selected);
    try testing.expect(state.rows[1].focused);

    var move = ui.MouseEvent{ .kind = .move, .x = 1, .y = 0, .target = null };
    try testing.expect(widget.handleMouse(&move));
    try fixture.paint(&widget, rect);
    try testing.expect(state.rows[0].hovered);
    try testing.expect(!state.rows[1].hovered);
    try testing.expect(state.rows[0].list_hovered);
    try testing.expect(!state.rows[0].selected);
    try testing.expect(state.rows[1].selected);

    var leave = ui.MouseEvent{ .kind = .move, .x = 30, .y = 0, .target = null };
    try testing.expect(!widget.handleMouse(&leave));
}

test "ListWidget: activation callback runs on Enter" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);
    defer widget.deinit();

    var item = Item{ .label = 'a' };
    var elements = [_]list.Element{@ptrCast(&item)};
    try widget.splice(0, 0, &elements);
    widget.setFocus(true);
    widget.setSelection(0);

    const State = struct {
        activated: ?usize = null,
        fn activate(context: ?*anyopaque, index: usize) void {
            const state: *@This() = @ptrCast(@alignCast(context orelse return));
            state.activated = index;
        }
    };
    var state = State{};
    widget.activation_context = &state;
    widget.on_activate = State.activate;

    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(widget.handleKey(&enter));
    try testing.expectEqual(@as(?usize, 0), state.activated);
}

test "ListWidget: page up and down" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);
    defer widget.deinit();
    var items: [100]Item = undefined;
    var elements: [100]list.Element = undefined;
    for (&items, &elements) |*item, *element| {
        item.* = .{ .label = 'a' };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);
    widget.setFocus(true);
    widget.setSelection(0);
    widget.prepareRender(ui.Rect.fromFloats(0, 0, 200, 10));

    var page_down = ui.KeyEvent{ .key = .page_down };
    try testing.expect(widget.handleKey(&page_down));
    try testing.expectEqual(@as(?usize, 9), widget.selection());
    try testing.expect(widget.handleKey(&page_down));
    try testing.expectEqual(@as(?usize, 19), widget.selection());
    var page_up = ui.KeyEvent{ .key = .page_up };
    try testing.expect(widget.handleKey(&page_up));
    try testing.expectEqual(@as(?usize, 10), widget.selection());
    try testing.expect(widget.handleKey(&page_up));
    try testing.expectEqual(@as(?usize, 0), widget.selection());
}

test "ListWidget: page up and down with an item taller than the viewport" {
    const allocator = testing.allocator;
    var widget = ListWidget.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = getTallHeight,
        .get_template_id = getTemplateId,
    });
    defer widget.deinit();
    var items: [100]Item = undefined;
    var elements: [100]list.Element = undefined;
    for (&items, &elements) |*item, *element| {
        item.* = .{ .label = 'a' };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);
    widget.setFocus(true);
    widget.setSelection(0);
    widget.prepareRender(ui.Rect.fromFloats(0, 0, 200, 10));

    var page_down = ui.KeyEvent{ .key = .page_down };
    try testing.expect(widget.handleKey(&page_down));
    try testing.expectEqual(@as(?usize, 1), widget.selection());
    var page_up = ui.KeyEvent{ .key = .page_up };
    try testing.expect(widget.handleKey(&page_up));
    try testing.expectEqual(@as(?usize, 0), widget.selection());
}
