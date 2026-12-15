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

fn getHeightOne(_: *anyopaque, _: list.Element) f64 {
    return 1;
}

fn zeroTemplateId(_: *anyopaque, _: list.Element) usize {
    return 0;
}

fn getTemplateId(_: *anyopaque, element: list.Element) usize {
    const item: *const Item = @ptrCast(@alignCast(element));
    return item.template_id;
}

fn estimateDynamicHeight(_: *anyopaque, _: list.Element) f64 {
    return 100;
}

fn estimateTwoHundredHeight(_: *anyopaque, _: list.Element) f64 {
    return 200;
}

fn fixedHundredHeight(_: *anyopaque, _: list.Element) f64 {
    return 100;
}

fn alwaysDynamicHeight(_: *anyopaque, _: list.Element) bool {
    return true;
}

fn itemDynamicHeight(_: *anyopaque, element: list.Element) ?f64 {
    const item: *const Item = @ptrCast(@alignCast(element));
    return item.height;
}

const DynamicHeightPublishContext = struct {
    heights: [4]?f64 = .{ null, null, null, null },
};

fn publishItemDynamicHeight(context: *anyopaque, element: list.Element, height: f64) void {
    const published: *DynamicHeightPublishContext = @ptrCast(@alignCast(context));
    const item: *const Item = @ptrCast(@alignCast(element));
    published.heights[item.label - 'a'] = height;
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

fn measuredTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const content = try container.ownerDocument().createElement(.div);
    _ = try container.appendChild(content);
    return @ptrCast(content);
}

fn measuredElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const item: *const Item = @ptrCast(@alignCast(element));
    const content: *ui.Node = @ptrCast(@alignCast(template));
    var style = content.style();
    style.height = .{ .cells = @floatCast(item.height) };
    try content.setStyle(style);
}

const AnchorItem = struct {
    id: usize,
    height: f64,
};

fn anchorGetHeight20(_: *anyopaque, _: list.Element) f64 {
    return 20;
}

fn anchorGetHeight200(_: *anyopaque, _: list.Element) f64 {
    return 200;
}

fn anchorTemplateId(_: *anyopaque, _: list.Element) usize {
    return 0;
}

fn anchorElementHeight(_: *anyopaque, element: list.Element) ?f64 {
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    return item.height;
}

fn anchorConstant20(_: *anyopaque, _: list.Element) ?f64 {
    return 20;
}

const AnchorTemplate = struct {
    text: *ui.Node,
    element: ?list.Element = null,
};

const AnchorRenderContext = struct {
    allocator: std.mem.Allocator,
    rendered: std.array_list.Managed(usize),
    disposed: std.array_list.Managed(usize),

    fn init(allocator: std.mem.Allocator) AnchorRenderContext {
        return .{
            .allocator = allocator,
            .rendered = std.array_list.Managed(usize).init(allocator),
            .disposed = std.array_list.Managed(usize).init(allocator),
        };
    }

    fn deinit(self: *AnchorRenderContext) void {
        self.rendered.deinit();
        self.disposed.deinit();
    }

    fn renderer(self: *AnchorRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = anchorTemplate,
            .render_element = anchorRenderElement,
            .dispose_element = anchorDisposeElement,
            .dispose_template = anchorDisposeTemplate,
        };
    }
};

fn anchorTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *AnchorRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(AnchorTemplate);
    errdefer self.allocator.destroy(template);
    const text = try container.ownerDocument().createText("");
    _ = try container.appendChild(text);
    template.* = .{ .text = text };
    return @ptrCast(template);
}

fn anchorRenderElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *AnchorRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    const anchor: *AnchorTemplate = @ptrCast(@alignCast(template));
    var buffer: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{d}", .{item.id});
    try anchor.text.setTextContent(text);
    // The terminal row host re-renders every visible placement; log the first
    // binding (or a new element on a reused template) so snapshots count
    // newly materialized rows like upstream's renderer calls.
    if (anchor.element == null or anchor.element.? != @as(list.Element, @ptrCast(item))) {
        anchor.element = @ptrCast(item);
        try self.rendered.append(item.id);
    }
}

fn anchorDisposeElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    _: *anyopaque,
) void {
    const self: *AnchorRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    self.disposed.append(item.id) catch {};
}

fn anchorDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *AnchorRenderContext = @ptrCast(@alignCast(context));
    const anchor: *AnchorTemplate = @ptrCast(@alignCast(template));
    self.allocator.destroy(anchor);
}

const AnchorSpliceContext = struct {
    view: *ListView,
    index: usize,
    delete_count: usize,
    elements: []const list.Element,
};

fn anchorSpliceCallback(context: *anyopaque) anyerror!void {
    const splice: *AnchorSpliceContext = @ptrCast(@alignCast(context));
    try splice.view.splice(splice.index, splice.delete_count, splice.elements);
}

const AnchorUpdateContext = struct {
    view: *ListView,
    index: usize,
    size: ?f64,
    anchor_index: ?usize = null,
};

fn anchorUpdateCallback(context: *anyopaque) anyerror!void {
    const update: *AnchorUpdateContext = @ptrCast(@alignCast(context));
    try update.view.updateElementHeight(update.index, update.size, update.anchor_index);
}

const AnchorUpdateOptionsContext = struct {
    view: *ListView,
    padding_bottom: f64,
};

fn anchorUpdateOptionsCallback(context: *anyopaque) anyerror!void {
    const update: *AnchorUpdateOptionsContext = @ptrCast(@alignCast(context));
    try update.view.updateOptions(.{ .padding_bottom = update.padding_bottom });
}

fn anchorFailureCallback(_: *anyopaque) anyerror!void {
    return error.AnchorFailure;
}

const AnchorRerenderContext = struct {
    view: *ListView,
};

fn anchorRerenderCallback(context: *anyopaque) anyerror!void {
    const rerender: *AnchorRerenderContext = @ptrCast(@alignCast(context));
    try rerender.view.rerender();
}

const HiddenTemplate = struct {
    content: *ui.Node,
    element: ?list.Element = null,
};

const HiddenRenderContext = struct {
    allocator: std.mem.Allocator,
    renders: usize = 0,

    fn renderer(self: *HiddenRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = hiddenTemplate,
            .render_element = hiddenRenderElement,
            .dispose_template = hiddenDisposeTemplate,
        };
    }
};

fn hiddenTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *HiddenRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(HiddenTemplate);
    errdefer self.allocator.destroy(template);
    const content = try container.ownerDocument().createElement(.div);
    _ = try container.appendChild(content);
    template.* = .{ .content = content };
    return @ptrCast(template);
}

fn hiddenRenderElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *HiddenRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    const hidden: *HiddenTemplate = @ptrCast(@alignCast(template));
    if (hidden.element == null or hidden.element.? != @as(list.Element, @ptrCast(item))) {
        hidden.element = @ptrCast(item);
        self.renders += 1;
    }
    var style = hidden.content.style();
    style.height = .{ .cells = @floatCast(item.height) };
    try hidden.content.setStyle(style);
}

fn hiddenDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *HiddenRenderContext = @ptrCast(@alignCast(context));
    const hidden: *HiddenTemplate = @ptrCast(@alignCast(template));
    self.allocator.destroy(hidden);
}

const CleanupItem = struct {
    height: f64,
    throw_on_render: bool = false,
};

const CleanupTemplate = struct {
    content: *ui.Node,
};

const CleanupRenderContext = struct {
    allocator: std.mem.Allocator,
    disposed_elements: usize = 0,

    fn renderer(self: *CleanupRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = cleanupTemplate,
            .render_element = cleanupRenderElement,
            .dispose_element = cleanupDisposeElement,
            .dispose_template = cleanupDisposeTemplate,
        };
    }
};

fn cleanupTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *CleanupRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(CleanupTemplate);
    errdefer self.allocator.destroy(template);
    const content = try container.ownerDocument().createElement(.div);
    _ = try container.appendChild(content);
    template.* = .{ .content = content };
    return @ptrCast(template);
}

fn cleanupRenderElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const item: *const CleanupItem = @ptrCast(@alignCast(element));
    const cleanup: *CleanupTemplate = @ptrCast(@alignCast(template));
    var style = cleanup.content.style();
    style.height = .{ .cells = @floatCast(item.height) };
    try cleanup.content.setStyle(style);
    if (item.throw_on_render) return error.RenderFailed;
}

