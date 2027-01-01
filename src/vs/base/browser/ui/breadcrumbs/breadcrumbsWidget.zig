// Port of `src/vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.ts`.
//
// The browser widget is a horizontally scrollable flex row of item elements,
// each ending in a chevron separator; it tracks focus/selection and delegates
// rendering to `BreadcrumbsItem.render`. The terminal widget keeps the same
// state machine (items, focused index, selected index, minimal reveal) and
// builds one DOM row of item containers (`drawDom`). Like upstream's item
// nodes, each container includes the item's trailing separator, so the
// separator belongs to that item for hover and click handling. The host
// mounts the row under the editor group's title node. The row delegates
// pointer events. Browser event targets resolve through the item containers;
// cell coordinates replace that lookup using the current scroll geometry,
// including between setItems and the next drawDom.
//
// Terminal adaptations:
// - Only the item declares the pointer. Its icon, label and separator
//   inherit it so F4 offers one target for the whole item.
// - The one-cell row cannot accommodate a separate horizontal scrollbar.
//   ScrollView clips/translates the row; wheel and focus reveal scroll it.
//   The 80% maximum item width from editortitlecontrol.css is measured in
//   whole cells; overflowing icon labels use the UI text ellipsis.
// - The separator is the cell glyph `>` instead of the codicon chevron.
// - Hover/focus colors and the underline come from `ui.Style`. An
//   item's icon is either one Nerd Font file glyph with its own colour (the
//   Explorer's table, supplied by the control) or pre-rendered symbol text.
//
// Item labels and icons are borrowed from the breadcrumbs control/model and
// must stay valid until the next `setItems` call.

const std = @import("std");
const ui = @import("ui");
const ScrollState = @import("../../../common/scrollable.zig").ScrollState;
const Emitter = @import("../../../common/event.zig").Emitter;

pub const ItemKind = enum { file, folder, symbol, placeholder };

pub const Icon = union(enum) {
    none,
    /// One Nerd Font file glyph painted with the Explorer's icon colour.
    glyph: struct {
        codepoint: u21,
        color: ui.Color,
    },
    /// Pre-rendered icon text (0-2 cells) painted with `Style.icon`.
    text: []const u8,

    fn width(self: Icon) usize {
        return switch (self) {
            .none => 0,
            .glyph => 1,
            .text => |text| textWidth(text),
        };
    }
};

pub const Item = struct {
    label: []const u8,
    kind: ItemKind = .file,
    icon: Icon = .none,
    /// Foreground for a pre-rendered `.text` icon. Null uses `Style.icon`
    /// (symbol colors come from their `symbolIcon.*` theme color).
    icon_color: ?ui.Color = null,
};

pub const Hit = struct {
    start: usize,
    end: usize,
    index: usize,
};

pub const Style = struct {
    background: ui.Style,
    item: ui.Style,
    focused: ui.Style,
    focused_selected: ui.Style,
    hovered: ui.Style,
    separator: ui.Style,
    /// Separator artwork centered in the three-cell separator slot.
    separator_text: []const u8 = " > ",
    icon: ui.Style,
};

pub const separator_width: usize = 3;

