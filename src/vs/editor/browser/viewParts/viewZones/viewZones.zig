// Port of `src/vs/editor/browser/viewParts/viewZones/viewZones.ts`.
// Terminal adaptations: integer cells, document-owned nodes built from the
// zone delegate on entry/explicit layout, and a retained container translated
// on scroll. Model-to-view anchoring, hidden areas, whitespace transactions,
// view events, and content/margin zone ownership follow the upstream part.
const std = @import("std");
const ui = @import("ui");
const browser = @import("../../editorBrowser.zig");
const model = @import("../../../common/viewModel.zig");
const Position = @import("../../../common/core/position.zig").Position;
const ViewContext = @import("../../../common/viewModel/viewContext.zig").ViewContext;
const ViewPart = @import("../../view/viewPart.zig").ViewPart;
const rendering = @import("../../view/renderingContext.zig");
const events = @import("../../../common/viewEvents.zig");

pub const IViewZone = browser.IViewZone;
pub const IViewZoneChangeAccessor = browser.IViewZoneChangeAccessor;
const WhitespaceAccessor = model.IWhitespaceChangeAccessor;

pub const ViewZones = struct {
    allocator: std.mem.Allocator,
    view_context: ?*ViewContext = null,
    base: ViewPart = undefined,
    /// Insertion-ordered like the upstream string-keyed object: overlapping
    /// zone paint and `onDomNodeTop` notifications must follow creation order.
    zones: std.StringArrayHashMapUnmanaged(Zone) = .empty,
    retired_nodes: std.ArrayList(*ui.Node) = .empty,
    retired_generation: ui.Document.Generation = .{},
    render_error: ?anyerror = null,
    target: ?RenderTarget = null,

    pub const RenderTarget = struct {
        doc: *ui.Document,
        content: *ui.Node,
        margin: *ui.Node,
        gutter: usize,
        text_width: usize,
        host: ?*browser.RetainedViewPartHost,
    };

    const Props = struct {
        after_view_line: usize,
        height: usize,
        hidden: bool,
    };

    const Zone = struct {
        delegate: IViewZone,
        props: Props,
        visible: bool = false,
        top: f64 = 0,
        height: usize = 0,
        content: NodeState = .{},
        margin: NodeState = .{},
        dirty: bool = true,
    };

    const NodeState = struct {
        node: ?*ui.Node = null,
        top: f64 = 0,
        left: usize = 0,
        width: usize = 0,
        height: usize = 0,
        scroll_left: usize = 0,
        visible_start: usize = 0,
        visible_end: usize = 0,
    };

    pub fn init(allocator: std.mem.Allocator) ViewZones {
        return .{ .allocator = allocator };
    }

    pub fn attach(self: *ViewZones, context: *ViewContext) void {
        std.debug.assert(self.view_context == null);
        self.view_context = context;
        self.base.initWithHandlerContext(context, self, .{
            .onConfigurationChanged = onConfigurationChanged,
            .onLineMappingChanged = onLineMappingChanged,
            .onFlushed = onFlushed,
            .onLinesInserted = onLinesInserted,
            .onLinesDeleted = onLinesDeleted,
            .onScrollChanged = onScrollChanged,
            .onZonesChanged = onZonesChanged,
        }, prepareRender, render);
    }

    pub fn deinit(self: *ViewZones) void {
        self.prepareNodeReset();
        if (self.view_context) |context| {
            self.base.deinit();
            context.view_model.changeWhitespace(self, struct {
                fn removeAll(zones: *ViewZones, accessor: WhitespaceAccessor) anyerror!void {
                    for (zones.zones.keys()) |id| try accessor.remove(id);
                }
            }.removeAll) catch {};
        }
        self.zones.deinit(self.allocator);
        self.releaseRetiredNodes(null);
        self.retired_nodes.deinit(self.allocator);
    }

    fn computeProps(self: *ViewZones, zone: IViewZone) Props {
        const vm = self.view_context.?.view_model;
        if (zone.after_line_number == 0) return .{
            .after_view_line = 0,
            .height = zone.height_in_lines,
            .hidden = false,
        };
        const text_model = vm.get_model.?(vm.context);
        const line = @min(zone.after_line_number, text_model.getLineCount());
        const max_column = text_model.getLineMaxColumn(line);
        const after = text_model.validatePosition(Position.init(line, zone.after_column orelse max_column));
        const before = text_model.validatePosition(if (after.column == max_column)
            Position.init(after.lineNumber + 1, 1)
        else
            Position.init(after.lineNumber, after.column + 1));
        const converter = vm.coordinates_converter;
        const view_position = converter.convertModelPositionToViewPosition(converter.context, after, zone.after_column_affinity, true, false);
        const visible = zone.show_in_hidden_areas or converter.modelPositionIsVisible(converter.context, before);
        return .{
            .after_view_line = view_position.lineNumber,
            .height = if (visible) zone.height_in_lines else 0,
            .hidden = !visible,
        };
    }

    /// Port of `ViewZones.changeViewZones`: returns whether any zone was
    /// added, removed or laid out, and invalidates the change accessor once the
    /// callback returns (upstream replaces its methods with `invalidFunc`).
    pub fn changeViewZones(
        self: *ViewZones,
        context: anytype,
        comptime callback: fn (@TypeOf(context), IViewZoneChangeAccessor) anyerror!void,
    ) !bool {
        const view_context = self.view_context orelse return error.ViewZonePartNotAttached;
        const Transaction = struct {
            owner: *ViewZones,
            user_context: @TypeOf(context),
            zones_changed: bool = false,

            fn run(transaction: *@This(), whitespace: WhitespaceAccessor) anyerror!void {
                var accessor = TransactionAccessor{
                    .owner = transaction.owner,
                    .whitespace = whitespace,
                    .changed = &transaction.zones_changed,
                };
                try callback(transaction.user_context, accessor.interface());
                accessor.invalidated = true;
            }
        };
        var transaction = Transaction{ .owner = self, .user_context = context };
        _ = try view_context.view_model.changeWhitespace(&transaction, Transaction.run);
        return transaction.zones_changed;
    }

    const TransactionAccessor = struct {
        owner: *ViewZones,
        whitespace: WhitespaceAccessor,
        changed: *bool,
        invalidated: bool = false,

        fn interface(self: *TransactionAccessor) IViewZoneChangeAccessor {
            return .{ .context = self, .add_zone = add, .remove_zone = remove, .layout_zone = layout };
        }

        fn ensureValid(self: *const TransactionAccessor) !void {
            if (self.invalidated) return error.InvalidViewZoneChangeAccessor;
        }

        fn add(context: *anyopaque, delegate: IViewZone) anyerror![]const u8 {
            const self: *TransactionAccessor = @ptrCast(@alignCast(context));
            try self.ensureValid();
            const owner = self.owner;
            self.changed.* = true;
            try owner.zones.ensureUnusedCapacity(owner.allocator, 1);
            const props = owner.computeProps(delegate);
            const ordinal = delegate.ordinal orelse if (delegate.after_column) |col| @as(i32, @intCast(@min(col, std.math.maxInt(i32)))) else 10000;
            const id = try self.whitespace.insert(props.after_view_line, ordinal, @floatFromInt(props.height), @floatFromInt(delegate.min_width));
            owner.zones.putAssumeCapacity(id, .{ .delegate = delegate, .props = props });
            if (delegate.on_computed_height) |notify| notify(delegate.context, props.height);
            owner.base.handler.forceShouldRender();
            return id;
        }

        fn remove(context: *anyopaque, id: []const u8) anyerror!void {
            const self: *TransactionAccessor = @ptrCast(@alignCast(context));
            try self.ensureValid();
            const owner = self.owner;
            const zone = owner.zones.get(id) orelse return;
            self.changed.* = true;
            try owner.retired_nodes.ensureUnusedCapacity(owner.allocator, 2);
            try self.whitespace.remove(id);
            // Detach now and remove the old layout boxes on the next paint.
            if (zone.content.node) |node| {
                if (zone.delegate.on_before_node_removed) |notify| notify(zone.delegate.context);
                owner.retired_generation = node.ownerDocument().currentGeneration();
                owner.retired_nodes.appendAssumeCapacity(node.retain());
                node.remove();
            }
            if (zone.margin.node) |node| {
                owner.retired_generation = node.ownerDocument().currentGeneration();
                owner.retired_nodes.appendAssumeCapacity(node.retain());
                node.remove();
            }
            _ = owner.zones.orderedRemove(id);
            owner.base.handler.forceShouldRender();
        }

        fn layout(context: *anyopaque, id: []const u8, delegate: IViewZone) anyerror!void {
            const self: *TransactionAccessor = @ptrCast(@alignCast(context));
            try self.ensureValid();
            const owner = self.owner;
            const zone = owner.zones.getPtr(id) orelse return;
            self.changed.* = true;
            const props = owner.computeProps(delegate);
            try self.whitespace.changeOne(id, props.after_view_line, @floatFromInt(props.height));
            zone.delegate = delegate;
            zone.props = props;
            zone.dirty = true;
            if (delegate.on_computed_height) |notify| notify(delegate.context, props.height);
            owner.base.handler.forceShouldRender();
        }
    };

    pub fn shouldSuppressMouseDownOnViewZone(self: *const ViewZones, id: []const u8) bool {
        return if (self.zones.get(id)) |zone| zone.delegate.suppress_mouse_down else false;
    }

    fn recomputeWhitespacesProps(self: *ViewZones) !void {
        if (self.zones.count() == 0) return;
        const vm = self.view_context.?.view_model;
        const old = try vm.view_layout.getWhitespaces(self.allocator);
        defer self.allocator.free(old);
        const Transaction = struct {
            zones: *ViewZones,
            old: []const model.IEditorWhitespace,
            fn run(transaction: @This(), accessor: WhitespaceAccessor) anyerror!void {
                for (transaction.old) |whitespace| {
                    const zone = transaction.zones.zones.getPtr(whitespace.id) orelse continue;
                    const props = transaction.zones.computeProps(zone.delegate);
                    zone.props = props;
                    if (whitespace.afterLineNumber != props.after_view_line or whitespace.height != @as(f64, @floatFromInt(props.height))) {
                        try accessor.changeOne(whitespace.id, props.after_view_line, @floatFromInt(props.height));
                        if (zone.delegate.on_computed_height) |notify| notify(zone.delegate.context, props.height);
                    }
                }
            }
        };
        try vm.changeWhitespace(Transaction{ .zones = self, .old = old }, Transaction.run);
    }

    fn onLineMappingChanged(context: *anyopaque, _: *const events.ViewLineMappingChangedEvent) bool {
        const self: *ViewZones = @ptrCast(@alignCast(context));
        self.recomputeWhitespacesProps() catch |err| {
            self.render_error = err;
        };
        return true;
    }
    fn onConfigurationChanged(_: *anyopaque, _: *const events.ViewConfigurationChangedEvent) bool {
        return true;
    }
    fn onFlushed(_: *anyopaque, _: *const events.ViewFlushedEvent) bool {
        return true;
    }
    fn onLinesInserted(_: *anyopaque, _: *const events.ViewLinesInsertedEvent) bool {
        return true;
    }
    fn onLinesDeleted(_: *anyopaque, _: *const events.ViewLinesDeletedEvent) bool {
        return true;
    }
    fn onScrollChanged(_: *anyopaque, e: *const events.ViewScrollChangedEvent) bool {
        return e.scrollTopChanged or e.scrollWidthChanged or e.scrollLeftChanged;
    }
    fn onZonesChanged(_: *anyopaque, _: *const events.ViewZonesChangedEvent) bool {
        return true;
    }

    fn prepareRender(_: *ViewPart, _: *rendering.RenderingContext) void {}

    fn render(part: *ViewPart, ctx: *rendering.RestrictedRenderingContext) anyerror!void {
        const self: *ViewZones = @fieldParentPtr("base", part);
        for (self.zones.values()) |*zone| zone.visible = false;
        for (ctx.viewportData.whitespaceViewportData) |whitespace| {
            const zone = self.zones.getPtr(whitespace.id) orelse continue;
            if (zone.props.hidden or whitespace.height <= 0) continue;
            zone.visible = true;
            zone.top = ctx.getScrolledTopFromAbsoluteTop(whitespace.verticalOffset);
            zone.height = @intFromFloat(whitespace.height);
        }
        for (self.zones.values()) |*zone| {
            if (zone.delegate.on_dom_node_top) |notify| notify(zone.delegate.context, if (zone.visible) zone.top else ctx.getScrolledTopFromAbsoluteTop(-1000000));
        }
        if (self.target) |target| {
            try self.renderDocument(target.doc, target.content, target.margin, target.gutter, target.text_width, @intFromFloat(ctx.scrollLeft), target.host);
        }
    }

    pub fn getViewZone(self: *const ViewZones, id: []const u8) ?IViewZone {
        const zone = self.zones.get(id) orelse return null;
        return zone.delegate;
    }

    /// Content has changed without changing the model anchor or whitespace.
    pub fn invalidateZoneContent(self: *ViewZones, id: []const u8) void {
        if (self.zones.getPtr(id)) |zone| {
            zone.dirty = true;
            self.base.handler.forceShouldRender();
        }
    }

    /// Release any mounted child surfaces before the containing DOM is
    /// cleared. The normal zone delegates own no native resources.
    pub fn prepareNodeReset(self: *ViewZones) void {
        for (self.zones.values()) |*zone| {
            if (zone.content.node != null) if (zone.delegate.on_before_node_removed) |notify| notify(zone.delegate.context);
        }
    }

    pub fn resetNodes(self: *ViewZones) void {
        if (self.view_context != null) self.base.handler.forceShouldRender();
        for (self.zones.values()) |*zone| {
            zone.content = .{};
            zone.margin = .{};
            zone.dirty = true;
        }
        self.releaseRetiredNodes(null);
    }

    pub fn releaseRetiredNodes(self: *ViewZones, host: ?*browser.RetainedViewPartHost) void {
        defer self.retired_nodes.clearRetainingCapacity();
        if (self.retired_nodes.items.len == 0 or !self.retired_generation.isCurrent()) return;
        for (self.retired_nodes.items) |node| {
            if (host) |retained| retained.removeSubtree(node);
            node.release();
        }
    }

    fn renderDocument(self: *ViewZones, doc: *ui.Document, content_root: *ui.Node, margin_root: *ui.Node, gutter: usize, text_width: usize, scroll_left: usize, host: ?*browser.RetainedViewPartHost) !void {
        if (self.render_error) |err| {
            self.render_error = null;
            return err;
        }
        self.releaseRetiredNodes(host);
        const viewport_height: usize = if (self.view_context) |context| @intCast(@max(0, context.view_layout.getCurrentViewport().height)) else 0;
        for (self.zones.values()) |*zone| {
            const left = if (zone.delegate.full_editor_width) 0 else gutter;
            const width = text_width + if (zone.delegate.full_editor_width) gutter else 0;
            try renderNode(doc, host, content_root, &zone.content, zone, zone.delegate.build, zone.delegate.update, zone.delegate.on_before_node_removed, left, width, scroll_left, viewport_height);
            try renderNode(doc, host, margin_root, &zone.margin, zone, zone.delegate.build_margin, zone.delegate.update_margin, null, 0, gutter, 0, viewport_height);
            zone.dirty = false;
        }
    }

    fn removeNode(node: *ui.Node, host: ?*browser.RetainedViewPartHost) void {
        if (host) |retained| retained.removeSubtree(node);
        node.remove();
    }

    fn renderNode(doc: *ui.Document, host: ?*browser.RetainedViewPartHost, root: *ui.Node, state: *NodeState, zone: *Zone, builder: ?IViewZone.Build, updater: ?IViewZone.Update, before_remove: ?*const fn (?*anyopaque) void, left: usize, width: usize, scroll_left: usize, viewport_height: usize) !void {
        if (!zone.visible or builder == null or width == 0) {
            if (state.node) |node| {
                if (before_remove) |notify| notify(zone.delegate.context);
                removeNode(node, host);
            }
            state.* = .{};
            return;
        }
        const visible_start: usize = if (zone.delegate.clip_to_viewport) @intFromFloat(@max(0, -zone.top)) else 0;
        const visible_end: usize = if (zone.delegate.clip_to_viewport)
            @min(zone.height, @as(usize, @intFromFloat(@max(0, @as(f64, @floatFromInt(viewport_height)) - zone.top))))
        else
            zone.height;
        const height = visible_end -| visible_start;
        const top = zone.top + @as(f64, @floatFromInt(visible_start));
        if (height == 0) {
            if (state.node) |node| {
                if (before_remove) |notify| notify(zone.delegate.context);
                removeNode(node, host);
            }
            state.* = .{};
            return;
        }
        const rebuild = zone.dirty or state.left != left or state.width != width or state.height != height or state.scroll_left != scroll_left or state.visible_start != visible_start or state.visible_end != visible_end;
        const info: IViewZone.RenderInfo = .{ .width = width, .height = zone.height, .scroll_left = scroll_left, .viewport_top = zone.top, .left = left, .visible_start_row = visible_start, .visible_end_row = visible_end };
        if (rebuild and updater != null and state.node != null) {
            const node = state.node.?;
            var style = node.style();
            style.left = .{ .cells = @floatFromInt(left) };
            style.top = .{ .cells = @floatCast(top) };
            style.width = .{ .cells = @floatFromInt(width) };
            style.height = .{ .cells = @floatFromInt(height) };
            try node.setStyle(style);
            try updater.?(zone.delegate.context, node.firstChild().?, info);
            if (host) |retained| try retained.rebuildSubtree(node);
            state.* = .{ .node = node, .top = top, .left = left, .width = width, .height = height, .scroll_left = scroll_left, .visible_start = visible_start, .visible_end = visible_end };
            return;
        }
        if (rebuild) {
            if (state.node) |node| {
                if (before_remove) |notify| notify(zone.delegate.context);
                removeNode(node, host);
            }
            state.* = .{};
        }
        if (state.node) |node| {
            if (state.top != top) {
                var style = node.style();
                style.top = .{ .cells = @floatCast(top) };
                try node.setStyle(style);
                if (host) |retained| retained.translateSubtree(node, top - state.top);
                state.top = top;
            }
            return;
        }
        const node = try doc.createElement(.div);
        errdefer node.remove();
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = @floatCast(top) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        const content = try builder.?(zone.delegate.context, doc, info);
        _ = try node.appendChild(content);
        _ = try root.appendChild(node);
        if (host) |retained| try retained.addSubtree(node);
        state.* = .{ .node = node, .top = top, .left = left, .width = width, .height = height, .scroll_left = scroll_left, .visible_start = visible_start, .visible_end = visible_end };
    }
};
