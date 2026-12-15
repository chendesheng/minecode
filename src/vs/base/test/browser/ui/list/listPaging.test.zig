// Tests of the terminal paging slice of
// `src/vs/base/browser/ui/list/listPaging.ts`.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const list = @import("../../../../browser/ui/list/list.zig");
const list_paging = @import("../../../../browser/ui/list/listPaging.zig");
const cancellation = @import("../../../../common/cancellation.zig");
const event = @import("../../../../common/event.zig");

const TestItem = struct {
    label: []const u8,
};

const EventKind = enum { placeholder, element };

const Event = struct {
    kind: EventKind,
    index: usize,
};

const RendererContext = struct {
    templates: usize = 0,
    disposed_templates: usize = 0,
    placeholders: usize = 0,
    elements: usize = 0,
    events: [16]Event = undefined,
    event_count: usize = 0,

    fn record(self: *RendererContext, kind: EventKind, index: usize) void {
        if (self.event_count < self.events.len) {
            self.events[self.event_count] = .{ .kind = kind, .index = index };
        }
        self.event_count += 1;
        switch (kind) {
            .placeholder => self.placeholders += 1,
            .element => self.elements += 1,
        }
    }

    fn expectEvent(self: *const RendererContext, position: usize, kind: EventKind, index: usize) !void {
        try testing.expect(position < self.event_count);
        try testing.expectEqual(kind, self.events[position].kind);
        try testing.expectEqual(index, self.events[position].index);
    }
};

fn renderTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const renderer: *RendererContext = @ptrCast(@alignCast(context));
    renderer.templates += 1;
    return @ptrCast(try container.appendChild(try container.ownerDocument().createText("")));
}

fn renderPlaceholder(context: *anyopaque, index: usize, template: *anyopaque) anyerror!void {
    const renderer: *RendererContext = @ptrCast(@alignCast(context));
    renderer.record(.placeholder, index);
    const node: *ui.Node = @ptrCast(@alignCast(template));
    try node.setTextContent("placeholder");
}

fn renderElement(
    context: *anyopaque,
    element: *TestItem,
    index: usize,
    template: *anyopaque,
    _: ui.RowDetails,
) anyerror!void {
    const renderer: *RendererContext = @ptrCast(@alignCast(context));
    renderer.record(.element, index);
    const node: *ui.Node = @ptrCast(@alignCast(template));
    try node.setTextContent(element.label);
}

fn disposeTemplate(context: *anyopaque, _: *anyopaque) void {
    const renderer: *RendererContext = @ptrCast(@alignCast(context));
    renderer.disposed_templates += 1;
}

const ItemRenderer = list_paging.IPagedRenderer(*TestItem);

fn rendererFor(context: *RendererContext) ItemRenderer {
    return .{
        .context = @ptrCast(context),
        .render_template = renderTemplate,
        .render_element = renderElement,
        .render_placeholder = renderPlaceholder,
        .dispose_template = disposeTemplate,
    };
}

const TestModel = struct {
    allocator: std.mem.Allocator,
    items: []TestItem,
    resolved: []bool,
    value_length: usize,
    emitter: event.Emitter(usize),
    immediate: bool = false,
    complete_on_cancel: bool = false,
    resolve_calls: usize = 0,
    cancel_calls: usize = 0,
    pending: ?list_paging.ResolveCompletion(*TestItem) = null,
    pending_index: usize = 0,
    cancel_listener: ?@import("../../../../common/lifecycle.zig").IDisposable = null,

    fn init(allocator: std.mem.Allocator, items: []TestItem, resolved: []bool) TestModel {
        return .{
            .allocator = allocator,
            .items = items,
            .resolved = resolved,
            .value_length = items.len,
            .emitter = event.Emitter(usize).init(allocator),
        };
    }

    fn deinit(self: *TestModel) void {
        if (self.cancel_listener) |listener| listener.dispose();
        self.cancel_listener = null;
        self.emitter.deinit();
    }

    fn interface(self: *TestModel) list_paging.IPagedModel(*TestItem) {
        return .{
            .context = @ptrCast(self),
            .length = length,
            .is_resolved = isResolved,
            .get = get,
            .resolve = resolve,
            .on_did_increment_length = &self.emitter,
        };
    }

    fn length(context: *anyopaque) usize {
        const self: *TestModel = @ptrCast(@alignCast(context));
        return self.value_length;
    }

    fn isResolved(context: *anyopaque, index: usize) bool {
        const self: *TestModel = @ptrCast(@alignCast(context));
        return self.resolved[index];
    }

    fn get(context: *anyopaque, index: usize) *TestItem {
        const self: *TestModel = @ptrCast(@alignCast(context));
        return &self.items[index];
    }

    fn resolve(
        context: *anyopaque,
        index: usize,
        token: cancellation.CancellationToken,
        completion: list_paging.ResolveCompletion(*TestItem),
    ) anyerror!void {
        const self: *TestModel = @ptrCast(@alignCast(context));
        self.resolve_calls += 1;
        if (self.immediate) {
            self.resolved[index] = true;
            completion.complete(completion.context, .{ .element = &self.items[index] });
            return;
        }
        self.pending = completion;
        self.pending_index = index;
        self.cancel_listener = try token.onCancellationRequested(
            cancellation.CancellationListener.from(TestModel, self, onCancelled),
        );
    }

    fn onCancelled(self: *TestModel) void {
        self.cancel_calls += 1;
        const completion = self.pending;
        self.pending = null;
        self.cancel_listener = null;
        if (self.complete_on_cancel) {
            if (completion) |value| {
                value.complete(value.context, .{ .err = error.CancellationError });
            }
        }
    }

    fn completePending(self: *TestModel) void {
        const completion = self.pending orelse return;
        self.pending = null;
        if (self.cancel_listener) |listener| listener.dispose();
        self.cancel_listener = null;
        self.resolved[self.pending_index] = true;
        completion.complete(completion.context, .{ .element = &self.items[self.pending_index] });
    }
};

