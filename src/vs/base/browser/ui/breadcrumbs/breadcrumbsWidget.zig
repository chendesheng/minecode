// Port of `src/vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.ts`.
//
// The browser widget is a horizontally scrollable flex row of item elements,
// each ending in a chevron separator; it tracks focus/selection and delegates
// rendering to `BreadcrumbsItem.render`. The terminal widget keeps the same
// state machine (items, focused index, selected index, minimal reveal) and
// builds one DOM row of item/separator spans (`drawDom`). The host mounts the
// row under the editor group's title node.
//
// Terminal adaptations, documented in `docs/terminal-ui.md`:
// - The one-cell row cannot accommodate a separate horizontal scrollbar.
//   ScrollView clips/translates the row; wheel and focus reveal scroll it.
//   The 80% maximum item width from editortitlecontrol.css is measured in
//   whole cells; overflowing icon labels use the UI text ellipsis.
// - The separator is the cell glyph `>` instead of the codicon chevron.
// - Hover/focus colors and the underline come from direct `PaintStyle`s. An
//   item's icon is either one Nerd Font file glyph with its own colour (the
//   Explorer's table, supplied by the control) or pre-rendered symbol text.
//
// Item labels and icons are borrowed from the breadcrumbs control/model and
// must stay valid until the next `setItems` call.

const std = @import("std");
const ui = @import("ui");
const Emitter = @import("../../../common/event.zig").Emitter;

const PaintStyle = ui.cell.PaintStyle;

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
};

pub const Hit = struct {
    start: usize,
    end: usize,
    index: usize,
};

pub const Style = struct {
    background: PaintStyle,
    item: PaintStyle,
    focused: PaintStyle,
    focused_selected: PaintStyle,
    hovered: PaintStyle,
    separator: PaintStyle,
    /// Separator artwork centered in the three-cell separator slot.
    separator_text: []const u8 = " > ",
    icon: PaintStyle,
};

pub const separator_width: usize = 3;