fn cleanupDisposeElement(context: *anyopaque, _: list.Element, _: usize, _: *anyopaque) void {
    const self: *CleanupRenderContext = @ptrCast(@alignCast(context));
    self.disposed_elements += 1;
}

fn cleanupDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *CleanupRenderContext = @ptrCast(@alignCast(context));
    const cleanup: *CleanupTemplate = @ptrCast(@alignCast(template));
    self.allocator.destroy(cleanup);
}

const PromotionTemplate = struct {
    content: *ui.Node,
    row: *ui.Node,
};

const PromotionRenderContext = struct {
    allocator: std.mem.Allocator,
    templates_created: usize = 0,
    live_templates: usize = 0,
    data_index_mismatches: usize = 0,

    fn renderer(self: *PromotionRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = promotionTemplate,
            .render_element = promotionRenderElement,
            .dispose_template = promotionDisposeTemplate,
        };
    }
};

fn promotionTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *PromotionRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(PromotionTemplate);
    errdefer self.allocator.destroy(template);
    const content = try container.ownerDocument().createElement(.div);
    _ = try container.appendChild(content);
    template.* = .{ .content = content, .row = container };
    self.templates_created += 1;
    self.live_templates += 1;
    return @ptrCast(template);
}

fn promotionRenderElement(
    context: *anyopaque,
    element: list.Element,
    index: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *PromotionRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    const promotion: *PromotionTemplate = @ptrCast(@alignCast(template));
    var index_buffer: [32]u8 = undefined;
    const expected_index = std.fmt.bufPrint(&index_buffer, "{d}", .{index}) catch unreachable;
    if (!std.mem.eql(u8, promotion.row.getAttribute("data-index") orelse "", expected_index))
        self.data_index_mismatches += 1;
    var style = promotion.content.style();
    style.height = .{ .cells = @floatCast(item.height) };
    try promotion.content.setStyle(style);
}

fn promotionDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *PromotionRenderContext = @ptrCast(@alignCast(context));
    const promotion: *PromotionTemplate = @ptrCast(@alignCast(template));
    self.live_templates -= 1;
    self.allocator.destroy(promotion);
}

const BehaviorTemplate = struct {
    text: *ui.Node,
};

const BehaviorRenderContext = struct {
    allocator: std.mem.Allocator,
    rendered: std.array_list.Managed(usize),
    disposed: std.array_list.Managed(usize),
    templates: usize = 0,
    view: ?*ListView = null,
    fixture: ?*WindowFixture = null,
    collapse_on_render: bool = false,

    fn init(allocator: std.mem.Allocator) BehaviorRenderContext {
        return .{
            .allocator = allocator,
            .rendered = std.array_list.Managed(usize).init(allocator),
            .disposed = std.array_list.Managed(usize).init(allocator),
        };
    }

    fn deinit(self: *BehaviorRenderContext) void {
        self.rendered.deinit();
        self.disposed.deinit();
    }

    fn renderer(self: *BehaviorRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = behaviorTemplate,
            .render_element = behaviorRenderElement,
            .dispose_element = behaviorDisposeElement,
            .dispose_template = behaviorDisposeTemplate,
        };
    }
};

fn behaviorTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *BehaviorRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(BehaviorTemplate);
    errdefer self.allocator.destroy(template);
    const text = try container.ownerDocument().createText("");
    _ = try container.appendChild(text);
    template.* = .{ .text = text };
    self.templates += 1;
    return @ptrCast(template);
}

fn behaviorRenderElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *BehaviorRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    const behavior: *BehaviorTemplate = @ptrCast(@alignCast(template));
    var buffer: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{d}", .{item.id});
    try behavior.text.setTextContent(text);
    try self.rendered.append(item.id);
    if (self.collapse_on_render) {
        self.collapse_on_render = false;
        try self.fixture.?.paint(self.view.?, ui.Rect.fromFloats(0, 0, 20, 0));
    }
}

fn behaviorDisposeElement(context: *anyopaque, element: list.Element, _: usize, _: *anyopaque) void {
    const self: *BehaviorRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    self.disposed.append(item.id) catch {};
}

fn behaviorDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *BehaviorRenderContext = @ptrCast(@alignCast(context));
    const behavior: *BehaviorTemplate = @ptrCast(@alignCast(template));
    self.templates -= 1;
    self.allocator.destroy(behavior);
}

const BatchingHeightRead = struct {
    rendered_rows: usize,
    unconstrained_rows: usize,
};

const BatchingTemplate = struct {
    content: *ui.Node,
    row: *ui.Node,
};

const BatchingRenderContext = struct {
    allocator: std.mem.Allocator,
    rows: std.array_list.Managed(*ui.Node),
    height_reads: std.array_list.Managed(BatchingHeightRead),
    published: [10]?f64 = @splat(null),
    render_counts: [10]usize = @splat(0),
    disposed_elements: usize = 0,

    fn init(allocator: std.mem.Allocator) BatchingRenderContext {
        return .{
            .allocator = allocator,
            .rows = std.array_list.Managed(*ui.Node).init(allocator),
            .height_reads = std.array_list.Managed(BatchingHeightRead).init(allocator),
        };
    }

    fn deinit(self: *BatchingRenderContext) void {
        self.rows.deinit();
        self.height_reads.deinit();
    }

    fn renderer(self: *BatchingRenderContext) list.DomRenderer {
        return .{
            .context = @ptrCast(self),
            .render_template = batchingTemplate,
            .render_element = batchingRenderElement,
            .dispose_element = batchingDisposeElement,
            .dispose_template = batchingDisposeTemplate,
        };
    }
};

fn batchingGetHeight25(_: *anyopaque, _: list.Element) f64 {
    return 25;
}

fn batchingPublishHeight(context: *anyopaque, element: list.Element, height: f64) void {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    if (item.id < self.published.len) self.published[item.id] = height;
}

fn batchingTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    const template = try self.allocator.create(BatchingTemplate);
    errdefer self.allocator.destroy(template);
    const content = try container.ownerDocument().createElement(.div);
    _ = try container.appendChild(content);
    template.* = .{ .content = content, .row = container };
    try self.rows.append(container);
    return @ptrCast(template);
}

fn batchingRenderElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    const item: *const AnchorItem = @ptrCast(@alignCast(element));
    const batching: *BatchingTemplate = @ptrCast(@alignCast(template));
    try batching.row.setAttribute("data-test-height", "true");
    var style = batching.content.style();
    style.height = .{ .cells = @floatCast(item.height) };
    try batching.content.setStyle(style);
    if (item.id < self.render_counts.len) self.render_counts[item.id] += 1;
}

fn batchingDisposeElement(context: *anyopaque, _: list.Element, _: usize, _: *anyopaque) void {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    self.disposed_elements += 1;
}

fn batchingDisposeTemplate(context: *anyopaque, template: *anyopaque) void {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    const batching: *BatchingTemplate = @ptrCast(@alignCast(template));
    self.allocator.destroy(batching);
}

fn batchingHeightReadObserver(context: *anyopaque) void {
    const self: *BatchingRenderContext = @ptrCast(@alignCast(context));
    var rendered_rows: usize = 0;
    var unconstrained_rows: usize = 0;
    for (self.rows.items) |row| {
        if (row.getAttribute("data-test-height") != null) rendered_rows += 1;
        if (row.style().height == null) unconstrained_rows += 1;
    }
    self.height_reads.append(.{
        .rendered_rows = rendered_rows,
        .unconstrained_rows = unconstrained_rows,
    }) catch {};
}