pub const BreadcrumbsWidget = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Item),
    on_did_select_item: Emitter(usize),
    on_did_focus_item: Emitter(usize),
    on_did_change_focus: Emitter(bool),
    /// Item containers built by the most recent `drawDom`, mirroring
    /// upstream's `_nodes`. `setItems` clears them because the DOM then
    /// trails the item list until the next draw.
    item_nodes: std.ArrayList(*ui.Node) = .empty,
    focused: ?usize = null,
    selected: ?usize = null,
    hovered: ?usize = null,
    scroll: ScrollState = ScrollState.init(true, 0, 0, 0, 1, 1, 0),
    viewport_x: usize = 0,
    pending_reveal: ?struct { index: usize, minimal: bool } = null,
    enabled: bool = true,

    pub fn init(allocator: std.mem.Allocator) BreadcrumbsWidget {
        return .{
            .allocator = allocator,
            .items = .empty,
            .on_did_select_item = Emitter(usize).init(allocator),
            .on_did_focus_item = Emitter(usize).init(allocator),
            .on_did_change_focus = Emitter(bool).init(allocator),
        };
    }

    pub fn deinit(self: *BreadcrumbsWidget) void {
        self.items.deinit(self.allocator);
        self.item_nodes.deinit(self.allocator);
        self.on_did_select_item.deinit();
        self.on_did_focus_item.deinit();
        self.on_did_change_focus.deinit();
    }

    pub fn selectItem(self: *BreadcrumbsWidget, index: usize) !void {
        if (index >= self.items.items.len) return;
        self.setFocused(index);
        self.selected = index;
        try self.on_did_select_item.fire(index);
    }

    pub fn emitFocus(self: *BreadcrumbsWidget, index: usize) !void {
        if (index >= self.items.items.len) return;
        self.setFocused(index);
        try self.on_did_focus_item.fire(index);
    }

    pub fn emitFocusChanged(self: *BreadcrumbsWidget, focused: bool) !void {
        try self.on_did_change_focus.fire(focused);
    }

    pub fn setItems(self: *BreadcrumbsWidget, items: []const Item) !void {
        self.items.clearRetainingCapacity();
        try self.items.appendSlice(self.allocator, items);
        self.item_nodes.clearRetainingCapacity();
        self.focused = null;
        self.selected = null;
        self.hovered = null;
        self.pending_reveal = null;
        if (self.viewportWidth() > 0) self.layout(self.viewportWidth());
    }

    pub fn itemCount(self: *const BreadcrumbsWidget) usize {
        return self.items.items.len;
    }

    pub fn setEnabled(self: *BreadcrumbsWidget, enabled: bool) void {
        self.enabled = enabled;
    }

    pub fn setFocused(self: *BreadcrumbsWidget, index: ?usize) void {
        if (index) |value| {
            if (value < self.items.items.len) {
                self.focused = value;
                self.revealItem(value, true);
            }
        } else {
            self.focused = null;
            self.pending_reveal = null;
        }
    }

    pub fn setSelection(self: *BreadcrumbsWidget, index: ?usize) void {
        if (index) |value| {
            if (value < self.items.items.len) self.selected = value;
        } else {
            self.selected = null;
        }
    }

    pub fn getFocused(self: *const BreadcrumbsWidget) ?usize {
        return self.focused;
    }

    pub fn getSelection(self: *const BreadcrumbsWidget) ?usize {
        return self.selected;
    }

    pub fn focusNext(self: *BreadcrumbsWidget) void {
        const next = if (self.focused) |current| current + 1 else 0;
        if (next < self.items.items.len) self.setFocused(next);
    }

    pub fn focusPrev(self: *BreadcrumbsWidget) void {
        const current = self.focused orelse return;
        if (current > 0) self.setFocused(current - 1);
    }

    /// Upstream reveal(item)/revealLast request a non-minimal reveal after
    /// measuring the row; focus requests a minimal reveal and cancels it.
    pub fn reveal(self: *BreadcrumbsWidget, index: usize) void {
        self.revealItem(index, false);
    }

    pub fn revealLast(self: *BreadcrumbsWidget) void {
        if (self.items.items.len > 0) self.reveal(self.items.items.len - 1);
    }

    fn revealItem(self: *BreadcrumbsWidget, index: usize, minimal: bool) void {
        self.pending_reveal = null;
        if (index >= self.items.items.len) return;
        if (!minimal or self.viewportWidth() == 0) {
            self.pending_reveal = .{ .index = index, .minimal = minimal };
        } else {
            self.revealNode(index, minimal);
        }
    }

    fn revealNode(self: *BreadcrumbsWidget, index: usize, minimal: bool) void {
        const start = if (index == 0) 0 else self.itemOffset(index);
        // _revealNode in upstream aligns the item's start, clamped by the
        // scroll dimensions, unless that start is already visible.
        if (!minimal or start < self.scrollLeft() or start >= self.scrollLeft() + self.viewportWidth()) {
            self.scroll = self.scroll.withScrollPosition(.{ .scrollLeft = @floatFromInt(start) });
        }
    }

    fn paddingLeft(width: usize) usize {
        return @min(1, width -| 3);
    }

    // editortitlecontrol.css limits each breadcrumb item to 80% of the
    // scrollable viewport. In the browser the separator belongs to the item;
    // reserve its cells here when measuring the label/icon portion.
    fn measuredItemWidth(item: Item, width: usize, has_separator: bool) usize {
        const maximum = (width * 80) / 100;
        const label_width = @max(1, maximum -| (if (has_separator) separator_width else 0));
        return @min(label_width, itemWidth(item));
    }

    fn itemWidthAt(self: *const BreadcrumbsWidget, index: usize) usize {
        return measuredItemWidth(self.items.items[index], self.viewportWidth(), index + 1 < self.items.items.len);
    }

    fn itemSpanWidthAt(self: *const BreadcrumbsWidget, index: usize) usize {
        return self.itemWidthAt(index) +
            if (index + 1 < self.items.items.len) separator_width else 0;
    }

    fn itemOffset(self: *const BreadcrumbsWidget, index: usize) usize {
        var col = paddingLeft(self.viewportWidth());
        for (0..index) |i| col += self.itemSpanWidthAt(i);
        return col;
    }

    fn layout(self: *BreadcrumbsWidget, width: usize) void {
        var extent = paddingLeft(width);
        for (self.items.items, 0..) |item, i| {
            const has_separator = i + 1 < self.items.items.len;
            extent += measuredItemWidth(item, width, has_separator);
            if (has_separator) extent += separator_width;
        }
        self.scroll = self.scroll.withScrollDimensions(.{
            .width = @floatFromInt(width),
            .scrollWidth = @floatFromInt(extent),
        }, false);
        if (self.pending_reveal) |pending| {
            self.pending_reveal = null;
            self.revealNode(pending.index, pending.minimal);
        }
    }

    /// DomScrollableElement uses scrollYToX for breadcrumbs.
    pub fn scrollBy(self: *BreadcrumbsWidget, delta_x: i32, delta_y: i32) bool {
        const before = self.scroll.scrollLeft;
        const delta: f64 = @floatFromInt(if (delta_x != 0) delta_x else delta_y);
        self.scroll = self.scroll.withScrollPosition(.{ .scrollLeft = before + delta });
        return self.scroll.scrollLeft != before;
    }

    fn viewportWidth(self: *const BreadcrumbsWidget) usize {
        return @intFromFloat(self.scroll.width);
    }

    pub fn scrollLeft(self: *const BreadcrumbsWidget) usize {
        return @intFromFloat(self.scroll.scrollLeft);
    }

    pub fn maxScrollLeft(self: *const BreadcrumbsWidget) usize {
        return @intFromFloat(@max(0, self.scroll.scrollWidth - self.scroll.width));
    }

    fn itemHit(self: *const BreadcrumbsWidget, index: usize) ?Hit {
        if (index >= self.items.items.len or self.viewportWidth() == 0) return null;
        const offset = self.itemOffset(index);
        return self.clippedHit(index, offset, offset + self.itemSpanWidthAt(index));
    }

    fn clippedHit(self: *const BreadcrumbsWidget, index: usize, item_start: usize, item_end: usize) ?Hit {
        const start = @max(item_start, self.scrollLeft());
        const end = @min(item_end, self.scrollLeft() + self.viewportWidth());
        if (start >= end) return null;
        return .{
            .start = self.viewport_x + start - self.scrollLeft(),
            .end = self.viewport_x + end - self.scrollLeft(),
            .index = index,
        };
    }

    pub fn hitAt(self: *const BreadcrumbsWidget, x: usize) ?usize {
        const width = self.viewportWidth();
        if (!self.enabled or x < self.viewport_x or x - self.viewport_x >= width) return null;
        const col = self.scrollLeft() + (x - self.viewport_x);
        var start = paddingLeft(width);
        for (0..self.items.items.len) |index| {
            if (col < start) return null;
            const end = start + self.itemSpanWidthAt(index);
            if (col < end) return index;
            start = end;
        }
        return null;
    }

    /// Upstream `BreadcrumbsWidget._onClick` walks from the event target up
    /// to one of `this._nodes` and takes that item's index. The same walk is
    /// used here while the node list matches the current items. Between
    /// setItems and the next drawDom there are no current item nodes, so the
    /// cell geometry resolves the press instead.
    pub fn itemIndexAtEvent(self: *const BreadcrumbsWidget, event: *const ui.MouseEvent) ?usize {
        if (!self.enabled) return null;
        var current = event.target;
        while (current) |node| : (current = node.parent) {
            for (self.item_nodes.items, 0..) |item_node, index| {
                if (item_node == node) return index;
            }
        }
        return self.hitAt(event.x);
    }

    /// Start column of an item's painted rectangle (including its trailing
    /// separator when it has one), used to anchor the breadcrumb picker below
    /// the focused item when it is opened from the keyboard.
    pub fn hitStart(self: *const BreadcrumbsWidget, index: usize) ?usize {
        return if (self.itemHit(index)) |hit| hit.start else null;
    }

    /// End column (exclusive) of an item's painted rectangle (including its
    /// trailing separator when it has one).
    pub fn hitEnd(self: *const BreadcrumbsWidget, index: usize) ?usize {
        return if (self.itemHit(index)) |hit| hit.end else null;
    }

    /// Paints the widget. `row_style` is the base row background/foreground;
    /// `focus`/`hover` styling is applied per item.
    /// Builds the breadcrumb row under `parent`, which the host positions at
    /// the row's left edge. `x` is the absolute viewport column of that edge;
    /// pointer hits and picker anchors share the same viewport coordinates.
    pub fn drawDom(
        self: *BreadcrumbsWidget,
        doc: *ui.Document,
        parent: *ui.Node,
        x: usize,
        width: usize,
        style: Style,
        focused_widget: bool,
    ) !void {
        self.item_nodes.clearRetainingCapacity();
        if (width == 0) {
            self.scroll = ScrollState.init(true, 0, 0, 0, 1, 1, 0);
            return;
        }
        self.viewport_x = x;
        self.layout(width);

        // A ScrollView supplies the shared clip and translated content box.
        // The workbench forwards wheel events to the widget's scroll state.
        var viewport: ui.ScrollView = undefined;
        try viewport.init(doc, parent, .{
            .width = width,
            .height = 1,
            .content_width = @intFromFloat(self.scroll.scrollWidth),
            .content_height = 1,
            .initial_scroll_left = self.scrollLeft(),
            .scrollbar = false,
            .horizontal_scrollbar = false,
            .handle_mouse_wheel = false,
            .background = style.background.background,
        });
        const root = viewport.contentNode();
        errdefer self.item_nodes.clearRetainingCapacity();
        var col = paddingLeft(width);
        for (self.items.items, 0..) |item, index| {
            const has_separator = index + 1 < self.items.items.len;
            const item_width = self.itemWidthAt(index);
            const item_node = try doc.createElement(.div);
            try item_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(col) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(item_width + (if (has_separator) separator_width else 0)) },
                .height = .{ .cells = 1 },
                .pointer = if (self.enabled) .pointer else .default,
            });
            _ = try root.appendChild(item_node);
            try self.item_nodes.append(self.allocator, item_node);

            var paint = style.item;
            if (focused_widget and self.focused == index and self.selected == index) {
                paint = style.focused_selected;
            } else if (focused_widget and self.focused == index) {
                paint = style.focused;
            } else if (!(focused_widget and self.selected == index) and self.hovered == index) {
                paint = style.hovered;
            }

            var icon_width: usize = 0;
            const icon_fits = item.icon.width() + 1 < item_width;
            switch (item.icon) {
                .none => {},
                .glyph => |icon| {
                    if (icon_fits) {
                        var buffer: [4]u8 = undefined;
                        const length = std.unicode.utf8Encode(icon.codepoint, &buffer) catch 0;
                        if (length > 0) {
                            var glyph_style = style.icon;
                            glyph_style.color = icon.color;
                            if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, buffer[0..length])) {
                                const holder = try doc.createElement(.span);
                                try holder.setStyle(.{
                                    .position = .absolute,
                                    .left = .{ .cells = 0 },
                                    .top = .{ .cells = 0 },
                                    .width = .{ .cells = 1 },
                                    .height = .{ .percent = 100 },
                                    .display = .flex,
                                    .align_items = .center,
                                    .justify_content = .center,
                                    .pointer_events = .none,
                                });
                                _ = try ui.Icon.appendSvg(holder, buffer[0..length], icon.color, 14);
                                _ = try item_node.appendChild(holder);
                            } else {
                                _ = try textSpan(doc, item_node, 0, buffer[0..length], glyph_style, null);
                            }
                            icon_width = 1;
                        }
                    }
                },
                .text => |text| {
                    if (text.len > 0 and icon_fits) {
                        var icon_style = style.icon;
                        if (item.icon_color) |color| icon_style.color = color;
                        if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, text)) {
                            const holder = try doc.createElement(.span);
                            try holder.setStyle(.{
                                .position = .absolute,
                                .left = .{ .cells = 0 },
                                .top = .{ .cells = 0 },
                                .width = .{ .cells = @floatFromInt(@max(textWidth(text), 1)) },
                                .height = .{ .percent = 100 },
                                .display = .flex,
                                .align_items = .center,
                                .justify_content = .center,
                                .pointer_events = .none,
                            });
                            _ = try ui.Icon.appendSvg(holder, text, icon_style.color, 14);
                            _ = try item_node.appendChild(holder);
                        } else {
                            _ = try textSpan(doc, item_node, 0, text, icon_style, null);
                        }
                        icon_width = textWidth(text);
                    }
                },
            }
            const label_start = icon_width + @as(usize, @intFromBool(icon_width > 0));

            const available = item_width -| label_start;
            if (available > 0) {
                const label = try textSpan(doc, item_node, label_start, item.label, paint, null);
                var label_style = label.style();
                label_style.width = .{ .cells = @floatFromInt(available) };
                label_style.text_overflow = .ellipsis;
                label_style.white_space = .pre;
                try label.setStyle(label_style);
            }
            if (has_separator) {
                const separator_text_width = textWidth(style.separator_text);
                const separator_x = item_width + (separator_width -| separator_text_width) / 2;
                // The separator is part of the item node, so it inherits the
                // item's focused/selected/hovered color in upstream CSS.
                var separator_paint = style.separator;
                separator_paint.color = paint.color;
                if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, "\u{eab6}")) {
                    const sep_holder = try doc.createElement(.span);
                    try sep_holder.setStyle(.{
                        .position = .absolute,
                        .left = .{ .cells = @floatFromInt(item_width) },
                        .top = .{ .cells = 0 },
                        .width = .{ .cells = @floatFromInt(separator_width) },
                        .height = .{ .percent = 100 },
                        .display = .flex,
                        .align_items = .center,
                        .justify_content = .center,
                        .pointer_events = .none,
                    });
                    _ = try ui.Icon.appendSvg(sep_holder, "\u{eab6}", separator_paint.color, 13);
                    _ = try item_node.appendChild(sep_holder);
                } else {
                    _ = try textSpan(doc, item_node, separator_x, style.separator_text, separator_paint, null);
                }
            }
            col += self.itemSpanWidthAt(index);
        }
    }
};

