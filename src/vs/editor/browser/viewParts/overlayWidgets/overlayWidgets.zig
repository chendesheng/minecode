// Port of `src/vs/editor/browser/viewParts/overlayWidgets/overlayWidgets.ts`.
//
// Terminal adaptation: upstream positions widget DOM nodes from the layout
// info and page geometry; the terminal maps the same corner preferences to
// cells and builds each widget through the `ui` document. The widget list,
// add/remove/layout lifecycle and focus restoration stay view-part behavior.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const editorBrowser = @import("../../editorBrowser.zig");
const events = @import("../../../common/viewEvents.zig");
const ViewContext = @import("../../../common/viewModel/viewContext.zig").ViewContext;
const ViewPart = @import("../../view/viewPart.zig").ViewPart;
const rendering = @import("../../view/renderingContext.zig");
const IOverlayWidget = editorBrowser.IOverlayWidget;

/// A placed widget rectangle, used by the host for hit testing.
pub const WidgetRect = struct {
    node: *ui.Node,
    widget_context: ?*anyopaque = null,
    left: usize,
    top: usize,
    width: usize,
    height: usize,

    pub fn contains(self: WidgetRect, x: usize, y: usize) bool {
        return x >= self.left and x < self.left + self.width and
            y >= self.top and y < self.top + self.height;
    }
};

