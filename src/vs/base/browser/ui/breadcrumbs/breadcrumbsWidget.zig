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
// - No horizontal scrollbar: overflow drops leading items behind a leading
//   ellipsis and truncates the final label with a trailing ellipsis.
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

const CellGrid = ui.CellGrid;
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
pub const leading_ellipsis_width: usize = 2;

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
    first_visible: usize = 0,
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
        self.focused = index;
        self.selected = index;
        try self.on_did_select_item.fire(index);
    }

    pub fn emitFocus(self: *BreadcrumbsWidget, index: usize) !void {
        if (index >= self.items.items.len) return;
        self.focused = index;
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
        self.first_visible = 0;
    }

    pub fn itemCount(self: *const BreadcrumbsWidget) usize {
        return self.items.items.len;
    }

    pub fn setEnabled(self: *BreadcrumbsWidget, enabled: bool) void {
        self.enabled = enabled;
    }

    pub fn setFocused(self: *BreadcrumbsWidget, index: ?usize) void {
        if (index) |value| {
            if (value < self.items.items.len) self.focused = value;
        } else {
            self.focused = null;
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
        if (self.items.items.len == 0) return;
        const current = self.focused orelse return;
        if (current + 1 < self.items.items.len) self.focused = current + 1;
        self.reveal(self.focused.?);
    }

    pub fn focusPrev(self: *BreadcrumbsWidget) void {
        if (self.items.items.len == 0) return;
        const current = self.focused orelse return;
        if (current > 0) self.focused = current - 1;
        self.reveal(self.focused.?);
    }

    /// Minimal reveal: scroll just enough for `index` to be visible.
    pub fn reveal(self: *BreadcrumbsWidget, index: usize) void {
        if (index >= self.items.items.len) return;
        if (index < self.first_visible) self.first_visible = index;
    }

    pub fn revealLast(self: *BreadcrumbsWidget) void {
        if (self.items.items.len == 0) {
            self.first_visible = 0;
            return;
        }
        self.reveal(self.items.items.len - 1);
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
        for (self.hits.items) |hit| {
            if (hit.index == index) return hit.start;
        }
        return null;
    }

    /// End column (exclusive) of an item's painted rectangle.
    pub fn hitEnd(self: *const BreadcrumbsWidget, index: usize) ?usize {
        for (self.hits.items) |hit| {
            if (hit.index == index) return hit.end;
        }
        return null;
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
        if (width == 0) return;
        const cols = width;
        // Workbench breadcrumb chrome has a two-cell leading inset. Shrink it
        // first in narrow editors to leave room for the ellipsis and label.
        const padding_left = @min(2, cols -| 3);

        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = ui.cell.unpackColor(style.background.bg),
        });
        _ = try parent.appendChild(root);
        if (self.items.items.len == 0) return;

        const widths = try self.allocator.alloc(usize, self.items.items.len);
        defer self.allocator.free(widths);
        for (self.items.items, 0..) |item, index| widths[index] = itemWidth(item);

        const last = self.focused orelse self.items.items.len - 1;
        var first = @min(self.first_visible, self.items.items.len - 1);
        if (first > last) first = last;

        // Drop leading items until the wanted tail fits.
        while (first < last) {
            var used: usize = padding_left + @as(usize, if (first > 0) leading_ellipsis_width else 0);
            var index = first;
            while (index < self.items.items.len) : (index += 1) {
                const separator: usize = if (index > first) separator_width else 0;
                used += widths[index] + separator;
            }
            if (used <= cols) break;
            first += 1;
        }
        self.first_visible = first;

        var col: usize = padding_left;
        if (first > 0) {
            if (cols -| col < leading_ellipsis_width) return;
            const hidden_index = first - 1;
            _ = try textSpan(doc, root, col, "…", if (self.hovered == hidden_index) style.hovered else style.separator, null);
            try self.hits.append(.{ .start = x + col, .end = x + col + leading_ellipsis_width, .index = hidden_index });
            col += leading_ellipsis_width;
        }

        var index = first;
        while (index < self.items.items.len and col < cols) : (index += 1) {
            if (index > first) {
                if (col + separator_width > cols) break;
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
            var icon_width: usize = 0;
            switch (item.icon) {
                .none => {},
                .glyph => |icon| {
                    if (cols -| col >= 1) {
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
                    if (text.len > 0) {
                        _ = try textSpan(doc, root, col, text, style.icon, null);
                        icon_width = textWidth(text);
                        if (icon_width > cols -| col) icon_width = cols -| col;
                    }
                },
            }
            col += icon_width;
            if (icon_width > 0 and col < cols) col += 1;

            const available = cols -| col;
            if (available == 0) break;
            const label = truncateText(item.label, available);
            _ = try textSpan(doc, root, col, label, paint, null);
            const label_width = textWidth(label);
            col += label_width;
            if (label_width < textWidth(item.label)) {
                if (col < cols) {
                    _ = try textSpan(doc, root, col, "…", paint, null);
                    col += 1;
                }
            }
            try self.hits.append(.{ .start = x + start, .end = x + col, .index = index });
        }
    }
};

const SpanPaint = struct {
    background: PaintStyle,
    item: PaintStyle,
    focused: PaintStyle,
    focused_selected: PaintStyle,
    hovered: PaintStyle,
    separator: PaintStyle,
    icon: PaintStyle,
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
    });
    const text = try doc.createText(value);
    try text.setStyle(.{
        .color = ui.cell.unpackColor(paint.fg),
        .bold = paint.attrs & ui.cell.Attr.bold != 0,
        .italic = paint.attrs & ui.cell.Attr.italic != 0,
        .dim = paint.attrs & ui.cell.Attr.dim != 0,
        .underline = paint.attrs & ui.cell.Attr.underline != 0,
    });
    _ = try span.appendChild(text);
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

    // When the path overflows, the leading ellipsis anchors the picker for
    // the last hidden segment instead of becoming a dead cell.
    widget.setEnabled(true);
    widget.setFocused(null);
    widget.hovered = null;
    root.clearChildren();
    try widget.drawDom(doc, root, 0, 5, style, false);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, '…'), surface.grid().cluster[surface.grid().index(2, 0)]);
    try std.testing.expectEqual(@as(?usize, null), widget.hitAt(0));
    try std.testing.expectEqual(@as(?usize, 0), widget.hitAt(2));
    try std.testing.expectEqual(@as(?usize, 1), widget.hitAt(4));
}