fn expectAnchorSnapshot(
    context: *AnchorRenderContext,
    view: *ListView,
    expected_rendered: []const usize,
    expected_disposed: []const usize,
    expected_rows: []const usize,
    expected_scroll_top: f64,
) !void {
    std.mem.sort(usize, context.rendered.items, {}, std.sort.asc(usize));
    std.mem.sort(usize, context.disposed.items, {}, std.sort.asc(usize));
    try testing.expectEqualSlices(usize, expected_rendered, context.rendered.items);
    try testing.expectEqualSlices(usize, expected_disposed, context.disposed.items);
    try testing.expectEqual(expected_scroll_top, view.scroll_top);

    var rows: std.array_list.Managed(usize) = .init(testing.allocator);
    defer rows.deinit();
    for (view.dom_host.?.rows.items) |row| {
        const item: *const AnchorItem = @ptrCast(@alignCast(row.element));
        try rows.append(item.id);
    }
    std.mem.sort(usize, rows.items, {}, std.sort.asc(usize));
    try testing.expectEqualSlices(usize, expected_rows, rows.items);

    context.rendered.clearRetainingCapacity();
    context.disposed.clearRetainingCapacity();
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

test "ListView: scroll observer reports scrollTop and bounds changes" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    defer view.deinit();
    var items: [10]Item = undefined;
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, index| {
        item.* = .{ .label = @intCast('a' + index) };
        refs[index] = @ptrCast(item);
    }
    try view.splice(0, 0, &refs);
    view.setViewportHeight(4);

    var observer = struct {
        calls: usize = 0,
        fn changed(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    }{};
    view.setScrollObserver(.{ .context = &observer, .callback = @TypeOf(observer).changed });
    try testing.expectEqual(@as(usize, 1), observer.calls);
    view.setScrollTop(0);
    try testing.expectEqual(@as(usize, 1), observer.calls);
    view.setScrollTop(2);
    try testing.expectEqual(@as(usize, 2), observer.calls);
    view.setScrollTop(100);
    try testing.expectEqual(@as(usize, 3), observer.calls);
    view.setViewportHeight(5);
    try testing.expectEqual(@as(usize, 4), observer.calls);
    view.setViewportHeight(5);
    try testing.expectEqual(@as(usize, 4), observer.calls);
    view.setScrollTop(0);
    try testing.expectEqual(@as(usize, 5), observer.calls);
    view.setViewportHeight(10);
    try testing.expectEqual(@as(usize, 6), observer.calls);
    view.setScrollObserver(null);
    view.setScrollTop(1);
    try testing.expectEqual(@as(usize, 6), observer.calls);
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

test "ListView: publishes freshly measured dynamic heights" {
    const allocator = testing.allocator;
    var delegate = list.CachedListVirtualDelegate.init(
        allocator,
        @ptrCast(&renderer_context),
        estimateDynamicHeight,
        getTemplateId,
    );
    defer delegate.deinit();
    var interface = delegate.interface();
    interface.has_dynamic_height = alwaysDynamicHeight;
    var view = ListView.init(allocator, interface);
    view.support_dynamic_heights = true;
    view.setDomRenderer(.{
        .context = @ptrCast(&renderer_context),
        .render_template = measuredTemplate,
        .render_element = measuredElement,
    });

    var items = [_]Item{
        .{ .label = 'a', .height = 40 },
        .{ .label = 'b', .height = 100 },
        .{ .label = 'c', .height = 160 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 200);
    defer fixture.deinit();
    defer view.deinit();

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));

    try testing.expectEqual(@as(?f64, 40), delegate.getCachedHeight(refs[0]));
    try testing.expectEqual(@as(?f64, 100), delegate.getCachedHeight(refs[1]));
    try testing.expectEqual(@as(?f64, 160), delegate.getCachedHeight(refs[2]));
    try testing.expectEqual(@as(f64, 40), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 100), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 160), view.elementHeight(2));
    try testing.expectEqual(@as(f64, 300), view.range_map.size());
}

test "ListView: publishes positive delegate-provided dynamic heights" {
    const allocator = testing.allocator;
    var published = DynamicHeightPublishContext{};
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&published),
        .get_height = fixedHundredHeight,
        .get_template_id = getTemplateId,
        .get_dynamic_height = itemDynamicHeight,
        .set_dynamic_height = publishItemDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(itemRenderer());

    var elements = [_]Item{
        .{ .label = 'a', .height = 0 },
        .{ .label = 'b', .height = 40 },
        .{ .label = 'c', .height = 100 },
        .{ .label = 'd', .height = 160 },
    };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 400);
    defer fixture.deinit();
    defer view.deinit();

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 400));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 400));

    try testing.expectEqual(
        @as([4]?f64, .{ null, 40, 100, 160 }),
        published.heights,
    );
    try testing.expectEqual(@as(f64, 0), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 40), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 100), view.elementHeight(2));
    try testing.expectEqual(@as(f64, 160), view.elementHeight(3));
    try testing.expectEqual(@as(f64, 300), view.range_map.size());
}

test "ListView: updateElementHeight updates geometry and scroll offset" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());

    var items = [_]Item{
        .{ .label = 'a', .height = 20 },
        .{ .label = 'b', .height = 20 },
        .{ .label = 'c', .height = 20 },
        .{ .label = 'd', .height = 20 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 40);
    defer fixture.deinit();
    defer view.deinit();

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 40));
    try testing.expectEqual(@as(usize, 2), view.domRowCount());

    try view.updateElementHeight(0, 50, null);
    try testing.expectEqual(@as(f64, 0), view.scroll_top);
    try testing.expectEqual(@as(f64, 50), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 110), view.range_map.size());
    try testing.expectEqual(@as(usize, 1), view.domRowCount());

    try view.updateElementHeight(99, 10, null);
    try testing.expectEqual(@as(f64, 110), view.range_map.size());
    try view.updateElementHeight(0, 50, null);
    try testing.expectEqual(@as(f64, 110), view.range_map.size());

    view.setScrollTop(50);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 40));
    try testing.expectEqual(@as(f64, 50), view.scroll_top);

    try view.updateElementHeight(0, 70, null);
    try testing.expectEqual(@as(f64, 70), view.scroll_top);
    try testing.expectEqual(@as(f64, 70), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 130), view.range_map.size());

    try view.updateElementHeight(1, 30, 2);
    try testing.expectEqual(@as(f64, 80), view.scroll_top);
    try testing.expectEqual(@as(f64, 30), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 140), view.range_map.size());

    try view.updateElementHeight(1, 40, null);
    try testing.expectEqual(@as(f64, 80), view.scroll_top);
    try testing.expectEqual(@as(f64, 40), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 150), view.range_map.size());
}

test "ListView: updateElementHeight measures dynamic rendered and unrendered rows" {
    const allocator = testing.allocator;
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = getHeight,
        .get_template_id = getTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(.{
        .context = @ptrCast(&renderer_context),
        .render_template = measuredTemplate,
        .render_element = measuredElement,
    });

    var items = [_]Item{
        .{ .label = 'a', .height = 25 },
        .{ .label = 'b', .height = 25 },
        .{ .label = 'c', .height = 25 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 25);
    defer fixture.deinit();
    defer view.deinit();

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 25));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 25));
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try testing.expectEqual(@as(f64, 75), view.range_map.size());

    items[0].height = 40;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 25));
    try testing.expectEqual(@as(f64, 25), view.elementHeight(0));

    try view.updateElementHeight(0, null, null);
    try testing.expectEqual(@as(f64, 40), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 90), view.range_map.size());
    try testing.expectEqual(@as(f64, 0), view.scroll_top);
    try testing.expectEqual(@as(usize, 1), view.domRowCount());

    items[2].height = 50;
    try view.updateElementHeight(2, null, null);
    try testing.expectEqual(@as(f64, 50), view.elementHeight(2));
    try testing.expectEqual(@as(f64, 115), view.range_map.size());
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
}

test "ListView: rerender invalidates dynamic height measurements" {
    const allocator = testing.allocator;
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = getHeight,
        .get_template_id = getTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(.{
        .context = @ptrCast(&renderer_context),
        .render_template = measuredTemplate,
        .render_element = measuredElement,
    });

    var items = [_]Item{
        .{ .label = 'a', .height = 40 },
        .{ .label = 'b', .height = 100 },
        .{ .label = 'c', .height = 160 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 200);
    defer fixture.deinit();
    defer view.deinit();

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqual(@as(usize, 3), view.domRowCount());
    try testing.expectEqual(@as(f64, 40), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 100), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 160), view.elementHeight(2));

    for (&items) |*item| item.height = 5;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqual(@as(f64, 40), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 100), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 160), view.elementHeight(2));

    try view.rerender();
    try testing.expectEqual(@as(f64, 5), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 5), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 5), view.elementHeight(2));
    try testing.expectEqual(@as(f64, 15), view.range_map.size());
    try testing.expectEqual(@as(usize, 3), view.domRowCount());
    for (0..3) |index| try expectDomRowIndex(&view, index, index);
}

test "ListView: rerender without dynamic heights is a no-op" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());

    var items = [_]Item{
        .{ .label = 'a', .height = 20 },
        .{ .label = 'b', .height = 20 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 40);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 40));
    try testing.expectEqual(@as(f64, 40), view.range_map.size());

    items[0].height = 40;
    try view.rerender();
    try testing.expectEqual(@as(f64, 20), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 40), view.range_map.size());
}