fn textSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    value: []const u8,
    paint: ui.Style,
    background: ?ui.Color,
) !*ui.Node {
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .nowrap,
        .overflow = .hidden,
        .background = background,
        .color = paint.color,
        .bold = paint.bold,
        .italic = paint.italic,
        .dim = paint.dim,
        .underline = paint.underline,
    });
    _ = try span.appendChild(try doc.createText(value));
    _ = try parent.appendChild(span);
    return span;
}
pub fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}

pub fn itemWidth(item: Item) usize {
    const width = item.icon.width();
    return width + @as(usize, if (width > 0) 1 else 0) + textWidth(item.label);
}

test "breadcrumbs widget: disabled hits, focus order and focused selection" {
    const allocator = std.testing.allocator;
    var widget = BreadcrumbsWidget.init(allocator);
    defer widget.deinit();
    const items = [_]Item{
        .{ .label = "a" },
        .{ .label = "b" },
    };
    try widget.setItems(&items);

    var surface = try ui.Window.init(allocator, .{ .cols = 20, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
    });
    doc.setRoot(root);
    const red = ui.Style{ .color = .{ .r = 10, .g = 0, .b = 0 } };
    const green = ui.Style{ .color = .{ .r = 0, .g = 10, .b = 0 } };
    const blue = ui.Style{ .color = .{ .r = 0, .g = 0, .b = 10 } };
    const cyan = ui.Style{ .color = .{ .r = 0, .g = 10, .b = 10 } };
    const style = Style{
        .background = .{},
        .item = red,
        .focused = green,
        .focused_selected = blue,
        .hovered = cyan,
        .separator = .{},
        .icon = .{},
    };

    widget.setFocused(0);
    widget.setSelection(0);
    widget.hovered = 1;
    try widget.drawDom(doc, root, 0, 20, style, true);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(blue.color.?), surface.grid().fg[surface.grid().index(1, 0)]);

    widget.setSelection(null);
    widget.hovered = 0;
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 20, style, true);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(green.color.?), surface.grid().fg[surface.grid().index(1, 0)]);

    try std.testing.expect(widget.hitAt(0) == null);
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(1));
    try std.testing.expectEqual(@as(?usize, 1), widget.hitStart(0));
    widget.setEnabled(false);
    try std.testing.expect(widget.hitAt(1) == null);

    // Overflow reveals the last real item and never synthesizes a crumb.
    widget.setEnabled(true);
    widget.setFocused(null);
    widget.hovered = null;
    widget.revealLast();
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 5, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 1), widget.scrollLeft());
    try std.testing.expectEqual(@as(u32, 'a'), surface.grid().cluster[surface.grid().index(0, 0)]);
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(0));
    try std.testing.expectEqual(@as(?usize, 1), widget.hitAt(4));
    try std.testing.expect(widget.scrollBy(-10, 0));
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 5, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 0), widget.scrollLeft());
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(1));
    // Like an upstream item node, the separator after an item belongs to it.
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(4));
    // Vertical wheel is mapped to the same horizontal axis.
    try std.testing.expect(widget.scrollBy(0, 10));
    try std.testing.expectEqual(@as(usize, 1), widget.scrollLeft());
}
