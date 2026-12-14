// Port of the virtualized core of `src/vs/base/browser/ui/list/listView.ts`.
//
// Terminal adaptation: the `RangeMap` owns row geometry, `scrollTop` is the
// viewport offset, and a cell renderer receives each visible row clipped to the
// list rectangle. DOM-backed lists use `DomRenderer` templates and a retained
// `ScrollView` (`renderDom`); visible row nodes/templates are pooled and reused
// until they leave the window or the document/parent changes. Terminal tree
// splices use the unit-row fast path; other lists keep the general
// range-map splice. Mouse/keyboard selection lives in `listWidget.zig`.

const std = @import("std");
const ui = @import("ui");

/// ListView.updateItemInDOM and getItemIndexFromEventTarget. Walk only
/// within the listening view. Text and nested action icons belong to the row.
pub fn setRowIndex(node: *ui.Node, index: usize) !void {
    var buf: [32]u8 = undefined;
    const value = try std.fmt.bufPrint(&buf, "{d}", .{index});
    if (!std.mem.eql(u8, node.getAttribute("data-index") orelse "", value)) try node.setAttribute("data-index", value);
}

pub fn getItemIndexFromEventTarget(event: *const ui.MouseEvent) ?usize {
    var current = event.target;
    while (current) |node| : (current = node.parent) {
        if (node == event.current_target) break;
        if (!node.isElement()) continue;
        const value = node.getAttribute("data-index") orelse continue;
        return std.fmt.parseUnsigned(usize, value, 10) catch continue;
    }
    return null;
}

const list = @import("./list.zig");
const range_map_mod = @import("./rangeMap.zig");
const list_css = @import("./media/list_css.zig");

pub const Element = list.Element;
pub const Row = list.Row;
pub const VirtualDelegate = list.VirtualDelegate;
pub const Renderer = list.Renderer;
pub const RangeMap = range_map_mod.RangeMap;
pub const Item = range_map_mod.Item;