fn getHeight(_: *anyopaque, _: list.Element) f64 {
    return 1;
}

fn getTemplateId(_: *anyopaque, _: list.Element) usize {
    return 0;
}

var delegate_context: u8 = 0;

fn delegate() list.VirtualDelegate {
    return .{
        .context = @ptrCast(&delegate_context),
        .get_height = getHeight,
        .get_template_id = getTemplateId,
    };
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

    fn paint(self: *WindowFixture, paged: *list_paging.PagedList(*TestItem), rect: ui.Rect) !void {
        try paged.widget().renderDom(self.window.document(), self.root, rect, null);
        try self.window.paintFrame();
    }
};

test "listPaging: resolved rows render elements and unresolved rows render placeholders" {
    const allocator = testing.allocator;
    var items = [_]TestItem{
        .{ .label = "a" },
        .{ .label = "b" },
        .{ .label = "c" },
    };
    var resolved = [_]bool{ true, false, true };
    var model = TestModel.init(allocator, &items, &resolved);
    defer model.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        model.interface(),
    );
    defer paged.deinit();

    const rect = ui.Rect.fromFloats(0, 0, 10, 3);
    try fixture.paint(paged, rect);
    try testing.expectEqual(@as(usize, 3), renderer_context.event_count);
    try renderer_context.expectEvent(0, .element, 0);
    try renderer_context.expectEvent(1, .placeholder, 1);
    try renderer_context.expectEvent(2, .element, 2);
    try testing.expectEqual(@as(usize, 2), renderer_context.elements);
    try testing.expectEqual(@as(usize, 1), renderer_context.placeholders);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
        try testing.expectEqual(@as(u32, 'p'), grid.cluster[grid.index(0, 1)]);
        try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 2)]);
    }

    model.completePending();
    try testing.expectEqual(@as(usize, 3), renderer_context.elements);
    try testing.expectEqual(@as(usize, 1), renderer_context.placeholders);
    try fixture.window.paintFrame();
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 1)]);
    }
}

test "listPaging: a synchronous resolve renders after the placeholder" {
    const allocator = testing.allocator;
    var items = [_]TestItem{.{ .label = "a" }};
    var resolved = [_]bool{false};
    var model = TestModel.init(allocator, &items, &resolved);
    model.immediate = true;
    defer model.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 1);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        model.interface(),
    );
    defer paged.deinit();

    try fixture.paint(paged, ui.Rect.fromFloats(0, 0, 10, 1));
    try testing.expectEqual(@as(usize, 2), renderer_context.event_count);
    try renderer_context.expectEvent(0, .placeholder, 0);
    try renderer_context.expectEvent(1, .element, 0);
    try testing.expectEqual(@as(usize, 1), model.resolve_calls);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    }
}

test "listPaging: re-rendering a pending row cancels its token before resolving again" {
    const allocator = testing.allocator;
    var items = [_]TestItem{.{ .label = "a" }};
    var resolved = [_]bool{false};
    var model = TestModel.init(allocator, &items, &resolved);
    defer model.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 1);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        model.interface(),
    );
    defer paged.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 10, 1);

    try fixture.paint(paged, rect);
    try testing.expectEqual(@as(usize, 1), model.resolve_calls);
    try testing.expectEqual(@as(usize, 0), model.cancel_calls);
    try testing.expect(model.pending != null);

    model.complete_on_cancel = true;
    try fixture.paint(paged, rect);
    try testing.expectEqual(@as(usize, 2), model.resolve_calls);
    try testing.expectEqual(@as(usize, 1), model.cancel_calls);
    try testing.expectEqual(@as(usize, 2), renderer_context.placeholders);
    try testing.expectEqual(@as(usize, 0), renderer_context.elements);

    model.completePending();
    try testing.expectEqual(@as(usize, 1), renderer_context.elements);
    try renderer_context.expectEvent(2, .element, 0);
    try fixture.window.paintFrame();
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
    }
}