/// Port of `ViewOverlayWidgets` (terminal paint boundary).
pub const ViewOverlayWidgets = struct {
    base: ViewPart = undefined,
    attached: bool = false,
    target: ?RenderTarget = null,
    allocator: Allocator,
    widgets: std.ArrayList(IOverlayWidget),
    entries: std.ArrayList(WidgetRect),
    window: ?*ui.Window = null,
    view_layout: ?@import("../../../common/viewModel.zig").IViewLayout = null,

    pub const RenderTarget = struct {
        doc: *ui.Document,
        window: *ui.Window,
        root: *ui.Node,
        overflow: ?*ui.Node,
        allow_overflow: bool,
        cols: usize,
        host: ?*editorBrowser.RetainedViewPartHost,
    };

    pub fn attach(self: *ViewOverlayWidgets, context: *ViewContext) void {
        self.base.init(context, .{ .onConfigurationChanged = onConfiguration }, prepareRender, renderPart);
        self.attached = true;
    }

    fn onConfiguration(_: *anyopaque, _: *const events.ViewConfigurationChangedEvent) bool {
        return true;
    }

    pub fn forceShouldRender(self: *ViewOverlayWidgets) void {
        if (self.attached) self.base.handler.forceShouldRender();
    }

    fn prepareRender(_: *ViewPart, _: *rendering.RenderingContext) void {}

    fn renderPart(part: *ViewPart, ctx: *rendering.RestrictedRenderingContext) anyerror!void {
        const self: *ViewOverlayWidgets = @fieldParentPtr("base", part);
        const target = self.target orelse return;
        try self.renderRetainedWithOverflow(target.doc, target.root, target.overflow, target.allow_overflow, target.cols, @intFromFloat(ctx.viewportHeight), target.window, target.host);
    }

    pub fn init(allocator: Allocator) ViewOverlayWidgets {
        return .{
            .allocator = allocator,
            .widgets = .empty,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *ViewOverlayWidgets) void {
        if (self.attached) self.base.deinit();
        self.attached = false;
        self.prepareNodeReset(true);
        self.widgets.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    pub fn add(self: *ViewOverlayWidgets, widget: IOverlayWidget) !void {
        try self.widgets.append(self.allocator, widget);
        self.forceShouldRender();
        self.updateMaxMinWidth();
    }

    /// Terminal widget positions can depend on the measured viewport.
    /// Resolve the registered ID now and read cell coordinates in the part pass.
    pub fn setWidgetPosition(self: *ViewOverlayWidgets, id: []const u8) bool {
        for (self.widgets.items) |registered| {
            const widget = registered;
            if (!std.mem.eql(u8, widget.get_id(widget.context), id)) continue;
            // Position can stay fixed while the requested minimum changes.
            self.updateMaxMinWidth();
            self.forceShouldRender();
            return true;
        }
        return false;
    }

    pub fn remove(self: *ViewOverlayWidgets, id: []const u8) bool {
        for (self.widgets.items, 0..) |widget, index| {
            if (std.mem.eql(u8, widget.get_id(widget.context), id)) {
                _ = self.widgets.orderedRemove(index);
                self.forceShouldRender();
                if (widget.on_before_node_removed) |callback| callback(widget.context, true);
                for (self.entries.items, 0..) |entry, entry_index| {
                    if (entry.widget_context != widget.context) continue;
                    _ = self.entries.orderedRemove(entry_index);
                    if (self.window) |window| window.removeLayoutSubtree(entry.node);
                    entry.node.remove();
                    break;
                }
                self.updateMaxMinWidth();
                return true;
            }
        }
        return false;
    }

    pub fn prepareNodeReset(self: *ViewOverlayWidgets, leaving_document: bool) void {
        self.forceShouldRender();
        for (self.widgets.items) |widget| {
            if (widget.on_before_node_removed) |callback| callback(widget.context, leaving_document);
        }
        if (leaving_document) {
            self.entries.clearRetainingCapacity();
            self.window = null;
        }
    }

    fn updateMaxMinWidth(self: *const ViewOverlayWidgets) void {
        if (self.view_layout) |layout| layout.setOverlayMinWidth(self.maxMinContentWidth());
    }

    /// Upstream `_overlayWidgetsMinWidth`: the editor content is at least this
    /// wide while a registered widget asks for it.
    pub fn maxMinContentWidth(self: *const ViewOverlayWidgets) usize {
        var result: usize = 0;
        for (self.widgets.items) |widget| {
            if (widget.get_min_content_width) |get| result = @max(result, get(widget.context));
        }
        return result;
    }

    /// Port of `ViewOverlayWidgets.render`. Builds the widget subtree into the
    /// terminal document and records the placed rectangles.
    pub fn render(
        self: *ViewOverlayWidgets,
        doc: *ui.Document,
        root: *ui.Node,
        cols: usize,
        editor_height: usize,
    ) !void {
        try self.renderRetained(doc, root, cols, editor_height, null);
    }

    pub fn renderRetained(self: *ViewOverlayWidgets, doc: *ui.Document, root: *ui.Node, cols: usize, editor_height: usize, host: ?*editorBrowser.RetainedViewPartHost) !void {
        return self.renderRetainedWithOverflow(doc, root, null, false, cols, editor_height, if (host) |current| current.window else null, host);
    }

    pub fn renderRetainedWithOverflow(
        self: *ViewOverlayWidgets,
        doc: *ui.Document,
        root: *ui.Node,
        overflowing_root: ?*ui.Node,
        allow_overflow: bool,
        cols: usize,
        editor_height: usize,
        window: ?*ui.Window,
        host: ?*editorBrowser.RetainedViewPartHost,
    ) !void {
        self.window = window;
        var old = self.entries;
        self.entries = .empty;
        defer old.deinit(self.allocator);

        // Upstream sorts overlay widgets by `stackOrdinal` before resolving
        // per-preference stack coordinates.
        const Ordered = struct {
            index: usize,
            ordinal: ?i32,
        };
        const order = try self.allocator.alloc(Ordered, self.widgets.items.len);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, index| {
            const widget = self.widgets.items[index];
            slot.* = .{
                .index = index,
                .ordinal = if (widget.get_stack_ordinal) |get| get(widget.context) else null,
            };
        }
        support_sort.unstable(Ordered, order, {}, struct {
            fn lessThan(_: void, a: Ordered, b: Ordered) bool {
                const left = a.ordinal orelse 0;
                const right = b.ordinal orelse 0;
                if (left != right) return left < right;
                return a.index < b.index;
            }
        }.lessThan);
        var stack_coordinates = [_]usize{ 0, 0, 0, 0 };

        for (order) |ordered| {
            const widget = self.widgets.items[ordered.index];
            const width = @min(widget.width(widget.context, cols), cols);
            const height = @min(widget.height(widget.context), editor_height);
            var old_index: ?usize = null;
            for (old.items, 0..) |entry, index| {
                if (entry.widget_context == widget.context) {
                    old_index = index;
                    break;
                }
            }
            if (width == 0 or height == 0) {
                if (old_index) |index| {
                    if (widget.on_before_node_removed) |callback| callback(widget.context, false);
                    removeEntry(host, old.orderedRemove(index));
                }
                continue;
            }

            const preference = widget.get_position(widget.context);
            const stacked = ordered.ordinal != null and widget.get_position_coordinates == null;
            var top: usize = switch (preference) {
                .top_right_corner, .top_center, .top_left_corner => 0,
                .bottom_right_corner => editor_height -| height,
            };
            if (stacked) top = stack_coordinates[@backingInt(preference)];
            var left: usize = switch (preference) {
                .top_right_corner, .bottom_right_corner => cols -| width,
                .top_center => (cols -| width) / 2,
                .top_left_corner => 0,
            };
            if (widget.get_position_coordinates) |position| {
                const coordinates = position(widget.context, cols, editor_height, width, height) orelse {
                    if (old_index) |index| {
                        if (widget.on_before_node_removed) |callback| callback(widget.context, false);
                        removeEntry(host, old.orderedRemove(index));
                    }
                    continue;
                };
                // Explicit coordinates are paint positions, not requests to
                // fit inside the editor; upstream does not clamp them.
                top = coordinates.top;
                left = coordinates.left;
            }
            if (stacked) {
                const slot = &stack_coordinates[@backingInt(preference)];
                switch (preference) {
                    .top_right_corner, .bottom_right_corner => slot.* += width,
                    .top_center, .top_left_corner => slot.* += height,
                }
            }

            const target_root = if (widget.allow_editor_overflow and allow_overflow)
                (overflowing_root orelse root)
            else
                root;
            var existing: ?WidgetRect = null;
            if (old_index) |index| {
                const entry = old.orderedRemove(index);
                if (entry.node.parent == target_root and entry.node.firstChild() != null) {
                    existing = entry;
                } else {
                    if (widget.on_before_node_removed) |callback| callback(widget.context, false);
                    removeEntry(host, entry);
                }
            }
            const container = if (existing) |entry| entry.node else try doc.createElement(.div);
            const geometry_changed = if (existing) |entry| entry.left != left or entry.top != top or entry.width != width or entry.height != height else true;
            if (geometry_changed) try container.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(left) },
                .top = .{ .cells = @floatFromInt(top) },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(height) },
                .overflow = .hidden,
            });
            if (existing != null) {
                const changed = if (widget.update) |update| try update(widget.context, doc, container.firstChild().?) else false;
                if (changed or geometry_changed) if (host) |retained| try retained.rebuildSubtree(container);
            } else {
                const content = try widget.build(widget.context, doc);
                _ = try container.appendChild(content);
                _ = try target_root.appendChild(container);
                if (host) |retained| try retained.addSubtree(container);
            }
            try self.entries.append(self.allocator, .{
                .node = container,
                .widget_context = widget.context,
                .left = left,
                .top = top,
                .width = width,
                .height = height,
            });
            if (widget.is_focused(widget.context)) {
                if (widget.focus_node(widget.context)) |node| _ = doc.focus(node);
            }
        }
        for (old.items) |entry| removeEntry(host, entry);
    }

    fn removeEntry(host: ?*editorBrowser.RetainedViewPartHost, entry: WidgetRect) void {
        if (host) |retained| retained.removeSubtree(entry.node);
        entry.node.remove();
    }
};