test "ListView: keeps the last row rendered while measuring taller preceding rows with a bottom anchor" {
    const allocator = testing.allocator;
    for ([_]f64{ 1500, 2999, 3000, 3001 }) |preceding_height| {
        var render_context = AnchorRenderContext.init(allocator);
        defer render_context.deinit();
        var view = ListView.init(allocator, .{
            .context = @ptrCast(&renderer_context),
            .get_height = anchorGetHeight20,
            .get_template_id = anchorTemplateId,
            .has_dynamic_height = alwaysDynamicHeight,
            .get_dynamic_height = anchorElementHeight,
        });
        view.support_dynamic_heights = true;
        view.setDomRenderer(render_context.renderer());

        var elements = [_]AnchorItem{
            .{ .id = 1, .height = 1000 },
            .{ .id = 2, .height = 2000 },
        };
        var refs: [elements.len]list.Element = undefined;
        for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);

        var fixture: WindowFixture = undefined;
        try fixture.init(allocator, 20, 100);
        defer fixture.deinit();
        defer view.deinit();
        try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

        var splice = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 0, .elements = &refs };
        try view.withScrollAnchorAtBottom(&splice, anchorSpliceCallback);
        try testing.expectEqual(@as(f64, 2900), view.scroll_top);
        try testing.expectEqual(@as(f64, 3000), view.range_map.size());
        try testing.expectEqualSlices(usize, &.{ 1, 2 }, render_context.rendered.items);
        try expectDomRowText(&view, allocator, 1, "2");

        var last_row_node: ?*ui.Node = null;
        for (view.dom_host.?.rows.items) |row| {
            if (row.index == 1) last_row_node = row.node;
        }
        try testing.expect(last_row_node != null);
        const disposed_before = render_context.disposed.items.len;

        elements[0].height = preceding_height;
        var update = AnchorUpdateContext{ .view = &view, .index = 0, .size = preceding_height };
        try view.withScrollAnchorAtBottom(&update, anchorUpdateCallback);
        try testing.expectEqual(preceding_height + 1900, view.scroll_top);
        try testing.expectEqual(preceding_height + 2000, view.range_map.size());
        try testing.expectEqualSlices(usize, &.{ 1, 2 }, render_context.rendered.items);
        try testing.expectEqual(disposed_before, render_context.disposed.items.len);
        for (view.dom_host.?.rows.items) |row| {
            if (row.index == 1) try testing.expect(row.node == last_row_node.?);
        }

        view.setScrollTop(0);
        try testing.expectError(
            error.AnchorFailure,
            view.withScrollAnchorAtBottom(@ptrCast(&renderer_context), anchorFailureCallback),
        );
        try testing.expect(!view.scroll_anchor_at_bottom);
        elements[0].height = 2000;
        try view.updateElementHeight(0, 2000, null);
        try testing.expectEqual(@as(f64, 0), view.scroll_top);
    }
}

test "ListView: renders bottom-anchored content that replaces every row only at its final position" {
    const allocator = testing.allocator;
    var render_context = AnchorRenderContext.init(allocator);
    defer render_context.deinit();
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = anchorGetHeight20,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
        .get_dynamic_height = anchorConstant20,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    var first: [50]AnchorItem = undefined;
    for (&first, 0..) |*item, i| item.* = .{ .id = i, .height = 20 };
    var first_refs: [first.len]list.Element = undefined;
    for (&first, &first_refs) |*item, *ref| ref.* = @ptrCast(item);
    var open = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 0, .elements = &first_refs };
    try view.withScrollAnchorAtBottom(&open, anchorSpliceCallback);
    try expectAnchorSnapshot(
        &render_context,
        &view,
        &.{ 45, 46, 47, 48, 49 },
        &.{},
        &.{ 45, 46, 47, 48, 49 },
        900,
    );

    var appended = [_]AnchorItem{
        .{ .id = 50, .height = 20 },
        .{ .id = 51, .height = 20 },
    };
    var appended_refs = [_]list.Element{ @ptrCast(&appended[0]), @ptrCast(&appended[1]) };
    var append = AnchorSpliceContext{ .view = &view, .index = 50, .delete_count = 0, .elements = &appended_refs };
    try view.withScrollAnchorAtBottom(&append, anchorSpliceCallback);
    try expectAnchorSnapshot(
        &render_context,
        &view,
        &.{ 50, 51 },
        &.{ 45, 46 },
        &.{ 47, 48, 49, 50, 51 },
        940,
    );

    var replacement: [60]AnchorItem = undefined;
    for (&replacement, 0..) |*item, i| item.* = .{ .id = 100 + i, .height = 20 };
    var replacement_refs: [replacement.len]list.Element = undefined;
    for (&replacement, &replacement_refs) |*item, *ref| ref.* = @ptrCast(item);
    var replace = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 52, .elements = &replacement_refs };
    try view.withScrollAnchorAtBottom(&replace, anchorSpliceCallback);
    try expectAnchorSnapshot(
        &render_context,
        &view,
        &.{ 155, 156, 157, 158, 159 },
        &.{ 47, 48, 49, 50, 51 },
        &.{ 155, 156, 157, 158, 159 },
        1100,
    );
}

test "ListView: renders the bottom when an anchored replacement ends at the previous scroll position" {
    const allocator = testing.allocator;
    var render_context = AnchorRenderContext.init(allocator);
    defer render_context.deinit();
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = anchorGetHeight200,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
        .get_dynamic_height = anchorElementHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    var first = [_]AnchorItem{.{ .id = 1, .height = 400 }};
    var first_refs = [_]list.Element{@ptrCast(&first[0])};
    var open = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 0, .elements = &first_refs };
    try view.withScrollAnchorAtBottom(&open, anchorSpliceCallback);
    try testing.expectEqual(@as(f64, 300), view.scroll_top);
    try expectDomRowText(&view, allocator, 0, "1");

    var replacement = [_]AnchorItem{.{ .id = 2, .height = 400 }};
    var replacement_refs = [_]list.Element{@ptrCast(&replacement[0])};
    var replace = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 1, .elements = &replacement_refs };
    try view.withScrollAnchorAtBottom(&replace, anchorSpliceCallback);
    try testing.expectEqual(@as(f64, 300), view.scroll_top);
    try testing.expectEqual(@as(f32, -300), view.dom_host.?.scroll_view.content.style().translate_y);
    try expectDomRowText(&view, allocator, 0, "2");
}

test "ListView: keeps a list without dynamic heights rendered at its scroll position while anchored" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());

    var items: [50]Item = undefined;
    for (&items) |*item| item.* = .{ .label = 'x', .height = 20 };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    view.setScrollTop(view.scrollHeight());
    try testing.expectEqual(@as(f64, 900), view.scroll_top);
    var update = AnchorUpdateOptionsContext{ .view = &view, .padding_bottom = 20 };
    try view.withScrollAnchorAtBottom(&update, anchorUpdateOptionsCallback);
    try testing.expectEqual(@as(f64, 900), view.scroll_top);
    try testing.expectEqual(@as(f32, -900), view.dom_host.?.scroll_view.content.style().translate_y);
    try testing.expectEqual(@as(usize, 45), view.firstVisibleIndex());
    try testing.expectEqual(@as(f64, 1020), view.scrollHeight());
}

const HiddenListHide = enum { display_none, detached };

