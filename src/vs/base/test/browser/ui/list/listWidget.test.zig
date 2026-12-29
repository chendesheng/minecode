// Port of the core selection/keyboard/wheel cases of
// `src/vs/base/test/browser/ui/list/listWidget.test.ts`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const ListWidget = @import("../../../../browser/ui/list/listWidget.zig").ListWidget;
const list_css = @import("../../../../browser/ui/list/media/list_css.zig");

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

test "ListWidget: relative reveal respects padding and preserves the selected rows" {
    var widget = makeWidget(testing.allocator);
    defer widget.deinit();
    var items: [25]Item = @splat(.{ .label = 'a' });
    var elements: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| elements[i] = @ptrCast(item);
    try widget.splice(0, 0, &elements);
    widget.view.setViewportHeight(10);
    widget.setSelectionArray(&.{ 10, 11 });
    widget.setFocusIndices(&.{11});

    widget.reveal(11, 0.5, 1);
    try testing.expectEqual(@as(f64, 6), widget.scrollTop());
    widget.reveal(11, null, 1);
    try testing.expectEqual(@as(f64, 6), widget.scrollTop());
    widget.reveal(11, -1, 1);
    try testing.expectEqual(@as(f64, 10), widget.scrollTop());
    widget.reveal(11, 2, 1);
    try testing.expectEqual(@as(f64, 2), widget.scrollTop());
    try testing.expectEqualSlices(usize, &.{ 10, 11 }, widget.getSelection());
    try testing.expectEqualSlices(usize, &.{11}, widget.getFocus());
}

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

test "ListWidget: wheel scroll applies mouse and fast scroll sensitivities" {
    const allocator = testing.allocator;
    var widget = try ListWidget.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&renderer_context),
            .get_height = getHeight,
            .get_template_id = getTemplateId,
        },
        .{ .horizontal_scrolling = true },
    );
    defer widget.deinit();

    var items: [100]Item = undefined;
    var elements: [items.len]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index % 26)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);
    widget.prepareRender(ui.Rect.fromFloats(0, 0, 10, 3));
    try testing.expectEqual(@as(f64, 1), widget.view.mouse_wheel_scroll_sensitivity);
    try testing.expectEqual(@as(f64, 5), widget.view.fast_scroll_sensitivity);

    var wheel = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_y = 1 };
    try testing.expect(widget.handleMouse(&wheel));
    try testing.expectEqual(@as(f64, 3), widget.view.scroll_top);

    var fast_wheel = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_y = 1, .mods = .{ .alt = true } };
    try testing.expect(widget.handleMouse(&fast_wheel));
    try testing.expectEqual(@as(f64, 18), widget.view.scroll_top);

    try widget.updateOptions(.{
        .mouse_wheel_scroll_sensitivity = 2,
        .fast_scroll_sensitivity = 3,
    });
    widget.view.setScrollTop(0);
    try testing.expect(widget.handleMouse(&wheel));
    try testing.expectEqual(@as(f64, 6), widget.view.scroll_top);
    try testing.expect(widget.handleMouse(&fast_wheel));
    try testing.expectEqual(@as(f64, 24), widget.view.scroll_top);

    // Fractional sensitivities round the wheel delta away from zero.
    try widget.updateOptions(.{
        .mouse_wheel_scroll_sensitivity = 0.5,
        .fast_scroll_sensitivity = 1,
    });
    widget.view.setScrollTop(0);
    try testing.expect(widget.handleMouse(&wheel));
    try testing.expectEqual(@as(f64, 2), widget.view.scroll_top);

    // The same multipliers apply to horizontal wheel deltas.
    try widget.updateOptions(.{
        .mouse_wheel_scroll_sensitivity = 2,
        .fast_scroll_sensitivity = 3,
    });
    widget.view.scroll_width = 100;
    widget.view.render_width = 10;
    widget.view.setScrollLeft(0);
    var horizontal_wheel = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 1, .delta_x = 1 };
    try testing.expect(widget.handleMouse(&horizontal_wheel));
    try testing.expectEqual(@as(usize, 6), widget.view.scrollLeft());
    horizontal_wheel.mods.alt = true;
    try testing.expect(widget.handleMouse(&horizontal_wheel));
    try testing.expectEqual(@as(usize, 24), widget.view.scrollLeft());
}