const testing = std.testing;

const FakeWidget = struct {
    node: ?*ui.Node = null,
    ordinal: ?i32 = null,
    min_width: usize = 0,

    fn id(_: *anyopaque) []const u8 {
        return "fake";
    }
    fn position(_: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
        return .top_right_corner;
    }
    fn width(_: *anyopaque, _: usize) usize {
        return 6;
    }
    fn height(_: *anyopaque) usize {
        return 2;
    }
    fn build(context: *anyopaque, doc: *ui.Document) anyerror!*ui.Node {
        const self: *FakeWidget = @ptrCast(@alignCast(context));
        self.node = try doc.createText("widget");
        return self.node.?;
    }
    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *FakeWidget = @ptrCast(@alignCast(context));
        return self.node;
    }
    fn isFocused(_: *anyopaque) bool {
        return false;
    }
    fn stackOrdinal(context: *anyopaque) ?i32 {
        return @as(*FakeWidget, @ptrCast(@alignCast(context))).ordinal;
    }
    fn minContentWidth(context: *anyopaque) usize {
        return @as(*FakeWidget, @ptrCast(@alignCast(context))).min_width;
    }

    fn interface(self: *FakeWidget) IOverlayWidget {
        return .{
            .context = self,
            .get_id = id,
            .get_position = position,
            .get_stack_ordinal = stackOrdinal,
            .get_min_content_width = minContentWidth,
            .width = width,
            .height = height,
            .build = build,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }
};

