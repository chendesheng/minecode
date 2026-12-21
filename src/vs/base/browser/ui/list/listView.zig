// Port of the virtualized core of `src/vs/base/browser/ui/list/listView.ts`.
//
// Terminal adaptation: the `RangeMap` owns row geometry and `scrollTop` is the
// viewport offset. DOM-backed lists use `DomRenderer` templates and a retained
// `ScrollView` (`renderDom`); visible row nodes/templates are pooled and reused
// until they leave the window, their element changes, or their delegate
// template id changes. `RangeMap` unit-row fast paths serve trees; other lists
// keep the general range-map splice. Mouse/keyboard selection lives in
// `listWidget.zig`.
//
// Dynamic heights follow upstream `supportDynamicHeights`: delegate-provided
// `getDynamicHeight` values probe the render range, and rendered rows with
// `hasDynamicHeight` have their row height cleared, measured through the
// terminal box tree, and published via `setDynamicHeight`. Unrendered rows in
// the probe range are measured through temporary measurement rows, promoted
// into the host when they remain visible, and kept in a bounded per-list
// measurement-row pool for reuse. The host's own row templates are not yet
// globally pooled through a RowCache. Rendered-row probing is deferred while
// the row host is detached or hidden with `display: none`, matching upstream
// `canMeasureRows`.

const std = @import("std");
const ui = @import("ui");
const event_mod = @import("../../../common/event.zig");

/// ListView.updateItemInDOM. Text and nested action icons belong to the row;
/// their target is resolved by `ListView.getItemIndexFromEventTarget` below.
pub fn setRowIndex(node: *ui.Node, index: usize) !void {
    var buf: [32]u8 = undefined;
    const value = try std.fmt.bufPrint(&buf, "{d}", .{index});
    if (!std.mem.eql(u8, node.getAttribute("data-index") orelse "", value)) try node.setAttribute("data-index", value);
}