fn runHiddenListMeasurementCase(allocator: std.mem.Allocator, hide: HiddenListHide) !void {
    var render_context = HiddenRenderContext{ .allocator = allocator };
    var delegate = list.CachedListVirtualDelegate.init(
        allocator,
        @ptrCast(&render_context),
        estimateDynamicHeight,
        anchorTemplateId,
    );
    defer delegate.deinit();
    var interface = delegate.interface();
    interface.has_dynamic_height = alwaysDynamicHeight;
    var view = ListView.init(allocator, interface);
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 1000);
    defer fixture.deinit();
    defer view.deinit();

    const doc = fixture.window.document();
    const rect = ui.Rect.fromFloats(0, 0, 20, 1000);
    const container = try doc.createElement(.div);
    try container.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1000 },
    });
    _ = try fixture.root.appendChild(container);
    const visible_style = container.style();

    try view.renderDom(doc, container, rect, null);
    try fixture.window.paintFrame();

    var elements: [1000]AnchorItem = undefined;
    for (&elements, 0..) |*item, i| item.* = .{ .id = i, .height = 100 };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, &refs) |*item, *ref| ref.* = @ptrCast(item);
    var open = AnchorSpliceContext{ .view = &view, .index = 0, .delete_count = 0, .elements = &refs };
    try view.withScrollAnchorAtBottom(&open, anchorSpliceCallback);
    view.setScrollTop(view.range_map.size());
    try testing.expectEqual(@as(f64, 99000), view.scroll_top);

    if (hide == .display_none) {
        var hidden_style = container.style();
        hidden_style.display = .none;
        try container.setStyle(hidden_style);
    } else {
        _ = container.retain();
        container.remove();
    }

    render_context.renders = 0;
    var replacement = [_]AnchorItem{.{ .id = 999, .height = 300 }};
    var replacement_refs = [_]list.Element{@ptrCast(&replacement[0])};
    var update = AnchorSpliceContext{ .view = &view, .index = 999, .delete_count = 1, .elements = &replacement_refs };
    try view.withScrollAnchorAtBottom(&update, anchorSpliceCallback);
    view.setScrollTop(view.range_map.size());
    try testing.expectEqual(@as(usize, 1), render_context.renders);
    try testing.expectEqual(@as(f64, 100000), view.range_map.size());

    if (hide == .display_none) {
        try container.setStyle(visible_style);
    } else {
        _ = try fixture.root.appendChild(container);
        container.release();
    }

    var rerender = AnchorRerenderContext{ .view = &view };
    try view.withScrollAnchorAtBottom(&rerender, anchorRerenderCallback);
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(f64, 100200), view.range_map.size());
    try testing.expectEqual(@as(f64, 99200), view.scroll_top);
    try testing.expectEqual(@as(f64, 300), view.elementHeight(999));
}

test "ListView: measures rows only once a hidden list is shown again (display:none)" {
    try runHiddenListMeasurementCase(testing.allocator, .display_none);
}

test "ListView: measures rows only once a hidden list is shown again (detached)" {
    try runHiddenListMeasurementCase(testing.allocator, .detached);
}

test "ListView: cleans up retained dynamic height rows after a render error" {
    const allocator = testing.allocator;
    var render_context = CleanupRenderContext{ .allocator = allocator };
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = fixedHundredHeight,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    var elements = [_]CleanupItem{
        .{ .height = 20 },
        .{ .height = 20, .throw_on_render = true },
    };
    var refs = [_]list.Element{ @ptrCast(&elements[0]), @ptrCast(&elements[1]) };
    try view.splice(0, 0, &refs);

    try testing.expectError(
        error.RenderFailed,
        fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100)),
    );
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try testing.expectEqual(@as(usize, 1), render_context.disposed_elements);
}

test "ListView: promotes retained dynamic height measurement rows" {
    const allocator = testing.allocator;
    var render_context = PromotionRenderContext{ .allocator = allocator };
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = estimateDynamicHeight,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var items = [_]AnchorItem{
        .{ .id = 0, .height = 40 },
        .{ .id = 1, .height = 100 },
        .{ .id = 2, .height = 160 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 200);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));

    try testing.expectEqual(@as(usize, 3), render_context.templates_created);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());
    try testing.expectEqual(@as(f64, 40), view.elementHeight(0));
    try testing.expectEqual(@as(f64, 100), view.elementHeight(1));
    try testing.expectEqual(@as(f64, 160), view.elementHeight(2));
    try expectDomRowIndex(&view, 2, 2);
    try testing.expectEqual(@as(usize, 0), render_context.data_index_mismatches);
}

test "ListView: updates data-index when reusing dynamic height measurement rows" {
    const allocator = testing.allocator;
    var render_context = PromotionRenderContext{ .allocator = allocator };
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = estimateDynamicHeight,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var items = [_]AnchorItem{
        .{ .id = 0, .height = 25 },
        .{ .id = 1, .height = 25 },
        .{ .id = 2, .height = 25 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 25);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 25));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 25));
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try testing.expectEqual(@as(usize, 1), render_context.templates_created);

    items[1].height = 40;
    try view.updateElementHeight(1, null, null);
    try testing.expectEqual(@as(f64, 40), view.elementHeight(1));
    try testing.expectEqual(@as(usize, 2), render_context.templates_created);

    items[2].height = 50;
    try view.updateElementHeight(2, null, null);
    try testing.expectEqual(@as(f64, 50), view.elementHeight(2));
    try testing.expectEqual(@as(usize, 2), render_context.templates_created);
    try testing.expectEqual(@as(f64, 115), view.range_map.size());
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try testing.expectEqual(@as(usize, 0), render_context.data_index_mismatches);
}

test "ListView: reuses a bounded row pool while measuring appended rows" {
    const allocator = testing.allocator;
    var render_context = PromotionRenderContext{ .allocator = allocator };
    var delegate = list.CachedListVirtualDelegate.init(
        allocator,
        @ptrCast(&render_context),
        estimateTwoHundredHeight,
        anchorTemplateId,
    );
    defer delegate.deinit();
    var interface = delegate.interface();
    interface.has_dynamic_height = alwaysDynamicHeight;
    var view = ListView.init(allocator, interface);
    view.support_dynamic_heights = true;
    view.setDomRenderer(render_context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 300);
    defer fixture.deinit();
    var view_open = true;
    defer if (view_open) view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 300));

    var items: [200]AnchorItem = undefined;
    for (&items, 0..) |*item, i| item.* = .{
        .id = i,
        .height = if (i % 2 == 0) 30 else 20,
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);

    var warmed: usize = 0;
    for (0..100) |batch| {
        try view.splice(view.count(), 0, refs[batch * 2 .. batch * 2 + 2]);
        view.setScrollTop(view.scrollHeight());
        try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 300));
        if (batch == 49) warmed = render_context.live_templates;
    }
    try testing.expect(warmed > 0);
    try testing.expectEqual(warmed, render_context.live_templates);
    try testing.expectEqual(@as(usize, 0), render_context.data_index_mismatches);

    view.deinit();
    view_open = false;
    try testing.expectEqual(@as(usize, 0), render_context.live_templates);
}

test "ListView: batches dynamic height measurements" {
    const allocator = testing.allocator;
    var context = BatchingRenderContext.init(allocator);
    defer context.deinit();
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&context),
        .get_height = batchingGetHeight25,
        .get_template_id = anchorTemplateId,
        .has_dynamic_height = alwaysDynamicHeight,
        .set_dynamic_height = batchingPublishHeight,
    });
    view.support_dynamic_heights = true;
    view.setDomRenderer(context.renderer());
    view.dynamic_height_read_observer = .{
        .context = @ptrCast(&context),
        .callback = batchingHeightReadObserver,
    };

    var items: [10]AnchorItem = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .id = i, .height = 5 };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    const expected_reads = [_]BatchingHeightRead{
        .{ .rendered_rows = 4, .unconstrained_rows = 4 },
        .{ .rendered_rows = 4, .unconstrained_rows = 4 },
        .{ .rendered_rows = 4, .unconstrained_rows = 4 },
        .{ .rendered_rows = 4, .unconstrained_rows = 4 },
        .{ .rendered_rows = 8, .unconstrained_rows = 8 },
        .{ .rendered_rows = 8, .unconstrained_rows = 8 },
        .{ .rendered_rows = 8, .unconstrained_rows = 8 },
        .{ .rendered_rows = 8, .unconstrained_rows = 8 },
        .{ .rendered_rows = 10, .unconstrained_rows = 10 },
        .{ .rendered_rows = 10, .unconstrained_rows = 10 },
    };
    try testing.expectEqual(expected_reads.len, context.height_reads.items.len);
    for (expected_reads, context.height_reads.items) |expected, actual| {
        try testing.expectEqual(expected.rendered_rows, actual.rendered_rows);
        try testing.expectEqual(expected.unconstrained_rows, actual.unconstrained_rows);
    }
    for (&context.published) |published| {
        try testing.expectEqual(@as(?f64, 5), published);
    }
    for (context.render_counts) |count| {
        try testing.expectEqual(@as(usize, 1), count);
    }
    try testing.expectEqual(@as(usize, 10), view.domRowCount());
    for (0..10) |index| {
        var rendered = false;
        for (view.dom_host.?.rows.items) |row| {
            if (row.index == index) rendered = true;
        }
        try testing.expect(rendered);
    }
    try testing.expectEqual(@as(usize, 0), context.disposed_elements);
}