test "overlay widgets places a top-left widget at the origin" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var widget = TopLeftWidget{};
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    try part.add(widget.interface());
    try part.render(&doc, root, 20, 10);

    try testing.expectEqual(@as(usize, 1), part.entries.items.len);
    const rect = part.entries.items[0];
    try testing.expectEqual(@as(usize, 0), rect.left);
    try testing.expectEqual(@as(usize, 0), rect.top);
    try testing.expectEqual(@as(usize, 20), rect.width);
    try testing.expectEqual(@as(usize, 2), rect.height);
    try testing.expect(rect.contains(0, 0));
    try testing.expect(rect.contains(19, 1));
}

const TopLeftWidget = struct {
    node: ?*ui.Node = null,

    fn id(_: *anyopaque) []const u8 {
        return "top-left";
    }
    fn position(_: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
        return .top_left_corner;
    }
    fn width(_: *anyopaque, cols: usize) usize {
        return cols;
    }
    fn height(_: *anyopaque) usize {
        return 2;
    }
    fn build(context: *anyopaque, doc: *ui.Document) anyerror!*ui.Node {
        const self: *TopLeftWidget = @ptrCast(@alignCast(context));
        self.node = try doc.createText("top-left");
        return self.node.?;
    }
    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *TopLeftWidget = @ptrCast(@alignCast(context));
        return self.node;
    }
    fn isFocused(_: *anyopaque) bool {
        return false;
    }

    fn interface(self: *TopLeftWidget) IOverlayWidget {
        return .{
            .context = self,
            .get_id = id,
            .get_position = position,
            .width = width,
            .height = height,
            .build = build,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }
};

test "overlay widgets places a top-right widget and records its rect" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var widget = FakeWidget{};
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    try part.add(widget.interface());
    try part.render(&doc, root, 20, 10);

    try testing.expectEqual(@as(usize, 1), part.entries.items.len);
    const rect = part.entries.items[0];
    try testing.expectEqual(@as(usize, 14), rect.left);
    try testing.expectEqual(@as(usize, 0), rect.top);
    try testing.expect(rect.contains(15, 1));
    try testing.expect(!rect.contains(1, 1));
    const child = widget.node;
    try part.render(&doc, root, 16, 10);
    try testing.expectEqual(10, part.entries.items[0].left);
    try testing.expectEqual(rect.node, part.entries.items[0].node);
    try testing.expectEqual(child, widget.node);
    try testing.expect(part.remove("fake"));
    try testing.expectEqual(0, part.entries.items.len);
    try testing.expect(root.firstChild() == null);
    try testing.expectEqual(@as(usize, 0), part.widgets.items.len);
}