/// Transitional resolver for views that still hand-build row DOM without a
/// ListView/RowHost. Those hosts migrate to `ListView.getItemIndexFromEventTarget`
/// in their contribution batches, at which point this helper is removed.
pub fn getRowIndexFromEventTarget(event: *const ui.MouseEvent) ?usize {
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
pub const VirtualDelegate = list.VirtualDelegate;
pub const RangeMap = range_map_mod.RangeMap;
pub const Item = range_map_mod.Item;

const ItemState = struct {
    element: Element,
    has_dynamic_height: bool = false,
    last_dynamic_height_width: ?usize = null,
    width: ?usize = null,
};

const RowSnapshot = struct {
    index: usize,
    element: Element,
    node: *ui.Node,
};

const WidthTarget = struct {
    index: usize,
    element: Element,
    node: *ui.Node,
};

fn containsRowSnapshot(rows: []const RowSnapshot, index: usize, element: Element, node: *ui.Node) bool {
    for (rows) |row| {
        if (row.index == index and row.element == element and row.node == node) return true;
    }
    return false;
}

const MeasurementPoolEntry = struct {
    template_id: usize,
    renderer: list.DomRenderer,
    node: *ui.Node,
    template: *anyopaque,
};

/// Partial port of `IListViewOptionsUpdate` with the options represented by
/// the terminal list view.
pub const OptionsUpdate = struct {
    padding_bottom: ?f64 = null,
    horizontal_scrolling: ?bool = null,
    scroll_by_page: ?bool = null,
    smooth_scrolling: ?bool = null,
    mouse_wheel_scroll_sensitivity: ?f64 = null,
    fast_scroll_sensitivity: ?f64 = null,
};

/// Invoked immediately before each dynamic-height read, letting tests observe
/// the same per-read state as a browser `offsetHeight` getter without adding
/// a production rendering dependency.
pub const DynamicHeightReadObserver = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

/// Terminal subset of upstream `IListViewOptions<T>` relevant to this slice.
pub const Options = struct {
    horizontal_scrolling: bool = false,
    support_dynamic_heights: bool = false,
    padding_bottom: f64 = 0,
    user_selection: bool = false,
    scroll_by_page: bool = false,
    smooth_scrolling: bool = false,
    mouse_wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
    vertical_scroll_mode: ui.scroll_view.ScrollbarVisibility = .auto,
    always_consume_mouse_wheel: bool = true,
};

/// Inclusive range of list rows carrying the browser-native user selection.
pub const SelectionBounds = struct {
    start: usize,
    end: usize,
};

pub const ScrollObserver = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

const ScrollObservation = struct {
    scroll_top: f64,
    scroll_height: f64,
    render_height: f64,
};

pub const ListView = struct {
    allocator: std.mem.Allocator,
    delegate: VirtualDelegate,
    items: std.ArrayList(ItemState),
    range_map: RangeMap,
    scroll_top: f64 = 0,
    viewport_height: f64 = 0,
    padding_bottom: f64 = 0,
    scroll_observer: ?ScrollObserver = null,
    last_scroll_observation: ?ScrollObservation = null,
    secondary_scroll_observer: ?ScrollObserver = null,
    last_secondary_scroll_observation: ?ScrollObservation = null,
    /// Mirrors upstream `supportDynamicHeights`. When enabled, rendered rows
    /// are measured and `get_dynamic_height` results update row geometry.
    support_dynamic_heights: bool = false,
    /// Mirrors upstream `scrollAnchorAtBottom`; scoped by
    /// `withScrollAnchorAtBottom`.
    scroll_anchor_at_bottom: bool = false,
    /// Mirrors upstream `horizontalScrolling`. Rows are measured in batches
    /// after entering the row window; `contentWidth` is the widest measured
    /// item. Dynamic heights and horizontal scrolling are mutually exclusive.
    horizontal_scrolling: bool = false,
    /// Mirrors upstream `ListView.options.scrollByPage`: scrollbar track
    /// clicks page instead of centering the slider.
    scroll_by_page: bool = false,
    /// Themed scrollbar colors used by the DOM `RowHost`. Upstream reads them
    /// from theme CSS variables; terminal views pass resolved colors here.
    scrollbar_track_color: ?ui.Color = null,
    scrollbar_thumb_color: ui.Color = ui.scroll_view.default_thumb_color,
    scrollbar_thumb_hover_color: ?ui.Color = null,
    scrollbar_thumb_active_color: ?ui.Color = null,
    vertical_scroll_mode: ui.scroll_view.ScrollbarVisibility = .auto,
    always_consume_mouse_wheel: bool = true,
    /// Stored upstream `smoothScrolling` option. The terminal list currently
    /// applies every scroll immediately; no animation host exists here.
    smooth_scrolling: bool = false,
    /// Upstream ScrollableElement wheel multipliers (defaults 1 and 5).
    mouse_wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
    scroll_width: ?usize = null,
    scroll_left: usize = 0,
    content_width_emitter: event_mod.Emitter(usize),
    /// Upstream `renderWidth`; dynamic measurements are invalidated when the
    /// list width changes.
    render_width: usize = 0,
    /// Last DOM render target, used by the terminal equivalent of the
    /// synchronous `render` / `_rerender` calls in `updateElementHeight` and
    /// `rerender`.
    last_render_rect: ?ui.Rect = null,
    last_render_background: ?ui.Color = null,
    dynamic_height_read_observer: ?DynamicHeightReadObserver = null,
    /// Compatibility cache for the first selected row. Secondary-selection
    /// arrays are authoritative when populated.
    selected: ?usize = null,
    selection_indexes: std.ArrayList(usize),
    selection_sorted: std.ArrayList(usize),
    /// Port of `ListView.currentSelectionBounds` (upstream stores an inclusive
    /// row range from the document's native selection).
    current_selection_bounds: ?SelectionBounds = null,
    user_selection: bool = false,
    focused: bool = false,
    hovered: ?usize = null,
    mouse_inside: bool = false,
    /// AbstractTree computes this from its `RenderIndentGuides` option for
    /// the DOM row details; list-only callers leave it off.
    render_indent_guides: bool = false,
    /// Tree find decoration rows, computed by AbstractTree. Plain lists leave
    /// these empty.
    find_matches: []const usize = &.{},
    find_current: ?usize = null,
    /// Single row renderer, the common case. Multiple renderers registered
    /// through `setDomRenderers` are selected by `delegate.templateId`.
    dom_renderer: ?list.DomRenderer = null,
    dom_renderers: ?[]list.DomRenderer = null,
    dom_host: ?ui.RowHost = null,
    dom_placements: std.ArrayList(ui.RowPlacement),
    measurement_pool: std.ArrayList(MeasurementPoolEntry),
    /// Incremented by `splice`, `replaceAll`, and `setScrollTop` so `renderDom`
    /// only re-runs `updateDomPlacements` when a synchronous renderer callback
    /// actually mutated the list or scroll offset during `host.render`.
    dom_mutation_epoch: usize = 0,
    const measurement_pool_limit = 64;

    pub fn init(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
    ) ListView {
        return .{
            .allocator = allocator,
            .delegate = delegate,
            .items = .empty,
            .range_map = RangeMap.init(allocator, 0),
            .dom_placements = .empty,
            .measurement_pool = .empty,
            .content_width_emitter = event_mod.Emitter(usize).init(allocator),
            .selection_indexes = .empty,
            .selection_sorted = .empty,
        };
    }

    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        delegate: VirtualDelegate,
        options: Options,
    ) !ListView {
        if (options.horizontal_scrolling and options.support_dynamic_heights) {
            return error.HorizontalScrollingAndDynamicHeightsUnsupported;
        }
        var view = ListView.init(allocator, delegate);
        view.horizontal_scrolling = options.horizontal_scrolling;
        view.support_dynamic_heights = options.support_dynamic_heights;
        view.padding_bottom = options.padding_bottom;
        view.user_selection = options.user_selection;
        view.scroll_by_page = options.scroll_by_page;
        view.smooth_scrolling = options.smooth_scrolling;
        view.mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity;
        view.fast_scroll_sensitivity = options.fast_scroll_sensitivity;
        view.vertical_scroll_mode = options.vertical_scroll_mode;
        view.always_consume_mouse_wheel = options.always_consume_mouse_wheel;
        return view;
    }

    /// Like ListView.dispose, release row templates and detach the list
    /// from its container while the owning document is still alive.
    pub fn deinit(self: *ListView) void {
        self.clearMeasurementPool();
        if (self.dom_host) |*host| {
            host.destroy();
            host.deinit();
        }
        if (self.dom_renderers) |renderers| self.allocator.free(renderers);
        self.dom_placements.deinit(self.allocator);
        self.measurement_pool.deinit(self.allocator);
        self.range_map.deinit();
        self.items.deinit(self.allocator);
        self.selection_indexes.deinit(self.allocator);
        self.selection_sorted.deinit(self.allocator);
        self.content_width_emitter.deinit();
    }

    pub fn setScrollObserver(self: *ListView, observer: ?ScrollObserver) void {
        self.scroll_observer = observer;
        self.last_scroll_observation = null;
        if (observer != null) self.notifyScrollChanged();
    }

    /// Additional observer for views that need to react to viewport changes
    /// while the workbench ListService owns the primary observer.
    pub fn setSecondaryScrollObserver(self: *ListView, observer: ?ScrollObserver) void {
        self.secondary_scroll_observer = observer;
        self.last_secondary_scroll_observation = null;
        if (observer != null) self.notifyScrollChanged();
    }

    fn notifyScrollChanged(self: *ListView) void {
        const observation = ScrollObservation{
            .scroll_top = self.scroll_top,
            .scroll_height = self.scrollHeight(),
            .render_height = self.viewport_height,
        };
        if (self.scroll_observer) |observer| {
            const changed = if (self.last_scroll_observation) |last|
                !(last.scroll_top == observation.scroll_top and
                    last.scroll_height == observation.scroll_height and
                    last.render_height == observation.render_height)
            else
                true;
            if (changed) {
                self.last_scroll_observation = observation;
                observer.callback(observer.context);
            }
        }
        if (self.secondary_scroll_observer) |observer| {
            const changed = if (self.last_secondary_scroll_observation) |last|
                !(last.scroll_top == observation.scroll_top and
                    last.scroll_height == observation.scroll_height and
                    last.render_height == observation.render_height)
            else
                true;
            if (changed) {
                self.last_secondary_scroll_observation = observation;
                observer.callback(observer.context);
            }
        }
    }

    /// Number of materialized DOM row nodes.
    pub fn domRowCount(self: *const ListView) usize {
        if (self.dom_host) |*host| return host.rowCount();
        return 0;
    }

    pub fn count(self: *const ListView) usize {
        return self.items.items.len;
    }

    /// Port of `ListView.contentWidth`: the widest measured item in cells.
    pub fn contentWidth(self: *const ListView) usize {
        return self.scroll_width orelse 0;
    }

    pub fn onDidChangeContentWidth(self: *ListView) *event_mod.Emitter(usize) {
        return &self.content_width_emitter;
    }

    pub fn scrollLeft(self: *const ListView) usize {
        return self.scroll_left;
    }

    pub fn maxScrollLeft(self: *const ListView) usize {
        if (!self.horizontal_scrolling) return 0;
        const viewport: usize = if (self.dom_host) |*host|
            host.scroll_view.viewportWidth()
        else
            self.render_width;
        return self.contentWidth() -| viewport;
    }

    /// Port of `ListView.setScrollLeft` for the cell-grid row host.
    pub fn setScrollLeft(self: *ListView, value: usize) void {
        if (!self.horizontal_scrolling) {
            self.scroll_left = 0;
            if (self.dom_host) |*host| _ = host.scroll_view.scrollToX(0);
            return;
        }
        const clamped = @min(value, self.maxScrollLeft());
        self.scroll_left = clamped;
        if (self.dom_host) |*host| {
            _ = host.scroll_view.scrollToX(clamped);
            self.scroll_left = host.scroll_view.scrollLeft();
        }
    }

    pub fn scrollByX(self: *ListView, delta: i64) bool {
        const previous = self.scroll_left;
        const target: i64 = @as(i64, @intCast(previous)) + delta;
        const clamped = std.math.clamp(target, 0, @as(i64, @intCast(self.maxScrollLeft())));
        self.setScrollLeft(@intCast(clamped));
        return self.scroll_left != previous;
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
        self.dom_mutation_epoch +%= 1;
        if (elements.len != self.items.items.len) {
            try self.splice(0, self.items.items.len, elements);
            return;
        }
        try self.items.ensureTotalCapacity(self.allocator, elements.len);
        for (elements, 0..) |element, index| self.items.items[index] = self.entryFor(element);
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
        self.dom_mutation_epoch +%= 1;
        self.spliceSelection(index, delete_count, elements.len);
        // A list can be hidden immediately after the splice. Release the
        // deleted rows now, even when no further paint is scheduled.
        if (index == 0 and delete_count == self.count() and elements.len == 0) {
            self.items.clearRetainingCapacity();
            self.range_map.setUniformCount(0);
            self.clampScroll();
            self.dom_placements.clearRetainingCapacity();
            if (self.dom_host) |*host| try host.render(self.scrollHeight(), 0, &.{}, .{});
            return;
        }
        // The terminal tree delegate reports unit rows. Keep the item array and
        // a single range group in place instead of rebuilding both structures.
        if (!self.support_dynamic_heights and
            self.range_map.paddingTop() == 0 and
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
                try self.replaceEntries(index, delete_count, elements);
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

        var next: std.ArrayList(ItemState) = .empty;
        errdefer next.deinit(self.allocator);
        try next.appendSlice(self.allocator, self.items.items[0..@min(index, self.items.items.len)]);
        for (elements) |element| try next.append(self.allocator, self.entryFor(element));
        const after = @min(index + delete_count, self.items.items.len);
        try next.appendSlice(self.allocator, self.items.items[after..]);

        try self.range_map.splice(index, delete_count, sizes);
        self.items.deinit(self.allocator);
        self.items = next;
        self.clampScroll();
        if (self.support_dynamic_heights and self.scroll_anchor_at_bottom) try self.refreshDom();
    }

    /// Port of upstream `Trait.splice` for the selection indexes. Without an
    /// identity provider (the list widget has none), inserted rows never
    /// inherit a trait: indexes before the splice stay, indexes inside the
    /// deleted range disappear, and indexes after it shift by the delta. The
    /// result is sorted, like `Trait.splice`'s `_set(sortedIndexes, ...)`.
    fn spliceSelection(self: *ListView, start: usize, delete_count: usize, insert_count: usize) void {
        const end = start +| delete_count;
        const diff: isize = @as(isize, @intCast(insert_count)) - @as(isize, @intCast(delete_count));
        var write: usize = 0;
        for (self.selection_sorted.items) |index| {
            if (index < start) {
                self.selection_sorted.items[write] = index;
                write += 1;
            } else if (index >= end) {
                const shifted: isize = @as(isize, @intCast(index)) + diff;
                self.selection_sorted.items[write] = @intCast(shifted);
                write += 1;
            }
        }
        self.selection_sorted.items.len = write;
        self.selection_indexes.clearRetainingCapacity();
        self.selection_indexes.appendSliceAssumeCapacity(self.selection_sorted.items);
        self.selected = if (self.selection_indexes.items.len > 0)
            self.selection_indexes.items[0]
        else
            null;
    }

    fn entryFor(self: *const ListView, element: Element) ItemState {
        return .{
            .element = element,
            .has_dynamic_height = self.delegate.hasDynamicHeight(element),
        };
    }

    fn replaceEntries(
        self: *ListView,
        index: usize,
        delete_count: usize,
        elements: []const Element,
    ) !void {
        const old_len = self.items.items.len;
        const start = @min(index, old_len);
        const deleted = @min(delete_count, old_len - start);
        const new_len = old_len - deleted + elements.len;
        try self.items.ensureTotalCapacity(self.allocator, new_len);
        const buf = self.items.allocatedSlice();
        const after = start + deleted;
        const tail_len = old_len - after;
        if (tail_len > 0 and elements.len != deleted) {
            const tail_dst = buf[start + elements.len ..][0..tail_len];
            const tail_src = buf[after..][0..tail_len];
            if (elements.len > deleted) {
                std.mem.copyBackwards(ItemState, tail_dst, tail_src);
            } else {
                std.mem.copyForwards(ItemState, tail_dst, tail_src);
            }
        }
        for (elements, 0..) |element, i| buf[start + i] = self.entryFor(element);
        self.items.items.len = new_len;
    }

    pub fn setViewportHeight(self: *ListView, height: f64) void {
        self.viewport_height = @max(0, height);
        self.clampScroll();
    }

    /// Port of `ListView.scrollHeight`: content height plus bottom padding.
    pub fn scrollHeight(self: *const ListView) f64 {
        return self.range_map.size() + self.padding_bottom +
            (if (self.horizontal_scrolling) @as(f64, 1) else 0);
    }

    pub fn maxScroll(self: *const ListView) f64 {
        return @max(0, self.scrollHeight() - self.viewport_height);
    }

    pub fn clampScroll(self: *ListView) void {
        self.scroll_top = std.math.clamp(self.scroll_top, 0, self.maxScroll());
        self.notifyScrollChanged();
    }

    pub fn setScrollTop(self: *ListView, value: f64) void {
        self.scroll_top = std.math.clamp(value, 0, self.maxScroll());
        self.notifyScrollChanged();
    }

    pub fn scrollBy(self: *ListView, delta: f64) void {
        self.setScrollTop(self.scroll_top + delta);
    }

    /// The index whose row contains `position` in list coordinates.
    pub fn indexAt(self: *const ListView, position: f64) i64 {
        return self.range_map.indexAt(position);
    }

    pub fn firstVisibleIndex(self: *const ListView) usize {
        return self.renderRange(self.scroll_top, self.viewport_height).start;
    }

    pub fn elementAt(self: *const ListView, index: usize) ?Element {
        if (index >= self.items.items.len) return null;
        return self.items.items[index].element;
    }

    /// Port of `ListView.domElement`: the materialized row node for `index`,
    /// or null when the row is outside the current render range.
    pub fn domElement(self: *const ListView, index: usize) ?*ui.Node {
        const host = if (self.dom_host) |*mounted| mounted else return null;
        for (host.rows.items) |row| {
            if (row.index == index) return row.node;
        }
        return null;
    }

    /// Port of `ListView.elementHeight`: the current range-map size, which may
    /// differ from the delegate's estimated height after measurement.
    pub fn elementHeight(self: *const ListView, index: usize) f64 {
        if (index >= self.items.items.len) return 0;
        return self.range_map.sizeAt(@intCast(index));
    }

    /// Port of `ListView.updateElementHeight`. `null` measures the item from
    /// its delegate or rendered row; an explicit size updates geometry and
    /// adjusts the viewport when a row above the render range changed.
    pub fn updateElementHeight(
        self: *ListView,
        index: usize,
        size: ?f64,
        anchor_index: ?usize,
    ) !void {
        if (index >= self.items.items.len) return;

        const original_size = self.elementHeight(index);
        var new_size: f64 = undefined;
        if (size) |value| {
            new_size = value;
        } else {
            if (!self.support_dynamic_heights) return;
            self.items.items[index].last_dynamic_height_width = null;
            new_size = original_size + try self.probeDynamicHeight(index);
        }

        if (original_size == new_size) return;

        const last_render_range = self.renderRange(self.scroll_top, self.viewport_height);
        var height_diff: f64 = 0;
        if (index < last_render_range.start) {
            // Do not scroll the viewport when the resized element is above it.
            height_diff = new_size - original_size;
        } else if (anchor_index != null and anchor_index.? > index and anchor_index.? < last_render_range.end) {
            // The resized element is in the viewport and above the anchor.
            height_diff = new_size - original_size;
        }

        try self.range_map.splice(index, 1, &.{.{ .size = new_size }});
        if (self.scroll_anchor_at_bottom) {
            self.setScrollTop(self.bottomScrollTop(self.viewport_height));
        } else {
            self.setScrollTop(@max(0, self.scroll_top + height_diff));
        }
        try self.refreshDom();
    }

    /// Port of `ListView.rerender`: invalidate dynamic measurements, then
    /// re-run the mounted render path.
    pub fn rerender(self: *ListView) !void {
        if (!self.support_dynamic_heights) return;
        for (self.items.items) |*entry| entry.last_dynamic_height_width = null;
        try self.refreshDom();
    }

    /// Partial port of `ListView.updateOptions` for `paddingBottom`,
    /// `horizontalScrolling` and the wheel sensitivity options.
    pub fn updateOptions(self: *ListView, options: OptionsUpdate) !void {
        if (options.scroll_by_page) |value| self.scroll_by_page = value;
        if (options.smooth_scrolling) |value| self.smooth_scrolling = value;
        if (options.mouse_wheel_scroll_sensitivity) |value| {
            self.mouse_wheel_scroll_sensitivity = value;
        }
        if (options.fast_scroll_sensitivity) |value| {
            self.fast_scroll_sensitivity = value;
        }
        var refresh = false;
        if (options.padding_bottom) |padding_bottom| {
            self.padding_bottom = padding_bottom;
            self.clampScroll();
            refresh = true;
        }
        if (options.horizontal_scrolling) |value| {
            if (value != self.horizontal_scrolling) {
                try self.setHorizontalScrolling(value);
                refresh = true;
            }
        }
        if (refresh) try self.refreshDom();
    }

    /// Updates the DOM scrollbar colors for subsequent renders. Callers pass
    /// theme-resolved colors (`scrollbarSlider.background` for the thumb).
    pub fn setScrollbarColors(self: *ListView, track_color: ?ui.Color, thumb_color: ui.Color) void {
        self.scrollbar_track_color = track_color;
        self.scrollbar_thumb_color = thumb_color;
        if (self.dom_host) |*host| {
            host.options.track_color = track_color;
            host.options.thumb_color = thumb_color;
        }
    }

    /// Full ScrollableElement-style scrollbar style, including hover and
    /// active slider colors.
    pub fn setScrollbarStyle(self: *ListView, track_color: ?ui.Color, thumb_color: ui.Color, hover_color: ?ui.Color, active_color: ?ui.Color) void {
        self.scrollbar_track_color = track_color;
        self.scrollbar_thumb_color = thumb_color;
        self.scrollbar_thumb_hover_color = hover_color;
        self.scrollbar_thumb_active_color = active_color;
        if (self.dom_host) |*host| {
            host.options.track_color = track_color;
            host.options.thumb_color = thumb_color;
            host.options.thumb_hover_color = hover_color;
            host.options.thumb_active_color = active_color;
            host.scroll_view.setScrollbarColors(track_color, thumb_color, hover_color, active_color);
        }
    }

    /// Port of the `ListView.horizontalScrolling` setter. Enabling measures all
    /// materialized rows in one batch; disabling clears the scroll offset but
    /// preserves the cached content width like upstream.
    pub fn setHorizontalScrolling(self: *ListView, value: bool) !void {
        if (value == self.horizontal_scrolling) return;
        if (value and self.support_dynamic_heights) {
            return error.HorizontalScrollingAndDynamicHeightsUnsupported;
        }
        self.horizontal_scrolling = value;
        if (value) {
            try self.measureAllRenderedRows();
            self.updateScrollWidth();
        } else {
            self.scroll_left = 0;
            if (self.dom_host) |*host| {
                host.options.horizontal_scrolling = false;
                host.options.content_width = 0;
                _ = host.scroll_view.scrollToX(0);
            }
        }
        self.notifyScrollChanged();
    }

    fn resolveDelegateRowWidth(context: *anyopaque, element: ui.list_view_dom.Element) ?usize {
        const self: *ListView = @ptrCast(@alignCast(context));
        return self.delegate.width(element);
    }

    fn measureWidthTargetsRaw(self: *ListView, targets: []const WidthTarget) !void {
        if (targets.len == 0) return;
        const host = if (self.dom_host) |*mounted| mounted else return;
        const nodes = try self.allocator.alloc(*ui.Node, targets.len);
        defer self.allocator.free(nodes);
        const elements = try self.allocator.alloc(list.Element, targets.len);
        defer self.allocator.free(elements);
        const widths = try self.allocator.alloc(usize, targets.len);
        defer self.allocator.free(widths);
        for (targets, 0..) |target, index| {
            nodes[index] = target.node;
            elements[index] = target.element;
            widths[index] = 0;
        }
        const resolver: ?ui.list_view_dom.WidthResolver = if (self.delegate.get_width != null)
            .{ .context = @ptrCast(self), .resolve = resolveDelegateRowWidth }
        else
            null;
        try host.measureRowWidths(nodes, elements, widths, resolver);
        for (targets, widths) |target, width| {
            if (target.index >= self.items.items.len) continue;
            if (self.items.items[target.index].element != target.element) continue;
            self.items.items[target.index].width = width;
        }
    }

    fn publishScrollWidth(self: *ListView, width: usize) void {
        self.scroll_width = width;
        if (self.dom_host) |*host| {
            host.options.horizontal_scrolling = self.horizontal_scrolling;
            host.options.content_width = if (self.horizontal_scrolling) width else 0;
        }
        self.content_width_emitter.fire(width) catch {};
    }

    fn updateScrollWidth(self: *ListView) void {
        if (!self.horizontal_scrolling) return;
        var width: usize = 0;
        for (self.items.items) |item| {
            if (item.width) |item_width| width = @max(width, item_width);
        }
        self.publishScrollWidth(width);
    }

    fn measureWidthTargets(self: *ListView, targets: []const WidthTarget) !void {
        try self.measureWidthTargetsRaw(targets);
        self.updateScrollWidth();
    }

    fn measureAllRenderedRows(self: *ListView) !void {
        const host = if (self.dom_host) |*mounted| mounted else return;
        if (host.rows.items.len == 0) return;
        var targets: std.ArrayList(WidthTarget) = .empty;
        defer targets.deinit(self.allocator);
        try targets.ensureTotalCapacity(self.allocator, host.rows.items.len);
        for (host.rows.items) |row| try targets.append(self.allocator, .{
            .index = row.index,
            .element = row.element,
            .node = row.node,
        });
        try self.measureWidthTargets(targets.items);
    }

    /// Port of `ListView.updateWidth`: re-measure one rendered row and grow
    /// `contentWidth` only when its width exceeds the current maximum. It is a
    /// no-op before the first width measurement and for non-horizontal lists.
    pub fn updateWidth(self: *ListView, index: usize) !void {
        if (!self.horizontal_scrolling or self.scroll_width == null) return;
        if (index >= self.items.items.len) return;
        const host = if (self.dom_host) |*mounted| mounted else return;
        const element = self.items.items[index].element;
        var node: ?*ui.Node = null;
        for (host.rows.items) |row| {
            if (row.index == index and row.element == element) {
                node = row.node;
                break;
            }
        }
        const target_node = node orelse return;
        const targets = [_]WidthTarget{.{ .index = index, .element = element, .node = target_node }};
        try self.measureWidthTargetsRaw(&targets);
        const width = self.items.items[index].width orelse return;
        const previous_width = self.scroll_width.?;
        if (width > previous_width) self.publishScrollWidth(width);
    }

    /// Port of `ListView.withScrollAnchorAtBottom`: keeps the viewport at the
    /// bottom while dynamic row heights are updated or measured.
    pub fn withScrollAnchorAtBottom(
        self: *ListView,
        context: *anyopaque,
        callback: *const fn (context: *anyopaque) anyerror!void,
    ) anyerror!void {
        const previous = self.scroll_anchor_at_bottom;
        self.scroll_anchor_at_bottom = true;
        defer self.scroll_anchor_at_bottom = previous;
        try callback(context);
    }

    fn bottomScrollTop(self: *const ListView, render_height: f64) f64 {
        return @max(0, self.scrollHeight() - render_height);
    }

    pub fn setSelection(self: *ListView, index: ?usize) void {
        self.setSelectionWithPadding(index, 0);
    }

    /// Multi-selection counterpart of `setSelection`. The order given is kept
    /// for `getSelection()`; membership checks use a sorted copy.
    fn assignSelection(self: *ListView, indexes: []const usize) !void {
        try self.selection_indexes.ensureTotalCapacity(self.allocator, indexes.len);
        self.selection_indexes.clearRetainingCapacity();
        self.selection_indexes.appendSliceAssumeCapacity(indexes);
        try self.selection_sorted.ensureTotalCapacity(self.allocator, indexes.len);
        self.selection_sorted.clearRetainingCapacity();
        self.selection_sorted.appendSliceAssumeCapacity(indexes);
        std.mem.sort(usize, self.selection_sorted.items, {}, std.sort.asc(usize));
        self.selected = if (self.selection_indexes.items.len > 0)
            self.selection_indexes.items[0]
        else
            null;
    }

    fn assignSingleSelection(self: *ListView, index: ?usize) !void {
        if (index) |value| {
            const one = [1]usize{value};
            try self.assignSelection(&one);
        } else {
            try self.assignSelection(&.{});
        }
    }

    /// Port of `ListWidget.reveal(index, undefined, paddingTop)`: selection
    /// revealing honors the sticky-scroll widget height so the selected row is
    /// not pinned underneath it.
    pub fn setSelectionWithPadding(self: *ListView, index: ?usize, padding_top: f64) void {
        self.assignSingleSelection(index) catch return;
        if (index) |value| self.revealAt(value, padding_top);
    }

    pub fn setSelectionArray(self: *ListView, indexes: []const usize) void {
        self.assignSelection(indexes) catch return;
    }

    pub fn setSelectionArrayWithPadding(self: *ListView, indexes: []const usize, padding_top: f64) void {
        self.assignSelection(indexes) catch return;
        if (indexes.len > 0) self.revealAt(indexes[0], padding_top);
    }

    pub fn selection(self: *const ListView) ?usize {
        return self.selected;
    }

    pub fn getSelection(self: *const ListView) []const usize {
        return self.selection_indexes.items;
    }

    /// Terminal host entry point for the browser's `selectionchange` bounds.
    /// Extending the bounds keeps the rows in the render range so the native
    /// selection survives scrolling, like upstream `getRenderRange`.
    pub fn setUserSelectionBounds(self: *ListView, start: usize, end: usize) void {
        if (!self.user_selection) return;
        self.current_selection_bounds = .{
            .start = @min(start, end),
            .end = @max(start, end),
        };
    }

    pub fn clearUserSelectionBounds(self: *ListView) void {
        self.current_selection_bounds = null;
    }

    /// Sets the selected row without revealing it. Model splices preserve the
    /// viewport in upstream; only explicit selection/reveal calls scroll.
    pub fn selectOnly(self: *ListView, index: ?usize) void {
        self.assignSingleSelection(index) catch return;
    }

    pub fn selectOnlyArray(self: *ListView, indexes: []const usize) void {
        self.assignSelection(indexes) catch return;
    }

    /// Port of the `relativeTop === undefined` branch of
    /// `ListWidget.reveal`.
    pub fn revealAt(self: *ListView, index: usize, padding_top: f64) void {
        if (index >= self.items.items.len) return;
        const element_top = self.range_map.positionAt(@intCast(index));
        const element_height = self.elementHeight(index);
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

    /// Registers a single row renderer (the common case). Skips clearing the
    /// measurement pool when the exact same renderer is already active.
    pub fn setDomRenderer(self: *ListView, renderer: list.DomRenderer) void {
        if (self.dom_renderers == null) {
            if (self.dom_renderer) |cur| {
                if (cur.context == renderer.context and
                    cur.template_id == renderer.template_id and
                    cur.render_template == renderer.render_template and
                    cur.render_element == renderer.render_element and
                    cur.dispose_element == renderer.dispose_element and
                    cur.dispose_template == renderer.dispose_template and
                    cur.row_class == renderer.row_class)
                {
                    return;
                }
            }
        }
        self.clearMeasurementPool();
        if (self.dom_renderers) |renderers| self.allocator.free(renderers);
        self.dom_renderers = null;
        self.dom_renderer = renderer;
    }

    /// Registers the row renderers selectable by `delegate.templateId`. The
    /// list owns the copy until replaced or deinitialized.
    pub fn setDomRenderers(self: *ListView, renderers: []const list.DomRenderer) !void {
        self.clearMeasurementPool();
        if (self.dom_renderers) |old| self.allocator.free(old);
        self.dom_renderers = null;
        self.dom_renderer = null;
        if (renderers.len == 0) return;
        const copy = try self.allocator.dupe(list.DomRenderer, renderers);
        self.dom_renderers = copy;
    }

    /// Root of the retained row host, if the list has rendered DOM rows.
    /// Views that overlay an empty state must hide this subtree rather than
    /// remove it: the host and its rows keep pointers to this node, and only
    /// disposing the whole host (`host.destroy()`/`host.deinit()`) frees it.
    pub fn domRoot(self: *const ListView) ?*ui.Node {
        const host = if (self.dom_host) |*mounted| mounted else return null;
        return host.root;
    }

    /// Port of `ListView.getItemIndexFromEventTarget`. The ancestor walk is
    /// bounded by the list's rows container and the scrollable element, not by
    /// whichever node happened to receive the listener. This keeps a nested
    /// list from resolving its parent row, or an indexed ancestor outside the
    /// rows from resolving a list item.
    pub fn getItemIndexFromEventTarget(self: *const ListView, event: *const ui.MouseEvent) ?usize {
        const host = if (self.dom_host) |*mounted| mounted else return null;
        const scrollable = host.scroll_view.root;
        const rows_container = host.scroll_view.content;
        var current = event.target;
        while (current) |node| : (current = node.parent) {
            if (node == rows_container) break;
            if (!node.isElement() or !scrollable.contains(node)) break;
            const value = node.getAttribute("data-index") orelse continue;
            return std.fmt.parseUnsigned(usize, value, 10) catch continue;
        }
        return null;
    }

    /// Re-enter the mounted render path for the last layout rectangle. This is
    /// the terminal equivalent of upstream's synchronous `render`/`_rerender`
    /// from `updateElementHeight` and `rerender`.
    fn refreshDom(self: *ListView) !void {
        const rect = self.last_render_rect orelse return;
        const host = if (self.dom_host) |*mounted| mounted else return;
        const doc = host.doc;
        const parent = host.parent;
        try self.renderDom(doc, parent, rect, self.last_render_background);
    }

    fn rowSelection(self: *const ListView) ui.RowSelection {
        return .{
            .selected = self.selected,
            .selected_indexes = self.selection_sorted.items,
            .selected_indexes_sorted = true,
            .selected_row_class = @backingInt(list_css.Class.selected),
            .focused = self.focused,
            .hovered = self.hovered,
            .list_hovered = self.mouse_inside,
            .render_indent_guides = self.render_indent_guides,
            .find_matches = self.find_matches,
            .find_current = self.find_current,
        };
    }

    /// Faithful DOM list path: the list owns a `ui.ScrollView` through the
    /// shared row host, which materializes only the visible window and reuses
    /// a row's template/node while its index and element stay visible.
    pub fn renderDom(self: *ListView, doc: *ui.Document, parent: *ui.Node, rect: ui.Rect, background: ?ui.Color) !void {
        if (self.dom_renderer == null and self.dom_renderers == null) return;
        if (self.horizontal_scrolling and self.support_dynamic_heights) {
            return error.HorizontalScrollingAndDynamicHeightsUnsupported;
        }
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0) return;
        self.render_width = width;
        self.last_render_rect = rect;
        self.last_render_background = background;
        if (height == 0) {
            self.setViewportHeight(0);
            if (self.dom_host) |*host| {
                host.options.height = 0;
                try host.render(self.scrollHeight(), ui.cell.snap(self.scroll_top), &.{}, self.rowSelection());
            }
            return;
        }
        self.setViewportHeight(@floatFromInt(height));
        if (self.support_dynamic_heights and self.scroll_anchor_at_bottom) {
            self.setScrollTop(self.bottomScrollTop(self.viewport_height));
        }
        // `rect` is in viewport coordinates for input and virtualization, while
        // the row host's root is positioned inside `parent`. Resolve the
        // parent's origin so views mounted below nested panes keep the same
        // mouse coordinates as their painted rows.
        var mount_x = x;
        var mount_y = y;
        if (doc.defaultView()) |window| {
            try window.ensureLayout();
            const origin = parent.boundingRect();
            mount_x = x -| origin.x.snap();
            mount_y = y -| origin.y.snap();
        }

        if (self.dom_host) |*mounted| {
            if (mounted.doc != doc or mounted.parent != parent) {
                if (mounted.doc == doc) mounted.destroy();
                mounted.deinit();
                self.dom_host = null;
                self.clearMeasurementPool();
            }
        }
        if (self.dom_host == null) {
            _ = try doc.registerSheet(list_css.sheet);
            const initial_renderer = self.dom_renderer orelse self.dom_renderers.?[self.dom_renderers.?.len - 1];
            self.dom_host = try ui.RowHost.init(self.allocator, doc, parent, initial_renderer, .{
                .left = @floatFromInt(mount_x),
                .top = @floatFromInt(mount_y),
                .width = width,
                .height = height,
                .content_height = self.scrollHeight(),
                .initial_scroll = ui.cell.snap(self.scroll_top),
                .content_width = if (self.horizontal_scrolling) self.contentWidth() else 0,
                .horizontal_scrolling = self.horizontal_scrolling,
                .initial_scroll_left = self.scroll_left,
                .row_class = @backingInt(list_css.Class.monaco_list_row),
                .background = background,
                .track_color = self.scrollbar_track_color,
                .thumb_color = self.scrollbar_thumb_color,
                .thumb_hover_color = self.scrollbar_thumb_hover_color,
                .thumb_active_color = self.scrollbar_thumb_active_color,
                .vertical_visibility = self.vertical_scroll_mode,
                .handle_mouse_wheel = true,
                .always_consume_mouse_wheel = self.always_consume_mouse_wheel,
                .wheel_scroll_sensitivity = self.mouse_wheel_scroll_sensitivity,
                .fast_scroll_sensitivity = self.fast_scroll_sensitivity,
                .wheel_scroll_scale = 3,
                .scroll_by_page = self.scroll_by_page,
                .on_scroll = .{ .context = self, .callback = onScrollViewUserScroll },
                .row_cache_limit = measurement_pool_limit,
            });
        }
        var host = &self.dom_host.?;
        if (host.root) |root| {
            if (root.parent != parent) _ = try parent.appendChild(root);
        }
        if (self.dom_renderers) |renderers| {
            try host.setRenderers(renderers);
        } else if (self.dom_renderer) |renderer| {
            var one = [1]list.DomRenderer{renderer};
            try host.setRenderers(&one);
        }
        host.options.left = @floatFromInt(mount_x);
        host.options.top = @floatFromInt(mount_y);
        host.options.width = width;
        host.options.height = height;
        host.options.background = background;
        host.options.track_color = self.scrollbar_track_color;
        host.options.thumb_color = self.scrollbar_thumb_color;
        host.options.thumb_hover_color = self.scrollbar_thumb_hover_color;
        host.options.thumb_active_color = self.scrollbar_thumb_active_color;
        host.options.vertical_visibility = self.vertical_scroll_mode;
        host.options.handle_mouse_wheel = true;
        host.options.always_consume_mouse_wheel = self.always_consume_mouse_wheel;
        host.options.wheel_scroll_sensitivity = self.mouse_wheel_scroll_sensitivity;
        host.options.fast_scroll_sensitivity = self.fast_scroll_sensitivity;
        host.options.wheel_scroll_scale = 3;
        host.options.scroll_by_page = self.scroll_by_page;
        host.options.row_cache_limit = measurement_pool_limit;
        host.options.horizontal_scrolling = self.horizontal_scrolling;
        host.options.content_width = if (self.horizontal_scrolling) self.contentWidth() else 0;

        var retained: std.ArrayList(RetainedMeasurement) = .empty;
        defer {
            self.releaseRetainedMeasurements(&retained);
            retained.deinit(self.allocator);
        }
        var previous_rows: std.ArrayList(RowSnapshot) = .empty;
        defer previous_rows.deinit(self.allocator);
        const row_selection = self.rowSelection();
        try self.updateDomPlacements(height);
        var first_host_render = true;
        while (true) {
            previous_rows.clearRetainingCapacity();
            if (self.horizontal_scrolling) {
                for (host.rows.items) |row| try previous_rows.append(self.allocator, .{
                    .index = row.index,
                    .element = row.element,
                    .node = row.node,
                });
            }
            const epoch_before = self.dom_mutation_epoch;
            const scroll_before = self.scroll_top;
            const height_before = self.viewport_height;
            if (first_host_render) {
                try host.render(self.scrollHeight(), ui.cell.snap(self.scroll_top), self.dom_placements.items, row_selection);
                first_host_render = false;
            } else {
                try host.renderPreservingExistingRows(
                    self.scrollHeight(),
                    ui.cell.snap(self.scroll_top),
                    self.dom_placements.items,
                    row_selection,
                );
            }
            var geometry_changed = false;
            var width_changed = false;
            if (self.horizontal_scrolling and self.viewport_height > 0) {
                var targets: std.ArrayList(WidthTarget) = .empty;
                defer targets.deinit(self.allocator);
                for (host.rows.items) |row| {
                    if (containsRowSnapshot(previous_rows.items, row.index, row.element, row.node)) continue;
                    try targets.append(self.allocator, .{ .index = row.index, .element = row.element, .node = row.node });
                }
                if (targets.items.len > 0) {
                    const previous_width = self.contentWidth();
                    try self.measureWidthTargets(targets.items);
                    width_changed = previous_width != self.contentWidth();
                }
            }
            if (self.support_dynamic_heights) {
                geometry_changed = try self.probeDynamicHeights(doc, &retained);
                if (geometry_changed) self.notifyScrollChanged();
            }
            if (self.support_dynamic_heights and self.scroll_anchor_at_bottom) {
                const bottom = self.bottomScrollTop(self.viewport_height);
                if (bottom != self.scroll_top) {
                    self.setScrollTop(bottom);
                    geometry_changed = true;
                }
            }
            const mutated_during_render = self.dom_mutation_epoch != epoch_before or
                self.scroll_top != scroll_before or
                self.viewport_height != height_before or
                geometry_changed;
            if (mutated_during_render) {
                try self.updateDomPlacements(@intFromFloat(@max(0, self.viewport_height)));
            }
            if (self.support_dynamic_heights) {
                try self.promoteRetainedMeasurements(host, &retained);
            }
            if (width_changed) {
                try host.renderPreservingExistingRows(
                    self.scrollHeight(),
                    ui.cell.snap(self.scroll_top),
                    self.dom_placements.items,
                    row_selection,
                );
            }
            if (!mutated_during_render or (!geometry_changed and self.domRowsMatchPlacements(host))) break;
        }
        self.scroll_left = @min(self.scroll_left, self.maxScrollLeft());
        _ = host.scroll_view.scrollToX(self.scroll_left);
    }

    /// Mirrors user-driven `ScrollView` scrolling (wheel or scrollbar drag)
    /// back into the list's viewport offset, like upstream `ScrollableElement`'s
    /// `onScroll` handler.
    fn onScrollViewUserScroll(context: ?*anyopaque, left: usize, top: usize) void {
        const self: *ListView = @ptrCast(@alignCast(context orelse return));
        self.scroll_left = left;
        self.scroll_top = @floatFromInt(top);
        self.notifyScrollChanged();
        self.refreshDom() catch {};
    }

    /// Port of the protected `ListView.render` path for a caller that supplies
    /// an outdated estimated render range: existing rows in the recomputed
    /// range are updated in place, not rendered again.
    pub fn renderWithEstimatedRange(self: *ListView, render_top: f64, render_height: f64) !void {
        const host = if (self.dom_host) |*mounted| mounted else return;
        const height: usize = @intFromFloat(@max(0, render_height));
        try self.updateDomPlacementsAt(height, render_top);
        try host.renderPreservingExistingRows(
            self.scrollHeight(),
            ui.cell.snap(render_top),
            self.dom_placements.items,
            self.rowSelection(),
        );
        try self.updateDomPlacements(@intFromFloat(@max(0, self.viewport_height)));
    }

    fn updateDomPlacements(self: *ListView, height: usize) !void {
        try self.updateDomPlacementsAt(height, self.scroll_top);
    }

    fn updateDomPlacementsAt(self: *ListView, height: usize, scroll_top: f64) !void {
        const row_count = self.items.items.len;
        const visible_start: usize = @min(@as(usize, @intCast(@max(0, self.range_map.indexAt(scroll_top)))), row_count);
        var visible_end = visible_start;
        while (visible_end < row_count) : (visible_end += 1) {
            const content_top = self.range_map.positionAt(@intCast(visible_end));
            if (content_top - scroll_top >= @as(f64, @floatFromInt(height))) break;
        }
        var start = visible_start;
        var end = visible_end;
        if (self.current_selection_bounds) |bounds| {
            start = @min(start, @min(bounds.start, row_count));
            end = @max(end, @min(bounds.end +| 1, row_count));
        }
        self.dom_placements.clearRetainingCapacity();
        var index = start;
        while (index < end) : (index += 1) {
            const element = self.items.items[index].element;
            const row_height = self.elementHeight(index);
            const content_top = self.range_map.positionAt(@intCast(index));
            try self.dom_placements.append(self.allocator, .{
                .index = index,
                .element = element,
                .top = content_top,
                .height = row_height,
                .template_id = self.delegate.templateId(element),
            });
        }
    }

    const RenderRange = struct {
        start: usize,
        end: usize,
    };

    fn renderRange(self: *const ListView, render_top: f64, render_height: f64) RenderRange {
        const row_count = self.items.items.len;
        const start_raw = self.range_map.indexAt(render_top);
        const start: usize = if (start_raw <= 0) 0 else @min(@as(usize, @intCast(start_raw)), row_count);
        const end_raw = self.range_map.indexAfter(render_top + render_height - 1);
        const end: usize = @max(start, if (end_raw <= 0) 0 else @min(@as(usize, @intCast(end_raw)), row_count));
        return .{ .start = start, .end = end };
    }

    fn renderedRow(self: *const ListView, index: usize, element: Element) ?*ui.Node {
        const host = if (self.dom_host) |*mounted| mounted else return null;
        for (host.rows.items) |row| {
            if (row.index == index and row.element == element) return row.node;
        }
        return null;
    }

    /// Terminal equivalent of `ListView.canMeasureRows`: the row host must be
    /// connected to the document and neither it nor an ancestor may be
    /// `display: none`.
    fn canMeasureRows(self: *const ListView) bool {
        const host = if (self.dom_host) |*mounted| mounted else return false;
        const root = host.root orelse return false;
        const doc_root = host.doc.root orelse return false;
        var node: ?*ui.Node = root;
        while (node) |current| : (node = current.parent) {
            if (current.declaredDisplay() == .none) return false;
            if (current == doc_root) return true;
        }
        return false;
    }

    fn shouldProbeDynamicHeight(self: *const ListView, index: usize) bool {
        const entry = self.items.items[index];
        if (!entry.has_dynamic_height) return false;
        if (entry.last_dynamic_height_width == self.render_width) return false;
        if (self.delegate.has_dynamic_height != null) return self.delegate.hasDynamicHeight(entry.element);
        return true;
    }

    fn hostRenderer(host: *const ui.RowHost, template_id: usize) ?list.DomRenderer {
        var found: ?list.DomRenderer = null;
        for (host.renderers.items) |renderer| {
            if (renderer.template_id == template_id) found = renderer;
        }
        return found;
    }

    /// Measure an unrendered row through a temporary row node, mirroring
    /// upstream `probeDynamicHeightForItem`'s cache-less measurement path.
    fn measureUnrenderedRow(
        self: *ListView,
        host: *ui.RowHost,
        window: *ui.Window,
        index: usize,
        element: Element,
    ) !f64 {
        var retained: std.ArrayList(RetainedMeasurement) = .empty;
        defer {
            self.releaseRetainedMeasurements(&retained);
            retained.deinit(self.allocator);
        }
        try retained.ensureUnusedCapacity(self.allocator, 1);
        const measurement = try self.createRetainedMeasurement(host, index, element);
        retained.appendAssumeCapacity(measurement);
        const active = &retained.items[retained.items.len - 1];
        active.rendered = true;
        try active.renderer.render_element(active.renderer.context, element, index, active.template, .{});
        try window.ensureLayout();
        if (self.dynamic_height_read_observer) |observer| observer.callback(observer.context);
        return active.node.boundingRect().h.toFloat();
    }

    /// Port of `ListView.probeDynamicHeight` for a single item.
    fn probeDynamicHeight(self: *ListView, index: usize) !f64 {
        if (index >= self.items.items.len) return 0;
        const element = self.items.items[index].element;
        const original_size = self.range_map.sizeAt(@intCast(index));

        if (self.delegate.dynamicHeight(element)) |new_size| {
            self.items.items[index].last_dynamic_height_width = self.render_width;
            if (new_size > 0) self.delegate.setDynamicHeight(element, new_size);
            return new_size - original_size;
        }

        if (!self.shouldProbeDynamicHeight(index)) return 0;
        const host = if (self.dom_host) |*mounted| mounted else return 0;
        const window = host.doc.defaultView() orelse return 0;
        if (!self.canMeasureRows()) return 0;
        try window.ensureLayout();

        var measured: f64 = 0;
        if (self.renderedRow(index, element)) |node| {
            var style = node.style();
            style.height = null;
            try node.setStyle(style);
            try window.ensureLayout();
            if (self.dynamic_height_read_observer) |observer| observer.callback(observer.context);
            measured = node.boundingRect().h.toFloat();
            var restore = node.style();
            restore.height = .{ .cells = @floatCast(measured) };
            try node.setStyle(restore);
        } else {
            measured = try self.measureUnrenderedRow(host, window, index, element);
        }

        self.items.items[index].last_dynamic_height_width = self.render_width;
        if (measured > 0) self.delegate.setDynamicHeight(element, measured);
        return measured - original_size;
    }

    const DynamicHeightMeasurement = struct {
        index: usize,
        element: Element,
        previous_size: f64,
        node: *ui.Node,
    };

    const RetainedMeasurement = struct {
        index: usize,
        element: Element,
        template_id: usize,
        renderer: list.DomRenderer,
        node: *ui.Node,
        template: *anyopaque,
        rendered: bool = false,
    };

    fn createRetainedMeasurement(
        self: *ListView,
        host: *ui.RowHost,
        index: usize,
        element: Element,
    ) !RetainedMeasurement {
        const template_id = self.delegate.templateId(element);
        const renderer = hostRenderer(host, template_id) orelse return error.NoRendererForTemplate;

        if (self.takePooledMeasurement(template_id)) |pooled| {
            var return_to_pool = true;
            errdefer if (return_to_pool) {
                self.measurement_pool.append(self.allocator, pooled) catch {
                    if (pooled.renderer.dispose_template) |dispose|
                        dispose(pooled.renderer.context, pooled.template);
                    pooled.node.release();
                };
            };
            try pooled.node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(host.scroll_view.viewportWidth()) },
                .height = null,
                .overflow = .hidden,
            });
            try setRowIndex(pooled.node, index);
            _ = try host.scroll_view.contentNode().appendChild(pooled.node);
            return_to_pool = false;
            pooled.node.release();
            return .{
                .index = index,
                .element = element,
                .template_id = template_id,
                .renderer = renderer,
                .node = pooled.node,
                .template = pooled.template,
            };
        }

        const node = try host.doc.createElement(.div);
        errdefer node.remove();
        if (host.options.row_class) |class| try node.addClass(class);
        if (renderer.row_class) |class| try node.addClass(class);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(host.scroll_view.viewportWidth()) },
            .height = null,
            .overflow = .hidden,
        });
        try setRowIndex(node, index);
        _ = try host.scroll_view.contentNode().appendChild(node);
        const template = try renderer.render_template(renderer.context, node);
        return .{
            .index = index,
            .element = element,
            .template_id = template_id,
            .renderer = renderer,
            .node = node,
            .template = template,
        };
    }

    fn clearMeasurementPool(self: *ListView) void {
        for (self.measurement_pool.items) |*entry| {
            if (entry.renderer.dispose_template) |dispose|
                dispose(entry.renderer.context, entry.template);
            entry.node.release();
        }
        self.measurement_pool.clearRetainingCapacity();
    }

    fn takePooledMeasurement(self: *ListView, template_id: usize) ?MeasurementPoolEntry {
        var i: usize = 0;
        while (i < self.measurement_pool.items.len) : (i += 1) {
            if (self.measurement_pool.items[i].template_id == template_id)
                return self.measurement_pool.swapRemove(i);
        }
        return null;
    }

    fn poolRetainedMeasurement(self: *ListView, measurement: *RetainedMeasurement) void {
        if (self.measurement_pool.items.len >= measurement_pool_limit) {
            if (measurement.renderer.dispose_template) |dispose|
                dispose(measurement.renderer.context, measurement.template);
            measurement.node.remove();
            return;
        }
        _ = measurement.node.retain();
        measurement.node.remove();
        self.measurement_pool.append(self.allocator, .{
            .template_id = measurement.template_id,
            .renderer = measurement.renderer,
            .node = measurement.node,
            .template = measurement.template,
        }) catch {
            if (measurement.renderer.dispose_template) |dispose|
                dispose(measurement.renderer.context, measurement.template);
            measurement.node.release();
        };
    }

    fn releaseRetainedMeasurements(self: *ListView, retained: *std.ArrayList(RetainedMeasurement)) void {
        for (retained.items) |*measurement| {
            if (measurement.rendered) {
                if (measurement.renderer.dispose_element) |dispose|
                    dispose(measurement.renderer.context, measurement.element, measurement.index, measurement.template);
            }
            self.poolRetainedMeasurement(measurement);
        }
        retained.clearRetainingCapacity();
    }

    fn hasRetainedMeasurement(retained: []const RetainedMeasurement, index: usize, element: Element) bool {
        for (retained) |measurement| {
            if (measurement.index == index and measurement.element == element) return true;
        }
        return false;
    }

    /// Port of the dynamic-height probe loop in `ListView._rerender`:
    /// delegate-provided heights, rendered rows, and unrendered rows measured
    /// through retained temporary rows update the range map.
    fn probeDynamicHeights(
        self: *ListView,
        doc: *ui.Document,
        retained: *std.ArrayList(RetainedMeasurement),
    ) !bool {
        const window = doc.defaultView() orelse return false;
        const host = if (self.dom_host) |*mounted| mounted else return false;

        var measurements: std.ArrayList(DynamicHeightMeasurement) = .empty;
        defer measurements.deinit(self.allocator);
        var any_changed = false;

        while (true) {
            const range = self.renderRange(self.scroll_top, self.viewport_height);
            if (range.start >= range.end) break;
            const can_measure_rows = self.canMeasureRows();
            measurements.clearRetainingCapacity();
            var did_change = false;

            var index = range.start;
            while (index < range.end and index < self.items.items.len) : (index += 1) {
                const element = self.items.items[index].element;

                if (self.delegate.dynamicHeight(element)) |new_size| {
                    const previous_size = self.range_map.sizeAt(@intCast(index));
                    if (index < self.items.items.len and self.items.items[index].element == element) {
                        self.items.items[index].last_dynamic_height_width = self.render_width;
                    }
                    if (new_size > 0) self.delegate.setDynamicHeight(element, new_size);
                    if (index >= self.items.items.len or self.items.items[index].element != element) continue;
                    if (new_size != previous_size) {
                        try self.range_map.splice(index, 1, &.{.{ .size = new_size }});
                        did_change = true;
                    }
                    continue;
                }

                if (!self.shouldProbeDynamicHeight(index)) continue;
                if (!can_measure_rows) continue;
                const previous_size = self.range_map.sizeAt(@intCast(index));
                if (self.renderedRow(index, element)) |node| {
                    var style = node.style();
                    style.height = null;
                    try node.setStyle(style);
                    try measurements.append(self.allocator, .{
                        .index = index,
                        .element = element,
                        .previous_size = previous_size,
                        .node = node,
                    });
                    continue;
                }

                if (hasRetainedMeasurement(retained.items, index, element)) continue;
                try retained.ensureUnusedCapacity(self.allocator, 1);
                const measurement = try self.createRetainedMeasurement(host, index, element);
                retained.appendAssumeCapacity(measurement);
                const retained_measurement = &retained.items[retained.items.len - 1];
                retained_measurement.rendered = true;
                try retained_measurement.renderer.render_element(
                    retained_measurement.renderer.context,
                    element,
                    index,
                    retained_measurement.template,
                    .{},
                );
                try measurements.append(self.allocator, .{
                    .index = index,
                    .element = element,
                    .previous_size = previous_size,
                    .node = retained_measurement.node,
                });
            }

            if (measurements.items.len > 0) {
                try window.ensureLayout();
                var heights: std.ArrayList(f64) = .empty;
                defer heights.deinit(self.allocator);
                try heights.ensureTotalCapacity(self.allocator, measurements.items.len);
                for (measurements.items) |measurement| {
                    if (self.dynamic_height_read_observer) |observer| observer.callback(observer.context);
                    heights.appendAssumeCapacity(measurement.node.boundingRect().h.toFloat());
                }
                for (measurements.items, heights.items) |measurement, measured| {
                    const size_changed = measured != measurement.previous_size;
                    if (!size_changed) {
                        var style = measurement.node.style();
                        style.height = .{ .cells = @floatCast(measured) };
                        try measurement.node.setStyle(style);
                    }
                    if (measurement.index >= self.items.items.len or
                        self.items.items[measurement.index].element != measurement.element) continue;
                    self.items.items[measurement.index].last_dynamic_height_width = self.render_width;
                    if (measured > 0) self.delegate.setDynamicHeight(measurement.element, measured);
                    if (measurement.index >= self.items.items.len or
                        self.items.items[measurement.index].element != measurement.element) continue;
                    if (size_changed) {
                        try self.range_map.splice(measurement.index, 1, &.{.{ .size = measured }});
                        did_change = true;
                    }
                }
            }

            if (!did_change) break;
            any_changed = true;
        }

        return any_changed;
    }

    fn promoteRetainedMeasurements(
        self: *ListView,
        host: *ui.RowHost,
        retained: *std.ArrayList(RetainedMeasurement),
    ) !void {
        var i: usize = 0;
        while (i < retained.items.len) {
            const measurement = retained.items[i];
            if (measurement.index >= self.items.items.len or
                self.items.items[measurement.index].element != measurement.element)
            {
                i += 1;
                continue;
            }
            var placement: ?ui.RowPlacement = null;
            for (self.dom_placements.items) |candidate| {
                if (candidate.index == measurement.index and
                    candidate.element == measurement.element and
                    candidate.template_id == measurement.template_id)
                {
                    placement = candidate;
                    break;
                }
            }
            const p = placement orelse {
                i += 1;
                continue;
            };
            if (self.renderedRow(measurement.index, measurement.element) != null) {
                i += 1;
                continue;
            }

            var style = measurement.node.style();
            style.position = .absolute;
            style.left = .{ .cells = 0 };
            style.top = .{ .cells = @floatCast(p.top) };
            style.width = .{ .cells = @floatFromInt(host.scroll_view.viewportWidth()) };
            style.height = .{ .cells = @floatCast(p.height) };
            style.overflow = .hidden;
            try measurement.node.setStyle(style);
            try setRowIndex(measurement.node, measurement.index);
            try host.rows.append(host.allocator, .{
                .index = measurement.index,
                .element = measurement.element,
                .node = measurement.node,
                .template = measurement.template,
                .template_id = measurement.template_id,
                .top = p.top,
                .height = p.height,
            });
            _ = retained.swapRemove(i);
        }
    }

    fn domRowsMatchPlacements(self: *const ListView, host: *const ui.RowHost) bool {
        if (host.content_height != self.scrollHeight()) return false;
        if (host.rows.items.len != self.dom_placements.items.len) return false;
        for (self.dom_placements.items) |placement| {
            var found = false;
            for (host.rows.items) |row| {
                if (row.index != placement.index) continue;
                if (row.element != placement.element or
                    row.template_id != placement.template_id or
                    row.top != placement.top or
                    row.height != placement.height) return false;
                found = true;
                break;
            }
            if (!found) return false;
        }
        return true;
    }
};
