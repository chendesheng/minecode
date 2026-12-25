// Port of `src/vs/editor/browser/viewParts/contentWidgets/contentWidgets.ts`.
//
// Terminal adaptation: upstream positions each widget next to the view
// position in pixels and clamps the DOM box to the editor. The terminal maps
// the anchor to a cell column and visible row, then applies the same ordered
// preference list, two-pass above/below fit negotiation, secondary-anchor
// reduction and off-viewport focus preservation. The widget registry, anchor
// affinity, retained containers and hit-test rectangles stay view-part
// behavior. `allowEditorOverflow` renders into the host-provided overflowing
// root instead of clamping to the text area. The retained box tree must
// drop the container before DOM removal, including between render passes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const editorBrowser = @import("../../editorBrowser.zig");
const events = @import("../../../common/viewEvents.zig");
const ViewContext = @import("../../../common/viewModel/viewContext.zig").ViewContext;
const ViewPart = @import("../../view/viewPart.zig").ViewPart;
const rendering = @import("../../view/renderingContext.zig");
const IContentWidget = editorBrowser.IContentWidget;
const ContentWidgetPositionPreference = editorBrowser.ContentWidgetPositionPreference;
const IViewModel = @import("../../../common/viewModel.zig").IViewModel;
const ViewLines = @import("../viewLines/viewLines.zig").ViewLines;
const Position = @import("../../../common/core/position.zig").Position;
const PositionAffinity = @import("../../../common/model.zig").PositionAffinity;

/// A placed content widget, used by the host for hit testing.
pub const ContentWidgetEntry = struct {
    widget: IContentWidget,
    container: *ui.Node,
    child: ?*ui.Node = null,
    left: usize = 0,
    top: usize = 0,
    width: usize = 0,
    height: usize = 0,
    visible: bool = false,
    /// The container was already attached to the host root and can be updated
    /// in place instead of being added to the retained box tree.
    reused: bool = false,

    pub fn contains(self: ContentWidgetEntry, x: usize, y: usize) bool {
        if (!self.visible) return false;
        return x >= self.left and x < self.left + self.width and
            y >= self.top and y < self.top + self.height;
    }
};

const Placement = struct {
    left: usize,
    top: usize,
    width: usize,
    height: usize,
};

// As in contentWidgets.ts, geometry is read for every widget before
// any widget is rendered or receives its afterRender notification.
const Widget = struct {
    actual: IContentWidget,
    render_data: ?Placement = null,
};