test "overlay widgets stack by ordinal and contribute a minimum content width" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    var low = FakeWidget{ .ordinal = 2 };
    var high = FakeWidget{ .ordinal = 1, .min_width = 30 };
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    try part.add(low.interface());
    try part.add(high.interface());
    try part.render(&doc, root, 20, 10);

    // Sorted by ordinal; upstream advances the right-corner stack coordinate
    // by the widget width, so the second widget starts at row 6.
    try testing.expectEqual(@as(usize, 2), part.entries.items.len);
    try testing.expectEqual(@as(usize, 0), part.entries.items[0].top);
    try testing.expectEqual(@as(usize, 6), part.entries.items[1].top);
    try testing.expectEqual(@as(usize, 14), part.entries.items[0].left);
    try testing.expectEqual(@as(usize, 14), part.entries.items[1].left);
    try testing.expectEqual(@as(usize, 30), part.maxMinContentWidth());
}

test "overlay widgets with an absent ordinal do not consume the zero stack" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 12 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    var unstacked = FakeWidget{};
    var zero = FakeWidget{ .ordinal = 0 };
    var last = FakeWidget{ .ordinal = 1 };
    try part.add(unstacked.interface());
    try part.add(zero.interface());
    try part.add(last.interface());
    try part.render(&doc, root, 20, 12);
    try testing.expectEqual(0, part.entries.items[0].top);
    try testing.expectEqual(0, part.entries.items[1].top);
    try testing.expectEqual(6, part.entries.items[2].top);
}

test "overlay widgets place bottom-right/top-center and restore focus" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const FlexWidget = struct {
        node: ?*ui.Node = null,
        pref: editorBrowser.OverlayWidgetPositionPreference,
        w: usize,
        h: usize,
        focused: bool,

        fn id(_: *anyopaque) []const u8 {
            return "flex";
        }
        fn position(context: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
            return @as(*@This(), @ptrCast(@alignCast(context))).pref;
        }
        fn width(context: *anyopaque, _: usize) usize {
            return @as(*@This(), @ptrCast(@alignCast(context))).w;
        }
        fn height(context: *anyopaque) usize {
            return @as(*@This(), @ptrCast(@alignCast(context))).h;
        }
        fn build(context: *anyopaque, d: *ui.Document) anyerror!*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(context));
            const node = try d.createElement(.div);
            node.setFocusable(true);
            self.node = node;
            return node;
        }
        fn focusNode(context: *anyopaque) ?*ui.Node {
            return @as(*@This(), @ptrCast(@alignCast(context))).node;
        }
        fn isFocused(context: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(context))).focused;
        }
        fn interface(self: *@This()) editorBrowser.IOverlayWidget {
            return .{
                .context = self,
                .get_id = id,
                .get_position = position,
                .width = width,
                .height = height,
                .build = build,
                .focus_node = focusNode,
                .is_focused = isFocused,
            };
        }
    };

    var bottom = FlexWidget{ .pref = .bottom_right_corner, .w = 5, .h = 2, .focused = false };
    var center = FlexWidget{ .pref = .top_center, .w = 4, .h = 1, .focused = true };
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    try part.add(bottom.interface());
    try part.add(center.interface());
    try part.render(&doc, root, 20, 10);

    try testing.expectEqual(@as(usize, 2), part.entries.items.len);
    try testing.expectEqual(@as(usize, 15), part.entries.items[0].left);
    try testing.expectEqual(@as(usize, 8), part.entries.items[0].top);
    try testing.expectEqual(@as(usize, 8), part.entries.items[1].left);
    try testing.expectEqual(@as(usize, 0), part.entries.items[1].top);
    try testing.expectEqual(center.node.?, doc.activeElement());
}

test "overlay widgets honor explicit relative position coordinates" {
    const allocator = testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 10 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var widget = FakeWidget{};
    var api = widget.interface();
    api.get_position_coordinates = struct {
        fn coordinates(_: *anyopaque, _: usize, _: usize, _: usize, _: usize) ?editorBrowser.OverlayWidgetCoordinates {
            return .{ .left = 19, .top = 10 };
        }
    }.coordinates;
    var part = ViewOverlayWidgets.init(allocator);
    defer part.deinit();
    try part.add(api);
    try part.render(&doc, root, 20, 10);
    try testing.expectEqual(1, part.entries.items.len);
    const rect = part.entries.items[0];
    try testing.expectEqual(19, rect.left);
    try testing.expectEqual(10, rect.top);
    try testing.expect(rect.contains(19, 10));
}