test "ListView: does not render an existing row again when the estimated render range changes" {
    const allocator = testing.allocator;
    var context = BehaviorRenderContext.init(allocator);
    defer context.deinit();
    var view = ListView.init(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = anchorGetHeight20,
        .get_template_id = anchorTemplateId,
    });
    view.setDomRenderer(context.renderer());

    var items = [_]AnchorItem{
        .{ .id = 1, .height = 20 },
        .{ .id = 2, .height = 20 },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, &refs) |*item, *ref| ref.* = @ptrCast(item);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, context.rendered.items);

    var row1_node: ?*ui.Node = null;
    for (view.dom_host.?.rows.items) |row| {
        if (row.index == 1) row1_node = row.node;
    }
    try testing.expect(row1_node != null);

    try view.renderWithEstimatedRange(0, 100);
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, context.rendered.items);
    var row1_after: ?*ui.Node = null;
    for (view.dom_host.?.rows.items) |row| {
        if (row.index == 1) row1_after = row.node;
    }
    try testing.expectEqual(row1_node, row1_after);
}

fn runCollapseRecoveryCase(
    allocator: std.mem.Allocator,
    horizontal_scrolling: bool,
    support_dynamic_heights: bool,
) !void {
    var context = BehaviorRenderContext.init(allocator);
    defer context.deinit();
    var view = try ListView.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&renderer_context),
            .get_height = anchorGetHeight20,
            .get_template_id = anchorTemplateId,
            .get_dynamic_height = anchorConstant20,
        },
        .{
            .horizontal_scrolling = horizontal_scrolling,
            .support_dynamic_heights = support_dynamic_heights,
        },
    );
    view.setDomRenderer(context.renderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 200);
    defer fixture.deinit();
    var view_open = true;
    defer if (view_open) view.deinit();
    context.view = &view;
    context.fixture = &fixture;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));

    var first = [_]AnchorItem{.{ .id = 42, .height = 20 }};
    var first_refs = [_]list.Element{@ptrCast(&first[0])};
    try view.splice(0, 0, &first_refs);
    context.collapse_on_render = true;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqual(@as(usize, 1), view.count());
    try testing.expectEqual(@as(usize, 0), view.domRowCount());
    try testing.expectEqualSlices(usize, &.{42}, context.rendered.items);
    try testing.expectEqualSlices(usize, &.{42}, context.disposed.items);

    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqualSlices(usize, &.{ 42, 42 }, context.rendered.items);
    try testing.expectEqual(@as(usize, 1), context.templates);
    var row_node: ?*ui.Node = null;
    for (view.dom_host.?.rows.items) |row| {
        if (row.index == 0) row_node = row.node;
    }
    try testing.expect(row_node != null);
    try expectDomRowText(&view, allocator, 0, "42");

    var replacement = [_]AnchorItem{.{ .id = 7, .height = 20 }};
    var replacement_refs = [_]list.Element{@ptrCast(&replacement[0])};
    try view.splice(0, 1, &replacement_refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    var replaced_row_node: ?*ui.Node = null;
    for (view.dom_host.?.rows.items) |row| {
        if (row.index == 0) replaced_row_node = row.node;
    }
    try testing.expectEqual(row_node, replaced_row_node);
    try expectDomRowText(&view, allocator, 0, "7");
    try testing.expectEqualSlices(usize, &.{ 42, 42, 7 }, context.rendered.items);
    try testing.expectEqualSlices(usize, &.{ 42, 42 }, context.disposed.items);
    try testing.expectEqual(@as(usize, 1), context.templates);

    view.deinit();
    view_open = false;
    try testing.expectEqual(@as(usize, 0), context.templates);
    try testing.expectEqualSlices(usize, &.{ 42, 42, 7 }, context.disposed.items);
}

test "ListView: recovers when rendering collapses the viewport (horizontal: false, dynamic: false)" {
    try runCollapseRecoveryCase(testing.allocator, false, false);
}

test "ListView: recovers when rendering collapses the viewport (horizontal: false, dynamic: true)" {
    try runCollapseRecoveryCase(testing.allocator, false, true);
}

test "ListView: recovers when rendering collapses the viewport (horizontal: true, dynamic: false)" {
    try runCollapseRecoveryCase(testing.allocator, true, false);
}

const HorizontalWidthRead = struct {
    rendered_rows: usize,
    fit_content_rows: usize,
};

const HorizontalWidthContext = struct {
    view: ?*ListView = null,
    reads: std.array_list.Managed(HorizontalWidthRead),

    fn init(allocator: std.mem.Allocator) HorizontalWidthContext {
        return .{ .reads = std.array_list.Managed(HorizontalWidthRead).init(allocator) };
    }

    fn deinit(self: *HorizontalWidthContext) void {
        self.reads.deinit();
    }
};

fn horizontalWidth(context: *anyopaque, element: list.Element) ?usize {
    const self: *HorizontalWidthContext = @ptrCast(@alignCast(context));
    const view = self.view orelse return null;
    const host = if (view.dom_host) |*mounted| mounted else return null;
    var fit_content_rows: usize = 0;
    for (host.rows.items) |row| {
        const width = row.node.style().width orelse continue;
        if (width == .auto) fit_content_rows += 1;
    }
    const item: *const Item = @ptrCast(@alignCast(element));
    self.reads.append(.{
        .rendered_rows = host.rowCount(),
        .fit_content_rows = fit_content_rows,
    }) catch {};
    const index: usize = @intCast(item.label - 'a');
    // Terminal cell counterpart of the browser test's padding/border-derived
    // widths: rows 0..4 measure 100, 104, 108, 112 and 116 cells.
    return 100 + 4 * (index % 5);
}

fn expectHorizontalRowWidth(view: *const ListView, expected: usize) !void {
    const host = &(view.dom_host orelse return error.MissingRowHost);
    try testing.expectEqual(@as(usize, 5), host.rowCount());
    for (host.rows.items) |row| {
        const width = row.node.style().width orelse return error.MissingRowWidth;
        const cells = switch (width) {
            .cells => |value| @as(usize, @intFromFloat(@round(value))),
            else => return error.UnexpectedRowWidth,
        };
        try testing.expectEqual(expected, cells);
    }
}

fn expectHorizontalWidthBatch(
    context: *HorizontalWidthContext,
    view: *const ListView,
    expected_content_width: usize,
    expected_row_width: usize,
) !void {
    try testing.expectEqual(@as(usize, 5), context.reads.items.len);
    for (context.reads.items) |read| {
        try testing.expectEqual(@as(usize, 5), read.rendered_rows);
        try testing.expectEqual(@as(usize, 5), read.fit_content_rows);
    }
    try testing.expectEqual(expected_content_width, view.contentWidth());
    try expectHorizontalRowWidth(view, expected_row_width);
    context.reads.clearRetainingCapacity();
}

test "ListView: batches horizontal width measurements" {
    const allocator = testing.allocator;
    var context = HorizontalWidthContext.init(allocator);
    defer context.deinit();
    var view = try ListView.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&context),
            .get_height = getHeight,
            .get_template_id = getTemplateId,
            .get_width = horizontalWidth,
        },
        .{ .horizontal_scrolling = true },
    );
    context.view = &view;
    view.setDomRenderer(itemRenderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 200, 100);
    defer fixture.deinit();
    defer view.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 200, 100);

    var items: [10]Item = undefined;
    var refs: [10]list.Element = undefined;
    for (&items, 0..) |*item, index| {
        item.* = .{ .label = @intCast(@as(usize, 'a') + index), .height = 20 };
        refs[index] = @ptrCast(item);
    }
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, rect);
    try expectHorizontalWidthBatch(&context, &view, 116, 199);

    view.setScrollTop(100);
    try fixture.paint(&view, rect);
    try expectHorizontalWidthBatch(&context, &view, 116, 199);

    try view.updateOptions(.{ .horizontal_scrolling = false });
    try view.updateOptions(.{ .horizontal_scrolling = true });
    try expectHorizontalWidthBatch(&context, &view, 116, 199);
}

const TextItem = struct {
    text: []const u8,
};

fn textItemRenderElement(
    _: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const item: *const TextItem = @ptrCast(@alignCast(element));
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(item.text);
}