test "ListWidget: scrollByPage option flows through init and updateOptions" {
    const allocator = testing.allocator;
    var widget = try ListWidget.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&renderer_context),
            .get_height = getHeight,
            .get_template_id = getTemplateId,
        },
        .{ .scroll_by_page = true, .smooth_scrolling = true },
    );
    defer widget.deinit();
    try testing.expect(widget.view.scroll_by_page);
    try testing.expect(widget.view.smooth_scrolling);
    try widget.updateOptions(.{ .smooth_scrolling = false });
    try testing.expect(!widget.view.smooth_scrolling);
    try widget.updateOptions(.{ .scroll_by_page = false });
    try testing.expect(!widget.view.scroll_by_page);
    try widget.updateOptions(.{ .scroll_by_page = true });
    try testing.expect(widget.view.scroll_by_page);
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

test "ListWidget: splice preserves traits after the spliced range" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);

    var items: [10]Item = undefined;
    var elements: [10]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);
    widget.setSelectionArray(&.{ 1, 3, 5, 7 });

    var inserted = [_]Item{ .{ .label = 'x' }, .{ .label = 'y' } };
    var inserted_elements = [2]list.Element{ @ptrCast(&inserted[0]), @ptrCast(&inserted[1]) };
    try widget.splice(3, 1, &inserted_elements);
    try testing.expectEqualSlices(usize, &.{ 1, 6, 8 }, widget.getSelection());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 20);
    defer fixture.deinit();
    defer widget.deinit();
    widget.view.setDomRenderer(itemRenderer());
    try fixture.paint(&widget, ui.Rect.fromFloats(0, 0, 20, 20));

    var rendered: std.ArrayList(usize) = .empty;
    defer rendered.deinit(allocator);
    for (0..widget.count()) |index| {
        const node = widget.view.domElement(index) orelse continue;
        if (node.hasClass(@backingInt(list_css.Class.selected))) try rendered.append(allocator, index);
    }
    try testing.expectEqualSlices(usize, &.{ 1, 6, 8 }, rendered.items);
}

test "ListWidget: shift click extends the selection range" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);

    var items: [5]Item = undefined;
    var elements: [5]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer widget.deinit();
    widget.view.setDomRenderer(itemRenderer());
    try fixture.paint(&widget, ui.Rect.fromFloats(0, 0, 10, 5));

    var first = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    try testing.expect(widget.handleMouse(&first));
    try testing.expectEqualSlices(usize, &.{1}, widget.getSelection());

    var extend = ui.MouseEvent{ .kind = .down, .x = 1, .y = 3, .button = .left, .mods = .{ .shift = true } };
    try testing.expect(widget.handleMouse(&extend));
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, widget.getSelection());
    try fixture.paint(&widget, ui.Rect.fromFloats(0, 0, 10, 5));
    for (0..widget.count()) |index| {
        const node = widget.view.domElement(index) orelse continue;
        try testing.expectEqual(index >= 1 and index <= 3, node.hasClass(@backingInt(list_css.Class.selected)));
    }

    var click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 4, .button = .left };
    try testing.expect(widget.handleMouse(&click));
    try testing.expectEqualSlices(usize, &.{4}, widget.getSelection());
}

test "ListWidget: multiple selection controller decides toggle and range modifiers" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);

    var items: [5]Item = undefined;
    var elements: [5]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 5);
    defer fixture.deinit();
    defer widget.deinit();
    widget.view.setDomRenderer(itemRenderer());
    try fixture.paint(&widget, ui.Rect.fromFloats(0, 0, 10, 5));

    var first = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left };
    try testing.expect(widget.handleMouse(&first));
    try testing.expectEqualSlices(usize, &.{1}, widget.getSelection());

    // The default controller is CtrlCommand mapped to Ctrl by the terminal
    // modifier set; Alt is a plain selection change.
    var ctrl = ui.MouseEvent{ .kind = .down, .x = 1, .y = 3, .button = .left, .mods = .{ .ctrl = true } };
    try testing.expect(widget.handleMouse(&ctrl));
    try testing.expectEqualSlices(usize, &.{ 1, 3 }, widget.getSelection());
    var alt = ui.MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left, .mods = .{ .alt = true } };
    try testing.expect(widget.handleMouse(&alt));
    try testing.expectEqualSlices(usize, &.{0}, widget.getSelection());

    const Controller = struct {
        alt: bool,
        fn single(context: *anyopaque, event: *const ui.MouseEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return if (self.alt) event.mods.alt else event.mods.ctrl;
        }
        fn range(_: *anyopaque, event: *const ui.MouseEvent) bool {
            return event.mods.shift;
        }
    };
    var controller = Controller{ .alt = true };
    widget.multiple_selection_controller = .{
        .context = &controller,
        .is_selection_single_change_event = Controller.single,
        .is_selection_range_change_event = Controller.range,
    };

    var alt_toggle = ui.MouseEvent{ .kind = .down, .x = 1, .y = 2, .button = .left, .mods = .{ .alt = true } };
    try testing.expect(widget.handleMouse(&alt_toggle));
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, widget.getSelection());

    var ignored_ctrl = ui.MouseEvent{ .kind = .down, .x = 1, .y = 4, .button = .left, .mods = .{ .ctrl = true } };
    try testing.expect(widget.handleMouse(&ignored_ctrl));
    try testing.expectEqualSlices(usize, &.{4}, widget.getSelection());

    var extend = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .mods = .{ .shift = true } };
    try testing.expect(widget.handleMouse(&extend));
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4 }, widget.getSelection());

    controller.alt = false;
    var ctrl_toggle = ui.MouseEvent{ .kind = .down, .x = 1, .y = 0, .button = .left, .mods = .{ .ctrl = true } };
    try testing.expect(widget.handleMouse(&ctrl_toggle));
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4, 0 }, widget.getSelection());
}