pub const BreadcrumbsWidget = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Item),
    hits: std.array_list.Managed(Hit),
    on_did_select_item: Emitter(usize),
    on_did_focus_item: Emitter(usize),
    on_did_change_focus: Emitter(bool),
    focused: ?usize = null,
    selected: ?usize = null,
    hovered: ?usize = null,
    scroll: ui.ScrollWindow = .{},
    viewport_x: usize = 0,
    pending_reveal: ?struct { index: usize, minimal: bool } = null,
    enabled: bool = true,

    pub fn init(allocator: std.mem.Allocator) BreadcrumbsWidget {
        return .{
            .allocator = allocator,
            .items = .empty,
            .hits = std.array_list.Managed(Hit).init(allocator),
            .on_did_select_item = Emitter(usize).init(allocator),
            .on_did_focus_item = Emitter(usize).init(allocator),
            .on_did_change_focus = Emitter(bool).init(allocator),
        };
    }

    pub fn deinit(self: *BreadcrumbsWidget) void {
        self.items.deinit(self.allocator);
        self.hits.deinit();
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
        self.hits.clearRetainingCapacity();
        self.focused = null;
        self.selected = null;
        self.hovered = null;
        self.pending_reveal = null;
        if (self.scroll.viewport > 0) self.layout(self.scroll.viewport);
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
        if (!minimal or self.scroll.viewport == 0) {
            self.pending_reveal = .{ .index = index, .minimal = minimal };
        } else {
            self.revealNode(index, minimal);
        }
    }

    fn revealNode(self: *BreadcrumbsWidget, index: usize, minimal: bool) void {
        const start = if (index == 0) 0 else self.itemOffset(index);
        // _revealNode in upstream aligns the item's start, clamped by the
        // scroll dimensions, unless that start is already visible.
        if (!minimal or start < self.scroll.visibleStart() or start >= self.scroll.visibleEnd()) {
            _ = self.scroll.scrollTo(start);
        }
    }

    fn paddingLeft(width: usize) usize {
        return @min(2, width -| 3);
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
        return measuredItemWidth(self.items.items[index], self.scroll.viewport, index + 1 < self.items.items.len);
    }

    fn itemOffset(self: *const BreadcrumbsWidget, index: usize) usize {
        var col = paddingLeft(self.scroll.viewport);
        for (0..index) |i| col += self.itemWidthAt(i) + separator_width;
        return col;
    }

    fn layout(self: *BreadcrumbsWidget, width: usize) void {
        var extent = paddingLeft(width);
        for (self.items.items, 0..) |item, i| {
            if (i > 0) extent += separator_width;
            extent += measuredItemWidth(item, width, i + 1 < self.items.items.len);
        }
        self.scroll.setExtents(width, extent);
        if (self.pending_reveal) |pending| {
            self.pending_reveal = null;
            self.revealNode(pending.index, pending.minimal);
        }
    }

    /// DomScrollableElement uses scrollYToX for breadcrumbs.
    pub fn scrollBy(self: *BreadcrumbsWidget, delta_x: i32, delta_y: i32) bool {
        return self.scroll.scrollBy(if (delta_x != 0) delta_x else delta_y);
    }

    fn itemHit(self: *const BreadcrumbsWidget, index: usize) ?Hit {
        if (index >= self.items.items.len or self.scroll.viewport == 0) return null;
        const offset = self.itemOffset(index);
        return self.clippedHit(index, offset, offset + self.itemWidthAt(index));
    }

    fn clippedHit(self: *const BreadcrumbsWidget, index: usize, item_start: usize, item_end: usize) ?Hit {
        const start = @max(item_start, self.scroll.visibleStart());
        const end = @min(item_end, self.scroll.visibleEnd());
        if (start >= end) return null;
        return .{
            .start = self.viewport_x + start - self.scroll.offset,
            .end = self.viewport_x + end - self.scroll.offset,
            .index = index,
        };
    }

    pub fn hitAt(self: *const BreadcrumbsWidget, x: usize) ?usize {
        if (!self.enabled) return null;
        for (self.hits.items) |hit| {
            if (x >= hit.start and x < hit.end) return hit.index;
        }
        return null;
    }

    /// Start column of an item's painted rectangle, used to anchor the
    /// breadcrumb picker below the focused item when it is opened from the
    /// keyboard.
    pub fn hitStart(self: *const BreadcrumbsWidget, index: usize) ?usize {
        return if (self.itemHit(index)) |hit| hit.start else null;
    }

    /// End column (exclusive) of an item's painted rectangle.
    pub fn hitEnd(self: *const BreadcrumbsWidget, index: usize) ?usize {
        return if (self.itemHit(index)) |hit| hit.end else null;
    }

    /// Paints the widget. `row_style` is the base row background/foreground;
    /// `focus`/`hover` styling is applied per item.
    /// Builds the breadcrumb row under `parent`, which the host positions at
    /// the row's left edge. `x` is the absolute viewport column of that edge;
    /// hits stay in viewport coordinates for the host's mouse routing.
    pub fn drawDom(
        self: *BreadcrumbsWidget,
        doc: *ui.Document,
        parent: *ui.Node,
        x: usize,
        width: usize,
        style: Style,
        focused_widget: bool,
    ) !void {
        self.hits.clearRetainingCapacity();
        if (width == 0) {
            self.scroll.setExtents(0, 0);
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
            .content_width = self.scroll.content,
            .content_height = 1,
            .initial_scroll_left = self.scroll.offset,
            .scrollbar = false,
            .handle_mouse_wheel = false,
            .background = ui.cell.unpackColor(style.background.bg),
        });
        const root = viewport.contentNode();
        var col = paddingLeft(width);
        for (self.items.items, 0..) |_, index| {
            if (index > 0) {
                const separator_text = style.separator_text;
                const separator_text_width = textWidth(separator_text);
                const separator_x = col + (separator_width -| separator_text_width) / 2;
                _ = try textSpan(doc, root, separator_x, separator_text, style.separator, null);
                col += separator_width;
            }
            const item = self.items.items[index];
            var paint = style.item;
            if (focused_widget and self.focused == index and self.selected == index) {
                paint = style.focused_selected;
            } else if (focused_widget and self.focused == index) {
                paint = style.focused;
            } else if (!(focused_widget and self.selected == index) and self.hovered == index) {
                paint = style.hovered;
            }

            const start = col;
            const item_end = start + self.itemWidthAt(index);
            var icon_width: usize = 0;
            const icon_fits = item.icon.width() + 1 < item_end - start;
            switch (item.icon) {
                .none => {},
                .glyph => |icon| {
                    if (icon_fits) {
                        var buffer: [4]u8 = undefined;
                        const length = std.unicode.utf8Encode(icon.codepoint, &buffer) catch 0;
                        if (length > 0) {
                            _ = try textSpan(doc, root, col, buffer[0..length], .{
                                .fg = ui.cell.packColor(icon.color),
                                .bg = style.icon.bg,
                                .attrs = style.icon.attrs,
                            }, null);
                            icon_width = 1;
                        }
                    }
                },
                .text => |text| {
                    if (text.len > 0 and icon_fits) {
                        _ = try textSpan(doc, root, col, text, style.icon, null);
                        icon_width = textWidth(text);
                    }
                },
            }
            col += icon_width;
            if (icon_width > 0) col += 1;

            const available = item_end - col;
            if (available > 0) {
                const label = try textSpan(doc, root, col, item.label, paint, null);
                var label_style = label.style().*;
                label_style.width = .{ .cells = @floatFromInt(available) };
                label_style.text_overflow = .ellipsis;
                label_style.white_space = .pre;
                try label.setStyle(label_style);
            }
            col = item_end;
            if (self.clippedHit(index, start, item_end)) |hit| try self.hits.append(hit);
        }
    }
};