test "ListView: measures natural row width in cells and scrolls horizontally" {
    const allocator = testing.allocator;
    var view = try ListView.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&renderer_context),
            .get_height = getHeightOne,
            .get_template_id = zeroTemplateId,
        },
        .{ .horizontal_scrolling = true },
    );
    view.setDomRenderer(.{
        .context = @ptrCast(&renderer_context),
        .render_template = domTemplate,
        .render_element = textItemRenderElement,
    });

    var items = [_]TextItem{
        .{ .text = "abc" },
        .{ .text = "abcdefghij" },
    };
    var refs: [items.len]list.Element = undefined;
    for (&items, 0..) |*item, index| refs[index] = @ptrCast(item);
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 4);
    defer fixture.deinit();
    defer view.deinit();
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 4));
    try testing.expectEqual(@as(usize, 10), view.contentWidth());

    const rect = ui.Rect.fromFloats(0, 0, 8, 4);
    try fixture.paint(&view, rect);
    try testing.expectEqual(@as(usize, 2), view.maxScrollLeft());
    {
        const grid = fixture.window.grid();
        const row = try grid.rowText(allocator, 1);
        defer allocator.free(row);
        try testing.expect(std.mem.startsWith(u8, row, "abcdefgh"));
    }

    view.setScrollLeft(1);
    try fixture.paint(&view, rect);
    {
        const grid = fixture.window.grid();
        const row = try grid.rowText(allocator, 1);
        defer allocator.free(row);
        try testing.expect(std.mem.startsWith(u8, row, "bcdefghi"));
    }
    view.setScrollLeft(99);
    try testing.expectEqual(@as(usize, 2), view.scrollLeft());
    try fixture.paint(&view, rect);
    {
        const grid = fixture.window.grid();
        const row = try grid.rowText(allocator, 1);
        defer allocator.free(row);
        try testing.expect(std.mem.startsWith(u8, row, "cdefghij"));
    }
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

    // Scrolling removes the row that left the window; the entering row reuses
    // the pooled template and the shared rows keep their templates.
    view.scrollBy(1);
    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 3), counter.templates);
    try testing.expectEqual(@as(usize, 0), counter.disposed);
    try testing.expectEqual(@as(usize, 3), view.domRowCount());

    // Replacing an element releases its old element binding; the pooled row
    // and template are reused and the other visible rows keep their nodes.
    counter.disposed_elements = 0;
    var replacement = Item{ .label = 'f' };
    try view.splice(2, 1, &.{@ptrCast(&replacement)});
    try view.renderDom(&doc, root, ui.Rect.fromFloats(0, 0, 10, 3), null);
    try testing.expectEqual(@as(usize, 1), counter.disposed_elements);
    try testing.expectEqual(@as(usize, 3), counter.templates);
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

    // Changing the delegate template id for the same visible element releases
    // the old element binding and creates the newly selected template.
    items[0].template_id = 1;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 2));
    try testing.expectEqual(@as(usize, 1), counter.disposed_elements[0]);
    try testing.expectEqual(@as(usize, 0), counter.disposed_templates[0]);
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

    // Switching back reuses the pooled template id again (without another
    // template allocation) and replaces only the changed row.
    items[0].template_id = 0;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 10, 2));
    try testing.expectEqual(@as(usize, 1), counter.templates[0]);
    try testing.expectEqual(@as(usize, 0), counter.disposed_templates[1]);
    try testing.expectEqual(@as(usize, 0), counter.disposed_templates[0]);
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

const ReentrantContext = struct {
    view: *ListView,
    remove_all_on: ?*const Item = null,
    splice_on: ?*const Item = null,
    splice_index: usize = 0,
    splice_delete: usize = 0,
    splice_items: []const list.Element = &.{},
};

fn reentrantElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *ReentrantContext = @ptrCast(@alignCast(context));
    const item: *const Item = @ptrCast(@alignCast(element));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(item.label, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
    if (self.remove_all_on == item) {
        self.remove_all_on = null;
        try self.view.splice(0, self.view.count(), &.{});
    }
    if (self.splice_on == item) {
        self.splice_on = null;
        try self.view.splice(self.splice_index, self.splice_delete, self.splice_items);
    }
}

const CollapseContext = struct {
    view: *ListView,
    fixture: ?*WindowFixture = null,
    collapse_on_render: bool = false,
};

fn collapseElement(
    context: *anyopaque,
    element: list.Element,
    _: usize,
    template: *anyopaque,
    _: list.DomRowDetails,
) anyerror!void {
    const self: *CollapseContext = @ptrCast(@alignCast(context));
    const item: *const Item = @ptrCast(@alignCast(element));
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(item.label, &buffer) catch return error.InvalidCodepoint;
    const text: *ui.Node = @ptrCast(@alignCast(template));
    try text.setTextContent(buffer[0..len]);
    if (self.collapse_on_render) {
        self.collapse_on_render = false;
        try self.fixture.?.paint(self.view, ui.Rect.fromFloats(0, 0, 20, 0));
    }
}

fn expectDomRowText(view: *const ListView, allocator: std.mem.Allocator, index: usize, expected: []const u8) !void {
    const host = &view.dom_host.?;
    for (host.rows.items) |row| {
        if (row.index != index) continue;
        const text = try row.node.textContentAlloc(allocator);
        defer allocator.free(text);
        try testing.expectEqualStrings(expected, text);
        return;
    }
    return error.RowNotFound;
}

fn expectDomRowIndex(view: *const ListView, index: usize, expected: usize) !void {
    const host = &view.dom_host.?;
    for (host.rows.items) |row| {
        if (row.index != index) continue;
        var buffer: [32]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{expected});
        try testing.expectEqualStrings(value, row.node.getAttribute("data-index") orelse "");
        return;
    }
    return error.RowNotFound;
}

fn itemLabel(element: list.Element) u21 {
    const item: *const Item = @ptrCast(@alignCast(element));
    return item.label;
}

fn elementHeight(view: *const ListView, index: usize) f64 {
    const top = view.range_map.positionAt(@intCast(index));
    const next = if (index + 1 < view.count()) view.range_map.positionAt(@intCast(index + 1)) else view.range_map.size();
    return next - top;
}

test "ListView: does not render stale insertion ranges after a reentrant viewport collapse" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    var context = CollapseContext{ .view = &view };
    view.setDomRenderer(.{
        .context = @ptrCast(&context),
        .render_template = domTemplate,
        .render_element = collapseElement,
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 200);
    defer fixture.deinit();
    defer view.deinit();
    context.fixture = &fixture;

    var initial = [_]Item{ .{ .label = '1', .height = 20 }, .{ .label = '2', .height = 20 }, .{ .label = '3', .height = 20 } };
    var initial_refs: [initial.len]list.Element = undefined;
    for (&initial, 0..) |*item, i| initial_refs[i] = @ptrCast(item);
    try view.splice(0, 0, &initial_refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqual(@as(usize, 3), view.domRowCount());

    var replacement = [_]Item{ .{ .label = '4', .height = 20 }, .{ .label = '5', .height = 20 }, .{ .label = '6', .height = 20 } };
    var replacement_refs: [replacement.len]list.Element = undefined;
    for (&replacement, 0..) |*item, i| replacement_refs[i] = @ptrCast(item);
    context.collapse_on_render = true;
    try view.splice(0, 3, &replacement_refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    const collapsed_rows = view.domRowCount();
    try testing.expectEqual(@as(usize, 0), collapsed_rows);

    var last = Item{ .label = '7', .height = 20 };
    try view.splice(0, 3, &.{@ptrCast(&last)});
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 200));
    try testing.expectEqual(@as(usize, 1), view.count());
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try expectDomRowText(&view, allocator, 0, "7");
    const grid = fixture.window.grid();
    const rendered = try grid.rowText(allocator, 0);
    defer allocator.free(rendered);
    try testing.expect(std.mem.startsWith(u8, rendered, "7"));
}