test "listPaging: setModel cancels pending rows from the previous model" {
    const allocator = testing.allocator;
    var first_items = [_]TestItem{.{ .label = "a" }};
    var first_resolved = [_]bool{false};
    var first = TestModel.init(allocator, &first_items, &first_resolved);
    defer first.deinit();
    var second_items = [_]TestItem{.{ .label = "x" }};
    var second_resolved = [_]bool{true};
    var second = TestModel.init(allocator, &second_items, &second_resolved);
    defer second.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 1);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        first.interface(),
    );
    defer paged.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 10, 1);
    try fixture.paint(paged, rect);
    try testing.expectEqual(@as(usize, 1), first.resolve_calls);
    try testing.expectEqual(@as(usize, 0), first.cancel_calls);

    try paged.setModel(second.interface());
    try testing.expectEqual(@as(usize, 1), first.cancel_calls);
    try testing.expectEqual(@as(usize, 0), first.emitter.listenerCount());
    try testing.expectEqual(@as(usize, 1), second.emitter.listenerCount());
    try fixture.paint(paged, rect);
    try testing.expectEqual(@as(usize, 1), renderer_context.elements);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'x'), grid.cluster[grid.index(0, 0)]);
    }
}

test "listPaging: disposal cancels pending resolve, disposes templates and unsubscribes" {
    const allocator = testing.allocator;
    var items = [_]TestItem{.{ .label = "a" }};
    var resolved = [_]bool{false};
    var model = TestModel.init(allocator, &items, &resolved);
    defer model.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 1);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        model.interface(),
    );
    errdefer paged.deinit();
    try fixture.paint(paged, ui.Rect.fromFloats(0, 0, 10, 1));
    try testing.expectEqual(@as(usize, 1), renderer_context.templates);
    try testing.expectEqual(@as(usize, 1), model.emitter.listenerCount());

    paged.deinit();
    try testing.expectEqual(@as(usize, 1), model.cancel_calls);
    try testing.expectEqual(@as(usize, 1), renderer_context.disposed_templates);
    try testing.expectEqual(@as(usize, 0), model.emitter.listenerCount());
    model.value_length = 2;
    try model.emitter.fire(2);
}

test "listPaging: model increments append rows and setModel swaps the subscription" {
    const allocator = testing.allocator;
    var first_items = [_]TestItem{
        .{ .label = "a" },
        .{ .label = "b" },
        .{ .label = "c" },
    };
    var first_resolved = [_]bool{ true, true, true };
    var first = TestModel.init(allocator, &first_items, &first_resolved);
    first.value_length = 1;
    defer first.deinit();
    var second_items = [_]TestItem{
        .{ .label = "x" },
        .{ .label = "y" },
        .{ .label = "z" },
    };
    var second_resolved = [_]bool{ true, true, true };
    var second = TestModel.init(allocator, &second_items, &second_resolved);
    second.value_length = 2;
    defer second.deinit();
    var renderer_context: RendererContext = .{};
    const renderer = rendererFor(&renderer_context);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 10, 3);
    defer fixture.deinit();
    const paged = try list_paging.PagedList(*TestItem).init(
        allocator,
        delegate(),
        &.{renderer},
        first.interface(),
    );
    defer paged.deinit();
    const wide = ui.Rect.fromFloats(0, 0, 10, 3);
    try fixture.paint(paged, wide);
    try testing.expectEqual(@as(usize, 1), paged.length());
    try testing.expectEqual(@as(usize, 1), first.emitter.listenerCount());

    first.value_length = 3;
    try first.emitter.fire(3);
    try testing.expectEqual(@as(usize, 3), paged.length());
    try fixture.paint(paged, wide);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(0, 0)]);
        try testing.expectEqual(@as(u32, 'b'), grid.cluster[grid.index(0, 1)]);
        try testing.expectEqual(@as(u32, 'c'), grid.cluster[grid.index(0, 2)]);
    }

    try paged.setModel(second.interface());
    try testing.expectEqual(@as(usize, 2), paged.length());
    try testing.expectEqual(@as(usize, 0), first.emitter.listenerCount());
    try testing.expectEqual(@as(usize, 1), second.emitter.listenerCount());
    try fixture.paint(paged, wide);
    {
        const grid = fixture.window.grid();
        try testing.expectEqual(@as(u32, 'x'), grid.cluster[grid.index(0, 0)]);
        try testing.expectEqual(@as(u32, 'y'), grid.cluster[grid.index(0, 1)]);
    }

    first.value_length = 4;
    try first.emitter.fire(4);
    try testing.expectEqual(@as(usize, 2), paged.length());
    second.value_length = 3;
    try second.emitter.fire(3);
    try testing.expectEqual(@as(usize, 3), paged.length());
}