fn textSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    value: []const u8,
    paint: PaintStyle,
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
        .pointer = .pointer,
        .color = ui.cell.unpackColor(paint.fg),
        .bold = paint.attrs & ui.cell.Attr.bold != 0,
        .italic = paint.attrs & ui.cell.Attr.italic != 0,
        .dim = paint.attrs & ui.cell.Attr.dim != 0,
        .underline = paint.attrs & ui.cell.Attr.underline != 0,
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

pub fn truncateText(text: []const u8, max_cells: usize) []const u8 {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        const next = width + ui.dom.defaultMeasureWidth(decoded.cp);
        if (next > max_cells) break;
        width = next;
        offset += decoded.len;
    }
    return text[0..offset];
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

    var surface = try ui.Surface.init(allocator, .{ .cols = 20, .rows = 1 });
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
    const red = PaintStyle{ .fg = ui.cell.packColor(.{ .r = 10, .g = 0, .b = 0 }) };
    const green = PaintStyle{ .fg = ui.cell.packColor(.{ .r = 0, .g = 10, .b = 0 }) };
    const blue = PaintStyle{ .fg = ui.cell.packColor(.{ .r = 0, .g = 0, .b = 10 }) };
    const cyan = PaintStyle{ .fg = ui.cell.packColor(.{ .r = 0, .g = 10, .b = 10 }) };
    const style = Style{
        .background = PaintStyle{},
        .item = red,
        .focused = green,
        .focused_selected = blue,
        .hovered = cyan,
        .separator = PaintStyle{},
        .icon = PaintStyle{},
    };

    widget.setFocused(0);
    widget.setSelection(0);
    widget.hovered = 1;
    try widget.drawDom(doc, root, 0, 20, style, true);
    try surface.paintFrame();
    try std.testing.expectEqual(blue.fg, surface.grid().fg[surface.grid().index(2, 0)]);

    widget.setSelection(null);
    widget.hovered = 0;
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 20, style, true);
    try surface.paintFrame();
    try std.testing.expectEqual(green.fg, surface.grid().fg[surface.grid().index(2, 0)]);

    try std.testing.expect(widget.hitAt(0) == null);
    try std.testing.expect(widget.hitAt(1) == null);
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(2));
    try std.testing.expectEqual(@as(?usize, 2), widget.hitStart(0));
    widget.setEnabled(false);
    try std.testing.expect(widget.hitAt(2) == null);

    // Overflow reveals the last real item and never synthesizes a crumb.
    widget.setEnabled(true);
    widget.setFocused(null);
    widget.hovered = null;
    widget.revealLast();
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 5, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 2), widget.scroll.offset);
    try std.testing.expectEqual(@as(u32, 'a'), surface.grid().cluster[surface.grid().index(0, 0)]);
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(0));
    try std.testing.expectEqual(@as(?usize, 1), widget.hitAt(4));
    try std.testing.expect(widget.scrollBy(-10, 0));
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 5, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(usize, 0), widget.scroll.offset);
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(2));
    try std.testing.expectEqual(@as(?usize, null), widget.hitAt(4));
    // Vertical wheel is mapped to the same horizontal axis.
    try std.testing.expect(widget.scrollBy(0, 10));
    try std.testing.expectEqual(@as(usize, 2), widget.scroll.offset);
}