test "ListView: preserves existing rows while measuring overestimated appended rows" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 300);
    defer fixture.deinit();
    defer view.deinit();

    var first = Item{ .label = '0', .height = 400 };
    try view.splice(0, 0, &.{@ptrCast(&first)});
    view.setScrollTop(view.range_map.size());
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 300));
    const original_content = blk: {
        for (view.dom_host.?.rows.items) |row| {
            if (row.index == 0) break :blk row.node.firstChild().?;
        }
        return error.RowNotFound;
    };
    try testing.expect(view.domRoot().?.contains(original_content));

    var appended = [_]Item{ .{ .label = '1', .height = 30 }, .{ .label = '2', .height = 20 } };
    var appended_refs: [appended.len]list.Element = undefined;
    for (&appended, 0..) |*item, i| appended_refs[i] = @ptrCast(item);
    try view.splice(1, 0, &appended_refs);
    view.setScrollTop(view.range_map.size());
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 300));

    var same_content = false;
    for (view.dom_host.?.rows.items) |row| {
        if (row.index == 0) same_content = row.node.firstChild() == original_content;
    }
    try testing.expect(same_content);
    try testing.expect(view.domRoot().?.contains(original_content));
    try testing.expectEqual(@as(f64, 450), view.range_map.size());
    try testing.expectEqual(@as(f64, 150), view.scroll_top);
}

test "ListView: does not promote a retained row after a reentrant splice" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    var context = ReentrantContext{ .view = &view };
    view.setDomRenderer(.{
        .context = @ptrCast(&context),
        .render_template = domTemplate,
        .render_element = reentrantElement,
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    var elements: [10]Item = undefined;
    for (&elements, 0..) |*item, i| item.* = .{ .label = @intCast('0' + i), .height = 100 };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    elements[0].height = 20;
    elements[1].height = 20;
    try view.splice(0, 2, refs[0..2]);
    context.splice_on = &elements[1];
    context.splice_index = 0;
    context.splice_delete = 1;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    try testing.expectEqual(@as(usize, elements.len - 1), view.count());
    try testing.expectEqual(@as(usize, 2), view.domRowCount());
    try testing.expectEqual(@as(u21, '1'), itemLabel(view.elementAt(0).?));
    try testing.expectEqual(@as(u21, '2'), itemLabel(view.elementAt(1).?));
    try expectDomRowText(&view, allocator, 0, "1");
    try expectDomRowText(&view, allocator, 1, "2");
    const grid = fixture.window.grid();
    const first_line = try grid.rowText(allocator, 0);
    defer allocator.free(first_line);
    try testing.expect(std.mem.startsWith(u8, first_line, "1"));
    const second_line = try grid.rowText(allocator, 20);
    defer allocator.free(second_line);
    try testing.expect(std.mem.startsWith(u8, second_line, "2"));
}

test "ListView: preserves delegated height measurements after a reentrant replacement" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    var context = ReentrantContext{ .view = &view };
    view.setDomRenderer(.{
        .context = @ptrCast(&context),
        .render_template = domTemplate,
        .render_element = reentrantElement,
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    var elements = [_]Item{
        .{ .label = 'd', .height = 100 },
        .{ .label = 'o', .height = 100 },
        .{ .label = 'l', .height = 100 },
    };
    var replacement = Item{ .label = 'r', .height = 100 };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    elements[0].height = 20;
    try view.splice(0, 1, refs[0..1]);
    context.splice_on = &elements[1];
    context.splice_index = 1;
    context.splice_delete = 1;
    context.splice_items = &.{@ptrCast(&replacement)};
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    try testing.expectEqual(@as(f64, 220), view.range_map.size());
    try testing.expectEqual(@as(usize, 3), view.count());
    try testing.expectEqual(@as(u21, 'd'), itemLabel(view.elementAt(0).?));
    try testing.expectEqual(@as(u21, 'r'), itemLabel(view.elementAt(1).?));
    try testing.expectEqual(@as(u21, 'l'), itemLabel(view.elementAt(2).?));
    try testing.expectEqual(@as(f64, 20), elementHeight(&view, 0));
    try testing.expectEqual(@as(f64, 100), elementHeight(&view, 1));
    try testing.expectEqual(@as(f64, 100), elementHeight(&view, 2));
    try expectDomRowText(&view, allocator, 0, "d");
    try expectDomRowText(&view, allocator, 1, "r");
    const grid = fixture.window.grid();
    const first_line = try grid.rowText(allocator, 0);
    defer allocator.free(first_line);
    try testing.expect(std.mem.startsWith(u8, first_line, "d"));
    const replaced_line = try grid.rowText(allocator, 20);
    defer allocator.free(replaced_line);
    try testing.expect(std.mem.startsWith(u8, replaced_line, "r"));
}

test "ListView: handles removing all items during dynamic height measurement" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    var context = ReentrantContext{ .view = &view };
    view.setDomRenderer(.{
        .context = @ptrCast(&context),
        .render_template = domTemplate,
        .render_element = reentrantElement,
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 100);
    defer fixture.deinit();
    defer view.deinit();
    var elements = [_]Item{
        .{ .label = '0', .height = 100 },
        .{ .label = '1', .height = 100 },
        .{ .label = '2', .height = 100 },
    };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    elements[0].height = 20;
    try view.splice(0, 1, refs[0..1]);
    context.remove_all_on = &elements[1];
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 100));

    try testing.expectEqual(@as(usize, 0), view.count());
    try testing.expectEqual(@as(usize, 0), view.domRowCount());
}

test "ListView: handles a reentrant shrink that leaves later probed indices out of bounds" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    var context = ReentrantContext{ .view = &view };
    view.setDomRenderer(.{
        .context = @ptrCast(&context),
        .render_template = domTemplate,
        .render_element = reentrantElement,
    });

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 4);
    defer fixture.deinit();
    defer view.deinit();
    var elements: [4]Item = undefined;
    for (&elements, 0..) |*item, i| item.* = .{ .label = @intCast('0' + i) };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 4));

    context.splice_on = &elements[1];
    context.splice_index = 1;
    context.splice_delete = 3;
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 4));

    try testing.expectEqual(@as(usize, 1), view.count());
    try testing.expectEqual(@as(usize, 1), view.domRowCount());
    try expectDomRowText(&view, allocator, 0, "0");
}

test "ListView: does not throw when laid out with a collapsed viewport and zero-height dynamic items" {
    const allocator = testing.allocator;
    var view = makeView(allocator);
    view.setDomRenderer(itemRenderer());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 2);
    defer fixture.deinit();
    defer view.deinit();

    var elements = [_]Item{
        .{ .label = '0', .height = 0 },
        .{ .label = '1', .height = 0 },
        .{ .label = '2', .height = 0 },
    };
    var refs: [elements.len]list.Element = undefined;
    for (&elements, 0..) |*item, i| refs[i] = @ptrCast(item);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 0));
    try view.splice(0, 0, &refs);
    try fixture.paint(&view, ui.Rect.fromFloats(0, 0, 20, 0));
    try testing.expectEqual(@as(usize, 3), view.count());
    try testing.expectEqual(@as(f64, 0), view.maxScroll());
    try testing.expectEqual(@as(usize, 0), view.domRowCount());
}

test "ListView: preserves offscreen rows when extending user selection with shift click" {
    const allocator = testing.allocator;
    var view = try ListView.initWithOptions(allocator, .{
        .context = @ptrCast(&renderer_context),
        .get_height = getHeight,
        .get_template_id = getTemplateId,
    }, .{ .user_selection = true });
    view.setDomRenderer(itemRenderer());

    var items: [10]Item = undefined;
    var refs: [10]list.Element = undefined;
    for (&items, &refs, 0..) |*item, *ref, index| {
        item.* = .{ .label = 'a' + @as(u21, @intCast(index)) };
        ref.* = @ptrCast(item);
    }
    try view.splice(0, 0, &refs);

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 20, 3);
    defer fixture.deinit();
    defer view.deinit();
    const rect = ui.Rect.fromFloats(0, 0, 20, 3);
    try fixture.paint(&view, rect);

    const first_row = view.domElement(0).?;
    // Terminal adaptation of the document selectionchange after selecting
    // rows 0..2. Scrolling away must keep those rows materialized.
    view.setUserSelectionBounds(0, 2);
    view.setScrollTop(5);
    try fixture.paint(&view, rect);
    try testing.expectEqual(first_row, view.domElement(0).?);
    const extension_row = view.domElement(7).?;

    // Shift-clicking row 7 extends the existing range to 0..7 without
    // dropping the previously selected offscreen row nodes.
    view.setUserSelectionBounds(0, 7);
    try fixture.paint(&view, rect);
    try testing.expectEqual(first_row, view.domElement(0).?);
    try testing.expectEqual(extension_row, view.domElement(7).?);
}