/// Port of `ViewContentWidgets` (terminal paint boundary).
pub const ViewContentWidgets = struct {
    base: ViewPart = undefined,
    lines: ?*ViewLines = null,
    target: ?RenderTarget = null,
    allocator: Allocator,
    widgets: std.ArrayList(Widget),
    /// Retained containers in insertion (registration) order.
    entries: std.ArrayList(ContentWidgetEntry),
    next_entries: std.ArrayList(ContentWidgetEntry),
    doc: ?*ui.Document = null,
    window: ?*ui.Window = null,

    pub const RenderTarget = struct {
        doc: *ui.Document,
        window: *ui.Window,
        root: *ui.Node,
        overflow: ?*ui.Node,
        allow_overflow: bool,
        cols: usize,
        text_right: usize,
        gutter: usize,
        host: ?*editorBrowser.RetainedViewPartHost,
    };

    pub fn attach(self: *ViewContentWidgets, context: *ViewContext, lines: *ViewLines) void {
        self.lines = lines;
        self.base.init(context, .{
            .onConfigurationChanged = changed(events.ViewConfigurationChangedEvent),
            .onDecorationsChanged = changed(events.ViewDecorationsChangedEvent),
            .onFlushed = changed(events.ViewFlushedEvent),
            .onLineMappingChanged = changed(events.ViewLineMappingChangedEvent),
            .onLinesChanged = changed(events.ViewLinesChangedEvent),
            .onLinesDeleted = changed(events.ViewLinesDeletedEvent),
            .onLinesInserted = changed(events.ViewLinesInsertedEvent),
            .onScrollChanged = changed(events.ViewScrollChangedEvent),
            .onZonesChanged = changed(events.ViewZonesChangedEvent),
        }, preparePart, renderPart);
    }

    // Anchors are translated from their model positions during prepareRender.
    fn changed(comptime E: type) *const fn (*anyopaque, *const E) bool {
        return struct {
            fn handle(_: *anyopaque, _: *const E) bool {
                return true;
            }
        }.handle;
    }

    pub fn forceShouldRender(self: *ViewContentWidgets) void {
        if (self.lines != null) self.base.handler.forceShouldRender();
    }

    fn preparePart(part: *ViewPart, ctx: *rendering.RenderingContext) void {
        const self: *ViewContentWidgets = @fieldParentPtr("base", part);
        const target = self.target orelse return;
        self.prepareRender(part.context.view_model, self.lines.?, target.cols, target.text_right, @intFromFloat(ctx.restricted.viewportHeight), target.gutter, @intFromFloat(ctx.restricted.scrollLeft), target.allow_overflow);
    }

    fn renderPart(part: *ViewPart, _: *rendering.RestrictedRenderingContext) anyerror!void {
        const self: *ViewContentWidgets = @fieldParentPtr("base", part);
        const target = self.target orelse return;
        try self.render(target.doc, target.window, target.root, target.overflow, target.allow_overflow, target.text_right);
        if (target.host) |retained| {
            for (self.entries.items) |entry| {
                if (entry.reused) {
                    try retained.rebuildSubtree(entry.container);
                } else {
                    try retained.addSubtree(entry.container);
                }
            }
        }
    }

    pub fn init(allocator: Allocator) ViewContentWidgets {
        return .{
            .allocator = allocator,
            .widgets = .empty,
            .entries = .empty,
            .next_entries = .empty,
        };
    }

    pub fn deinit(self: *ViewContentWidgets) void {
        if (self.lines != null) self.base.deinit();
        self.lines = null;
        self.prepareNodeReset();
        self.widgets.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.next_entries.deinit(self.allocator);
    }

    /// The host will discard the document subtree. Keep registrations so
    /// visible widgets build into the replacement document on the next render.
    pub fn prepareNodeReset(self: *ViewContentWidgets) void {
        self.forceShouldRender();
        for (self.entries.items) |entry| {
            if (entry.widget.on_before_node_removed) |notify| notify(entry.widget.context);
        }
        self.entries.clearRetainingCapacity();
        self.next_entries.clearRetainingCapacity();
        self.doc = null;
        self.window = null;
    }

    pub fn add(self: *ViewContentWidgets, widget: IContentWidget) !void {
        try self.widgets.append(self.allocator, .{ .actual = widget });
        self.forceShouldRender();
    }

    /// Terminal widget positions can depend on the measured viewport.
    /// Resolve the registered ID now and read cell coordinates in the part pass.
    pub fn setWidgetPosition(self: *ViewContentWidgets, id: []const u8) bool {
        for (self.widgets.items) |registered| {
            const widget = registered.actual;
            if (!std.mem.eql(u8, widget.get_id(widget.context), id)) continue;
            self.forceShouldRender();
            return true;
        }
        return false;
    }

    pub fn remove(self: *ViewContentWidgets, id: []const u8) bool {
        for (self.widgets.items, 0..) |registered, index| {
            const widget = registered.actual;
            if (!std.mem.eql(u8, widget.get_id(widget.context), id)) continue;
            _ = self.widgets.orderedRemove(index);
            self.forceShouldRender();
            for (self.entries.items, 0..) |entry, entry_index| {
                if (entry.widget.context != widget.context) continue;
                _ = self.entries.orderedRemove(entry_index);
                self.removeEntry(entry);
                break;
            }
            return true;
        }
        return false;
    }

    pub fn hasFocusedWidget(self: *const ViewContentWidgets) bool {
        for (self.widgets.items) |widget| {
            if (widget.actual.is_focused(widget.actual.context)) return true;
        }
        return false;
    }

    pub fn prepareRender(
        self: *ViewContentWidgets,
        view_model: IViewModel,
        view_lines: *ViewLines,
        cols: usize,
        text_right: usize,
        text_height: usize,
        gutter: usize,
        scroll_left: usize,
        allow_overflow: bool,
    ) void {
        for (self.widgets.items) |*registered| {
            const widget = registered.actual;
            registered.render_data = null;
            if (text_right == 0) continue;
            const position = widget.get_position(widget.context) orelse continue;
            registered.render_data = place(widget, position, view_model, view_lines, cols, text_right, text_height, gutter, scroll_left, allow_overflow);
        }
    }

    pub fn render(
        self: *ViewContentWidgets,
        doc: *ui.Document,
        window: *ui.Window,
        root: *ui.Node,
        overflowing_root: ?*ui.Node,
        allow_overflow: bool,
        text_right: usize,
    ) !void {
        self.doc = doc;
        self.window = window;
        self.next_entries.clearRetainingCapacity();
        if (text_right == 0) {
            self.removeAllEntries();
            return;
        }
        const used = try self.allocator.alloc(bool, self.entries.items.len);
        defer self.allocator.free(used);
        @memset(used, false);

        for (self.widgets.items) |registered| {
            const widget = registered.actual;
            const old_index = self.findEntry(widget.context);
            const placement = registered.render_data orelse {
                self.paintHidden(widget, old_index, used);
                continue;
            };
            const target_root = if (widget.allow_editor_overflow and allow_overflow)
                (overflowing_root orelse root)
            else
                root;
            const entry = try self.placeEntry(widget, placement, target_root, old_index, used);
            try self.next_entries.append(self.allocator, entry);
            if (widget.after_render) |after| after(widget.context, ui.Rect.fromFloats(
                @floatFromInt(entry.left),
                @floatFromInt(entry.top),
                @floatFromInt(entry.width),
                @floatFromInt(entry.height),
            ));
            if (widget.is_focused(widget.context)) {
                if (widget.focus_node(widget.context)) |node| _ = doc.focus(node);
            }
        }

        for (self.entries.items, 0..) |entry, index| {
            if (used[index]) continue;
            self.removeEntry(entry);
        }
        std.mem.swap(std.ArrayList(ContentWidgetEntry), &self.entries, &self.next_entries);
    }

    fn findEntry(self: *const ViewContentWidgets, context: *anyopaque) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (entry.widget.context == context) return index;
        }
        return null;
    }

    /// Off-viewport rendering: hidden widgets keep their mounted container so
    /// focus survives; a focused widget moves off-screen like upstream's
    /// `top: -1000`, otherwise it is display:none.
    fn paintHidden(self: *ViewContentWidgets, widget: IContentWidget, old_index: ?usize, used: []bool) void {
        if (widget.after_render) |after| after(widget.context, null);
        const index = old_index orelse return;
        used[index] = true;
        const entry = &self.entries.items[index];
        entry.visible = false;
        entry.reused = true;
        entry.container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = if (widget.is_focused(widget.context)) -1000 else 0 },
            .width = .{ .cells = 0 },
            .height = .{ .cells = 0 },
            .display = if (widget.use_display_none or !widget.is_focused(widget.context)) .none else .block,
        }) catch {};
        self.next_entries.append(self.allocator, entry.*) catch {};
    }

    fn placeEntry(
        self: *ViewContentWidgets,
        widget: IContentWidget,
        placement: Placement,
        root: *ui.Node,
        old_index: ?usize,
        used: []bool,
    ) !ContentWidgetEntry {
        var entry = if (old_index) |index| blk: {
            used[index] = true;
            var old = self.entries.items[index];
            old.reused = true;
            break :blk old;
        } else ContentWidgetEntry{
            .widget = widget,
            .container = try self.doc.?.createElement(.div),
        };
        entry.widget = widget;
        entry.left = placement.left;
        entry.top = placement.top;
        entry.width = placement.width;
        entry.height = placement.height;
        entry.visible = true;
        try entry.container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(placement.left) },
            .top = .{ .cells = @floatFromInt(placement.top) },
            .width = .{ .cells = @floatFromInt(placement.width) },
            .height = .{ .cells = @floatFromInt(placement.height) },
            .overflow = .hidden,
            .display = .block,
            .pointer = if (widget.suppress_mouse_down) .default else .text,
        });
        _ = try root.appendChild(entry.container);
        if (widget.update) |update| {
            if (entry.child) |child| {
                if (try update(widget.context, self.doc.?, child)) entry.child = child;
            } else {
                entry.child = try widget.build(widget.context, self.doc.?);
                _ = try entry.container.appendChild(entry.child.?);
            }
        } else {
            // Widgets that cannot update retain the container but replace the
            // subtree when it is rebuilt; node-local listeners stay inside the
            // widget's own retained state.
            if (entry.child) |child| child.remove();
            entry.child = try widget.build(widget.context, self.doc.?);
            _ = try entry.container.appendChild(entry.child.?);
        }
        return entry;
    }

    fn removeEntry(self: *ViewContentWidgets, entry: ContentWidgetEntry) void {
        if (entry.widget.on_before_node_removed) |notify| notify(entry.widget.context);
        if (self.window) |window| window.removeLayoutSubtree(entry.container);
        entry.container.remove();
    }

    fn removeAllEntries(self: *ViewContentWidgets) void {
        for (self.entries.items) |entry| self.removeEntry(entry);
        self.entries.clearRetainingCapacity();
    }

    const Anchors = struct {
        row: usize,
        left: isize,
        secondary_left: ?isize = null,
    };

    fn anchorCoordinates(
        position: editorBrowser.IContentWidgetPosition,
        view_model: IViewModel,
        view_lines: *ViewLines,
        gutter: usize,
        scroll_left: usize,
        include_secondary: bool,
    ) ?Anchors {
        const converter = view_model.coordinates_converter;
        const primary_view = converter.convertModelPositionToViewPosition(converter.context, position.position, position.position_affinity, false, false);
        const primary = view_lines.visibleRangeForPosition(primary_view) orelse return null;
        if (primary_view.lineNumber == 0 or primary_view.lineNumber > view_model.lineCount()) return null;
        const layout = view_model.view_layout;
        const viewport = layout.getCurrentViewport();
        const y = layout.getVerticalOffsetForLineNumber(primary_view.lineNumber, false) - @as(f64, @floatFromInt(viewport.top));
        if (y < 0 or y >= @as(f64, @floatFromInt(viewport.height))) return null;
        const row: usize = @intFromFloat(y);
        const primary_left = anchorLeft(primary_view.column, position.position_affinity, primary.left);
        var result = Anchors{
            .row = row,
            .left = @as(isize, @intCast(gutter)) + @as(isize, @intCast(primary_left)) - @as(isize, @intCast(scroll_left)),
        };
        if (include_secondary) {
            if (position.secondary_position) |secondary_position| {
                const secondary_view = converter.convertModelPositionToViewPosition(converter.context, secondary_position, position.position_affinity, false, false);
                if (secondary_view.lineNumber == primary_view.lineNumber) {
                    if (view_lines.visibleRangeForPosition(secondary_view)) |secondary| {
                        const secondary_left = anchorLeft(secondary_view.column, position.position_affinity, secondary.left);
                        result.secondary_left = @as(isize, @intCast(gutter)) + @as(isize, @intCast(secondary_left)) - @as(isize, @intCast(scroll_left));
                    }
                }
            }
        }
        return result;
    }

    fn anchorLeft(column: usize, affinity: PositionAffinity, left: i32) usize {
        if (column == 1 and affinity == .LeftOfInjectedText) return 0;
        return @intCast(@max(left, 0));
    }

    fn reduceLeft(anchors: Anchors, width: usize) isize {
        const secondary = anchors.secondary_left orelse return anchors.left;
        const fullwidth: isize = 2;
        const width_i: isize = @intCast(width);
        const left = if (secondary < anchors.left)
            @max(secondary, anchors.left - width_i + fullwidth)
        else
            @min(secondary, anchors.left + width_i - fullwidth);
        return left;
    }

    fn place(
        widget: IContentWidget,
        position: editorBrowser.IContentWidgetPosition,
        view_model: IViewModel,
        view_lines: *ViewLines,
        cols: usize,
        text_right: usize,
        text_height: usize,
        gutter: usize,
        scroll_left: usize,
        allow_overflow: bool,
    ) ?Placement {
        if (position.preference.len == 0) return null;
        const anchors = anchorCoordinates(position, view_model, view_lines, gutter, scroll_left, true) orelse return null;
        const width = @min(widget.width(widget.context, cols), cols);
        const height = @min(widget.height(widget.context), text_height);
        if (width == 0 or height == 0) return null;
        const anchor_left = reduceLeft(anchors, width);
        const below_top = anchors.row + 1;
        const fits_below = below_top + height <= text_height;
        const fits_above = anchors.row >= height;
        const above_top = anchors.row -| height;

        var selected: ?Placement = null;
        var pass: usize = 0;
        while (pass < 2 and selected == null) : (pass += 1) {
            for (position.preference) |preference| {
                switch (preference) {
                    .exact => {
                        const overflow = widget.allow_editor_overflow and allow_overflow;
                        const left = exactLeft(anchor_left, gutter, text_right, cols, overflow) orelse return null;
                        const available = if (overflow) cols -| left else text_right -| left;
                        if (available == 0) return null;
                        selected = .{
                            .left = left,
                            .top = anchors.row,
                            .width = @min(width, available),
                            .height = height,
                        };
                        break;
                    },
                    .above => if (pass == 1 or fits_above) {
                        selected = .{
                            .left = clampLeft(anchor_left, width, gutter, text_right, cols, widget.allow_editor_overflow and allow_overflow),
                            .top = above_top,
                            .width = width,
                            .height = height,
                        };
                        break;
                    },
                    .below => if (pass == 1 or fits_below) {
                        selected = .{
                            .left = clampLeft(anchor_left, width, gutter, text_right, cols, widget.allow_editor_overflow and allow_overflow),
                            .top = below_top,
                            .width = width,
                            .height = height,
                        };
                        break;
                    },
                }
            }
        }
        var placement = selected orelse return null;
        if (placement.top + placement.height > text_height) placement.top = text_height -| placement.height;
        return placement;
    }

    /// Exact widgets stay anchored at the caret; only the box extent is
    /// clamped, so a wide widget never moves its anchor to the gutter.
    fn exactLeft(left: isize, gutter: usize, text_right: usize, cols: usize, overflow: bool) ?usize {
        const min_left: isize = if (overflow) 0 else @intCast(gutter);
        const max_left: isize = if (overflow)
            @as(isize, @intCast(cols)) - 1
        else
            @as(isize, @intCast(text_right)) - 1;
        if (max_left < min_left) return null;
        return @intCast(std.math.clamp(left, min_left, max_left));
    }

    fn clampLeft(left: isize, width: usize, gutter: usize, text_right: usize, cols: usize, overflow: bool) usize {
        const width_i: isize = @intCast(width);
        const limit: isize = if (overflow)
            @as(isize, @intCast(cols)) - width_i
        else
            @as(isize, @intCast(text_right)) - width_i;
        const min_left: isize = if (overflow) 0 else @intCast(gutter);
        if (limit <= min_left) return @intCast(@max(min_left, 0));
        return @intCast(std.math.clamp(left, min_left, limit));
    }
};