test "ListWidget: clear selection honors selection navigation and clears the anchor" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);
    defer widget.deinit();
    var items: [8]Item = undefined;
    var elements: [8]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);

    widget.setSelectionArray(&.{ 1, 3, 5 });
    widget.anchor = 3;
    widget.clearSelection(false);
    try testing.expectEqualSlices(usize, &.{}, widget.getSelection());
    try testing.expect(widget.anchor == null);

    widget.setSelectionArray(&.{ 1, 3, 5 });
    widget.anchor = 1;
    widget.clearSelectionWithFocus(true, 3);
    try testing.expectEqualSlices(usize, &.{3}, widget.getSelection());
    try testing.expect(widget.anchor == null);

    widget.setSelectionArray(&.{ 1, 3, 5 });
    widget.anchor = 1;
    widget.clearSelection(true);
    try testing.expectEqualSlices(usize, &.{1}, widget.getSelection());
    try testing.expect(widget.anchor == null);

    widget.setSelection(4);
    widget.anchor = 4;
    widget.clearSelection(true);
    try testing.expectEqualSlices(usize, &.{}, widget.getSelection());
    try testing.expect(widget.anchor == null);
}

test "ListWidget: focus rows are independent from selection and follow keyboard navigation" {
    const allocator = testing.allocator;
    var widget = makeWidget(allocator);
    defer widget.deinit();
    var items: [5]Item = undefined;
    var elements: [5]list.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        element.* = @ptrCast(item);
    }
    try widget.splice(0, 0, &elements);

    widget.setFocus(true);
    widget.setFocusIndices(&.{1});
    try testing.expectEqualSlices(usize, &.{1}, widget.getFocus());
    try testing.expectEqualSlices(usize, &.{}, widget.getSelection());

    // Selection changes do not implicitly rewrite the focus trait.
    widget.setSelectionArray(&.{ 0, 2 });
    try testing.expectEqualSlices(usize, &.{1}, widget.getFocus());
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, widget.getSelection());

    var down = ui.KeyEvent{ .key = .down };
    try testing.expect(widget.handleKey(&down));
    try testing.expectEqualSlices(usize, &.{2}, widget.getFocus());
    try testing.expectEqualSlices(usize, &.{2}, widget.getSelection());

    // A multi-selection cleared without selection navigation keeps the focus
    // row, matching upstream list.clear. With selection navigation it
    // collapses to that focus row; single-selection clear also clears focus.
    widget.setFocusIndices(&.{1});
    widget.setSelectionArray(&.{ 0, 2, 3 });
    widget.clearSelection(false);
    try testing.expectEqualSlices(usize, &.{}, widget.getSelection());
    try testing.expectEqualSlices(usize, &.{1}, widget.getFocus());

    widget.setSelectionArray(&.{ 0, 2, 3 });
    widget.setFocusIndices(&.{1});
    widget.clearSelection(true);
    try testing.expectEqualSlices(usize, &.{1}, widget.getSelection());
    try testing.expectEqualSlices(usize, &.{1}, widget.getFocus());

    widget.setSelection(4);
    widget.setFocusIndices(&.{4});
    widget.clearSelection(true);
    try testing.expectEqualSlices(usize, &.{}, widget.getSelection());
    try testing.expectEqualSlices(usize, &.{}, widget.getFocus());
}
