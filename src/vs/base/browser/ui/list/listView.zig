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
const list = @import("./list.zig");
const range_map_mod = @import("./rangeMap.zig");
const list_css = @import("./media/list_css.zig");

pub const Element = list.Element;
pub const Row = list.Row;
pub const VirtualDelegate = list.VirtualDelegate;
pub const Renderer = list.Renderer;
pub const RangeMap = range_map_mod.RangeMap;
pub const Item = range_map_mod.Item;

const DomRow = struct {
    index: usize,
    element: Element,
    node: *ui.Node,
    template: *anyopaque,
};

pub const ListView = struct {
    allocator: std.mem.Allocator,
    delegate: VirtualDelegate,
    renderer: Renderer,
    items: std.array_list.Managed(Element),
    range_map: RangeMap,
    scroll_top: f64 = 0,
    viewport_height: f64 = 0,
    selected: ?usize = null,
    focused: bool = false,
    hovered: ?usize = null,
    mouse_inside: bool = false,
    dom_renderer: ?list.DomRenderer = null,
    dom_scroll_view: ui.ScrollView = undefined,
    dom_document: ?*ui.Document = null,
    dom_parent: ?*ui.Node = null,
    dom_root: ?*ui.Node = null,
    dom_rows: std.array_list.Managed(DomRow),
    dom_ready: bool = false,
    dom_sheet_registered: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
        renderer: Renderer,
    ) ListView {
        return .{
            .allocator = allocator,
            .delegate = delegate,
            .renderer = renderer,
            .items = std.array_list.Managed(Element).init(allocator),
            .range_map = RangeMap.init(allocator, 0),
            .dom_rows = std.array_list.Managed(DomRow).init(allocator),
        };
    }

    pub fn deinit(self: *ListView) void {
        self.resetDom();
        self.dom_rows.deinit();
        self.range_map.deinit();
        self.items.deinit();
    }

    fn disposeDomRow(self: *ListView, row: *const DomRow) void {
        if (self.dom_renderer) |renderer| {
            if (renderer.dispose_element) |dispose| dispose(renderer.context, row.element, row.index, row.template);
            if (renderer.dispose_template) |dispose| dispose(renderer.context, row.template);
        }
    }

    fn resetDom(self: *ListView) void {
        for (self.dom_rows.items) |*row| self.disposeDomRow(row);
        self.dom_rows.clearRetainingCapacity();
        if (self.dom_ready) {
            if (self.dom_document) |doc| if (self.dom_root) |root| doc.destroy(root);
        }
        self.dom_root = null;
        self.dom_document = null;
        self.dom_parent = null;
        self.dom_ready = false;
        self.dom_sheet_registered = false;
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

    /// Faithful DOM list path: the list owns a `ScrollView`, and each visible
    /// element gets a row node whose template is built once for that render.
    /// Row-node caching/pooling is the next upstream step.
    pub fn renderDom(self: *ListView, doc: *ui.Document, parent: *ui.Node, rect: ui.Rect, background: ?ui.Color) !void {
        const renderer = self.dom_renderer orelse return;
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        self.setViewportHeight(@floatFromInt(height));

        // ScrollView builds its bar nodes at init. Rebuild the retained list
        // when crossing the overflow boundary so the bar appears/disappears
        // with the model, as the browser list does.
        if (self.dom_ready and
            (self.range_map.size() > @as(f64, @floatFromInt(height))) != self.dom_scroll_view.hasVerticalScrollbar())
        {
            self.resetDom();
            self.dom_document = doc;
            self.dom_parent = parent;
        }

        if (self.dom_document != doc or self.dom_parent != parent or
            (self.dom_root != null and self.dom_root.?.parent != parent))
        {
            // A cleared/replaced document invalidates its nodes; only destroy
            // nodes when the list still owns the same document.
            const same_doc = self.dom_document == doc;
            if (!same_doc) {
                for (self.dom_rows.items) |*row| self.disposeDomRow(row);
                self.dom_rows.clearRetainingCapacity();
                self.dom_ready = false;
                self.dom_root = null;
            } else {
                self.resetDom();
            }
            self.dom_document = doc;
            self.dom_parent = parent;
        }

        if (self.dom_root == null) {
            const root = try doc.createElement(.div);
            root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            _ = try parent.appendChild(root);
            self.dom_root = root;
            if (!self.dom_sheet_registered or self.dom_document != doc) {
                _ = try doc.registerSheet(list_css.sheet);
                self.dom_sheet_registered = true;
            }
            try self.dom_scroll_view.init(doc, root, .{
                .left = @floatFromInt(x),
                .top = @floatFromInt(y),
                .width = width,
                .height = height,
                .content_height = @max(1, ui.cell.snap(self.range_map.size())),
                .initial_scroll = ui.cell.snap(self.scroll_top),
                .scrollbar = true,
                .background = background,
                .track_color = null,
            });
            self.dom_ready = true;
        } else {
            self.dom_scroll_view.setViewportRect(@floatFromInt(x), @floatFromInt(y), width, height);
            self.dom_scroll_view.setContentSize(width, @max(1, ui.cell.snap(self.range_map.size())));
            _ = self.dom_scroll_view.scrollTo(ui.cell.snap(self.scroll_top));
        }
        const content_width = self.dom_scroll_view.viewportWidth();
        const start: usize = @intCast(@max(0, self.range_map.indexAt(self.scroll_top)));
        var end = start;
        while (end < self.items.items.len) : (end += 1) {
            const element = self.items.items[end];
            const row_height = self.delegate.height(element);
            const content_top = self.range_map.positionAt(@intCast(end));
            if (content_top - self.scroll_top >= @as(f64, @floatFromInt(height))) break;
            if (content_top + row_height <= self.scroll_top) continue;
        }

        // Drop pooled rows that left the window or whose element changed.
        var pool_index: usize = 0;
        while (pool_index < self.dom_rows.items.len) {
            const pooled = self.dom_rows.items[pool_index];
            if (pooled.index < start or pooled.index >= end or
                self.items.items[pooled.index] != pooled.element)
            {
                self.disposeDomRow(&pooled);
                doc.destroy(pooled.node);
                _ = self.dom_rows.swapRemove(pool_index);
                continue;
            }
            pool_index += 1;
        }

        var index = start;
        while (index < end) : (index += 1) {
            const element = self.items.items[index];
            const row_height = self.delegate.height(element);
            const content_top = self.range_map.positionAt(@intCast(index));
            var existing: ?*DomRow = null;
            for (self.dom_rows.items) |*row| {
                if (row.index == index and row.element == element) {
                    existing = row;
                    break;
                }
            }
            var row = existing;
            if (row == null) {
                const row_node = try doc.createElement(.div);
                try row_node.addClass(list_css.Class.monaco_list_row);
                row_node.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = content_top },
                    .width = .{ .cells = @floatFromInt(content_width) },
                    .height = .{ .cells = row_height },
                    .overflow = .hidden,
                });
                const template = try renderer.render_template(renderer.context, row_node);
                try self.dom_rows.append(.{
                    .index = index,
                    .element = element,
                    .node = row_node,
                    .template = template,
                });
                _ = try self.dom_scroll_view.contentNode().appendChild(row_node);
                row = &self.dom_rows.items[self.dom_rows.items.len - 1];
            } else {
                row.?.node.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = content_top },
                    .width = .{ .cells = @floatFromInt(content_width) },
                    .height = .{ .cells = row_height },
                    .overflow = .hidden,
                });
            }
            try renderer.render_element(renderer.context, element, index, row.?.template, .{
                .selected = self.selected != null and self.selected.? == index,
                .focused = self.focused,
                .hovered = self.hovered != null and self.hovered.? == index,
                .list_hovered = self.mouse_inside,
            });
        }
    }

    pub fn render(self: *ListView, grid: *ui.CellGrid, rect: ui.Rect) void {
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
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
            self.renderer.renderRow(&row, element);
        }
    }
};