pub const ListView = struct {
    allocator: std.mem.Allocator,
    delegate: VirtualDelegate,
    /// Cell renderer for terminal-native lists. DOM-backed lists leave it
    /// null and use `dom_renderer` through `renderDom` instead.
    renderer: ?Renderer,
    items: std.array_list.Managed(Element),
    range_map: RangeMap,
    scroll_top: f64 = 0,
    viewport_height: f64 = 0,
    selected: ?usize = null,
    focused: bool = false,
    hovered: ?usize = null,
    mouse_inside: bool = false,
    dom_renderer: ?list.DomRenderer = null,
    dom_host: ?ui.RowHost = null,
    dom_placements: std.array_list.Managed(ui.RowPlacement),

    pub fn init(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
        renderer: ?Renderer,
    ) ListView {
        return .{
            .allocator = allocator,
            .delegate = delegate,
            .renderer = renderer,
            .items = std.array_list.Managed(Element).init(allocator),
            .range_map = RangeMap.init(allocator, 0),
            .dom_placements = std.array_list.Managed(ui.RowPlacement).init(allocator),
        };
    }

    /// Like ListView.dispose, release row templates and detach the list
    /// from its container while the owning document is still alive.
    pub fn deinit(self: *ListView) void {
        if (self.dom_host) |*host| {
            host.destroy();
            host.deinit();
        }
        self.dom_placements.deinit();
        self.range_map.deinit();
        self.items.deinit();
    }

    /// Number of materialized DOM row nodes, or zero for cell-only lists.
    pub fn domRowCount(self: *const ListView) usize {
        if (self.dom_host) |*host| return host.rowCount();
        return 0;
    }

    pub fn count(self: *const ListView) usize {
        return self.items.items.len;
    }

    /// Clears row/list hover state when the pointer leaves the viewport.
    pub fn clearHover(self: *ListView) void {
        self.hovered = null;
        self.mouse_inside = false;
    }

    /// Replaces every element without rebuilding the list when the row count
    /// is unchanged. Unit-height lists (the terminal trees) do not touch the
    /// range map at all; other lists fall back to a size splice.
    pub fn replaceAll(self: *ListView, elements: []const Element) !void {
        if (elements.len != self.items.items.len) {
            try self.splice(0, self.items.items.len, elements);
            return;
        }
        try self.items.ensureTotalCapacity(elements.len);
        for (elements, 0..) |element, index| self.items.items[index] = element;
        self.items.items.len = elements.len;
        if (self.range_map.count() != elements.len or self.range_map.size() != @as(f64, @floatFromInt(elements.len))) {
            var sizes = try self.allocator.alloc(Item, elements.len);
            defer self.allocator.free(sizes);
            for (elements, 0..) |element, index| sizes[index] = .{ .size = self.delegate.height(element) };
            try self.range_map.splice(0, elements.len, sizes);
        }
        self.clampScroll();
    }

    /// Port of `ListView.splice`.
    pub fn splice(
        self: *ListView,
        index: usize,
        delete_count: usize,
        elements: []const Element,
    ) !void {
        // A list can be hidden immediately after the splice. Release the
        // deleted rows now, even when no further paint is scheduled.
        if (index == 0 and delete_count == self.count() and elements.len == 0) {
            self.items.clearRetainingCapacity();
            self.range_map.setUniformCount(0);
            self.clampScroll();
            self.dom_placements.clearRetainingCapacity();
            if (self.dom_host) |*host| try host.render(self.range_map.size(), 0, &.{}, .{});
            return;
        }
        // The terminal tree delegate reports unit rows. Keep the item array and
        // a single range group in place instead of rebuilding both structures.
        if (self.range_map.paddingTop() == 0 and
            self.range_map.count() == self.items.items.len and
            self.range_map.size() == @as(f64, @floatFromInt(self.items.items.len)))
        {
            var unit = true;
            for (elements) |element| {
                if (self.delegate.height(element) != 1) {
                    unit = false;
                    break;
                }
            }
            if (unit) {
                try self.items.replaceRange(index, delete_count, elements);
                self.range_map.setUniformCount(self.items.items.len);
                self.clampScroll();
                return;
            }
        }

        var sizes = try self.allocator.alloc(Item, elements.len);
        defer self.allocator.free(sizes);
        for (elements, 0..) |element, i| {
            sizes[i] = .{ .size = self.delegate.height(element) };
        }

        var next: std.array_list.Managed(Element) = .init(self.allocator);
        errdefer next.deinit();
        try next.appendSlice(self.items.items[0..@min(index, self.items.items.len)]);
        try next.appendSlice(elements);
        const after = @min(index + delete_count, self.items.items.len);
        try next.appendSlice(self.items.items[after..]);

        try self.range_map.splice(index, delete_count, sizes);
        self.items.deinit();
        self.items = next;
        self.clampScroll();
    }

    pub fn setViewportHeight(self: *ListView, height: f64) void {
        self.viewport_height = @max(0, height);
        self.clampScroll();
    }

    pub fn maxScroll(self: *const ListView) f64 {
        return @max(0, self.range_map.size() - self.viewport_height);
    }

    pub fn clampScroll(self: *ListView) void {
        self.scroll_top = std.math.clamp(self.scroll_top, 0, self.maxScroll());
    }

    pub fn setScrollTop(self: *ListView, value: f64) void {
        self.scroll_top = std.math.clamp(value, 0, self.maxScroll());
    }

    pub fn scrollBy(self: *ListView, delta: f64) void {
        self.setScrollTop(self.scroll_top + delta);
    }

    /// The index whose row contains `position` in list coordinates.
    pub fn indexAt(self: *const ListView, position: f64) i64 {
        return self.range_map.indexAt(position);
    }

    pub fn elementAt(self: *const ListView, index: usize) ?Element {
        if (index >= self.items.items.len) return null;
        return self.items.items[index];
    }

    pub fn setSelection(self: *ListView, index: ?usize) void {
        self.setSelectionWithPadding(index, 0);
    }

    /// Port of `ListWidget.reveal(index, undefined, paddingTop)`: selection
    /// revealing honors the sticky-scroll widget height so the selected row is
    /// not pinned underneath it.
    pub fn setSelectionWithPadding(self: *ListView, index: ?usize, padding_top: f64) void {
        self.selected = index;
        if (index) |value| self.revealAt(value, padding_top);
    }

    pub fn selection(self: *const ListView) ?usize {
        return self.selected;
    }

    /// Sets the selected row without revealing it. Model splices preserve the
    /// viewport in upstream; only explicit selection/reveal calls scroll.
    pub fn selectOnly(self: *ListView, index: ?usize) void {
        self.selected = index;
    }

    /// Port of the `relativeTop === undefined` branch of
    /// `ListWidget.reveal`.
    pub fn revealAt(self: *ListView, index: usize, padding_top: f64) void {
        if (index >= self.items.items.len) return;
        const element_top = self.range_map.positionAt(@intCast(index));
        const element_height = self.delegate.height(self.items.items[index]);
        const view_item_bottom = element_top + element_height;
        const scroll_bottom = self.scroll_top + self.viewport_height;

        if (element_top < self.scroll_top + padding_top and view_item_bottom >= scroll_bottom) {
            // The element already overflows the padded viewport; no-op.
        } else if (element_top < self.scroll_top + padding_top or
            (view_item_bottom >= scroll_bottom and element_height >= self.viewport_height))
        {
            self.setScrollTop(element_top - padding_top);
        } else if (view_item_bottom >= scroll_bottom) {
            self.setScrollTop(view_item_bottom - self.viewport_height);
        }
    }

    /// Paints every row intersecting the viewport rectangle.
    pub fn setDomRenderer(self: *ListView, renderer: list.DomRenderer) void {
        self.dom_renderer = renderer;
    }

    /// Faithful DOM list path: the list owns a `ui.ScrollView` through the
    /// shared row host, which materializes only the visible window and reuses
    /// a row's template/node while its index and element stay visible.
    pub fn renderDom(self: *ListView, doc: *ui.Document, parent: *ui.Node, rect: ui.Rect, background: ?ui.Color) !void {
        const renderer = self.dom_renderer orelse return;
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        self.setViewportHeight(@floatFromInt(height));

        if (self.dom_host) |*mounted| {
            if (mounted.doc != doc or mounted.parent != parent) {
                if (mounted.doc == doc) mounted.destroy();
                mounted.deinit();
                self.dom_host = null;
            }
        }
        if (self.dom_host == null) {
            _ = try doc.registerSheet(list_css.sheet);
            self.dom_host = try ui.RowHost.init(self.allocator, doc, parent, renderer, .{
                .left = @floatFromInt(x),
                .top = @floatFromInt(y),
                .width = width,
                .height = height,
                .content_height = self.range_map.size(),
                .initial_scroll = ui.cell.snap(self.scroll_top),
                .row_class = @backingInt(list_css.Class.monaco_list_row),
                .background = background,
                .track_color = null,
            });
        }
        var host = &self.dom_host.?;
        host.renderer = renderer;
        host.options.left = @floatFromInt(x);
        host.options.top = @floatFromInt(y);
        host.options.width = width;
        host.options.height = height;
        host.options.background = background;

        const start: usize = @intCast(@max(0, self.range_map.indexAt(self.scroll_top)));
        self.dom_placements.clearRetainingCapacity();
        var index = start;
        while (index < self.items.items.len) : (index += 1) {
            const element = self.items.items[index];
            const row_height = self.delegate.height(element);
            const content_top = self.range_map.positionAt(@intCast(index));
            if (content_top - self.scroll_top >= @as(f64, @floatFromInt(height))) break;
            if (content_top + row_height <= self.scroll_top) continue;
            try self.dom_placements.append(.{
                .index = index,
                .element = element,
                .top = content_top,
                .height = row_height,
            });
        }

        try host.render(self.range_map.size(), ui.cell.snap(self.scroll_top), self.dom_placements.items, .{
            .selected = self.selected,
            .focused = self.focused,
            .hovered = self.hovered,
            .list_hovered = self.mouse_inside,
        });
        for (host.rows.items) |row| try setRowIndex(row.node, row.index);
    }

    pub fn render(self: *ListView, grid: *ui.CellGrid, rect: ui.Rect) void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;

        self.setViewportHeight(@floatFromInt(height));
        const start: usize = @intCast(@max(0, self.range_map.indexAt(self.scroll_top)));
        var index = start;
        while (index < self.items.items.len) : (index += 1) {
            const element = self.items.items[index];
            const row_height = self.delegate.height(element);
            const top = self.range_map.positionAt(@intCast(index)) - self.scroll_top;
            const bottom = top + row_height;
            if (bottom <= 0) continue;
            if (top >= @as(f64, @floatFromInt(height))) break;

            const visible_top: usize = @intFromFloat(@max(0, @ceil(top)));
            const visible_bottom: usize = @intFromFloat(@min(
                @as(f64, @floatFromInt(height)),
                @floor(bottom),
            ));
            if (visible_bottom <= visible_top) continue;

            const row = Row{
                .grid = grid,
                .x = x,
                .y = y + visible_top,
                .width = width,
                .height = visible_bottom - visible_top,
                .offset_y = @intFromFloat(@max(0, @as(f64, @floatFromInt(visible_top)) - top)),
                .index = index,
                .selected = self.selected != null and self.selected.? == index,
                .focused_selection = self.focused and self.selected != null and self.selected.? == index,
                .focused = self.focused,
                .hovered = self.hovered != null and self.hovered.? == index,
                .list_hovered = self.mouse_inside,
            };
            if (self.renderer) |renderer| renderer.renderRow(&row, element);
        }
    }
};
