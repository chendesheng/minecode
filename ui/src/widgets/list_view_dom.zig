//! Retained, virtualized DOM row host for list/tree views.
//!
//! Browser lists insert one DOM row per visible item inside a scrollable
//! container and recycle those rows while the window moves
//! (`src/vs/base/browser/ui/list/listView.ts`). Terminal ports have the same
//! row geometry, but the cell-grid views used to paint rows directly. This
//! host gives them the browser shape:
//!
//! - a `ScrollView` owns the clipped viewport, content box and scrollbar;
//! - only the rows passed in the current window are materialized; rows that
//!   leave the window are disposed and their nodes detached;
//! - the same absolute row index keeps its template and node while it stays
//!   visible, so a one-row scroll creates exactly one row and disposes one;
//! - sticky rows live in a separate overlay above the scrolling content;
//! - rendering consumes already-updated view state (selection, focus, hover);
//!   it does not discover it.
//!
//! Rows are placed with explicit content coordinates so callers with variable
//! row heights (the Extensions list uses three cells per row) keep their own
//! range map. The host does not measure text: terminal rows are whole cells.
//!
//! The document owns all nodes. `deinit` releases templates and row state but
//! does not destroy nodes; call `destroy` first while the document is alive
//! (or drop the whole document, as a view rebuilding from `Document.clear`
//! does).

const std = @import("std");
const dom = @import("../dom/dom.zig");
const style = @import("../style/style.zig");
const scroll_view = @import("scroll_view.zig");

pub const Element = *const anyopaque;

/// Row paint state, matching the browser `IListRenderer` details the terminal
/// list contract exposes (`list.Row`).
pub const RowDetails = struct {
    selected: bool = false,
    focused: bool = false,
    hovered: bool = false,
    list_hovered: bool = false,
    render_indent_guides: bool = false,
    sticky: bool = false,
    sticky_focused: bool = false,
    sticky_hovered: bool = false,
    sticky_last: bool = false,
    sticky_index: ?usize = null,
    /// The row matches the active tree find pattern; `find_current` is the
    /// focused match (the terminal counterpart of the find-match decoration).
    find_match: bool = false,
    find_current: bool = false,
};

/// Port of `IListRenderer` for DOM rows. `render_template` builds the row
/// structure once per live row; `render_element` updates it for an item.
pub const Renderer = struct {
    context: *anyopaque,
    template_id: usize = 0,
    /// Optional class added to every row created by this renderer. Upstream
    /// `IListRenderer.rowClassName`; terminal classes are style-table ids.
    row_class: ?u16 = null,
    render_template: *const fn (context: *anyopaque, container: *dom.Node) anyerror!*anyopaque,
    render_element: *const fn (
        context: *anyopaque,
        element: Element,
        index: usize,
        template: *anyopaque,
        details: RowDetails,
    ) anyerror!void,
    dispose_element: ?*const fn (context: *anyopaque, element: Element, index: usize, template: *anyopaque) void = null,
    dispose_template: ?*const fn (context: *anyopaque, template: *anyopaque) void = null,
};

/// One visible row in content coordinates. `template_id` follows the owning
/// list delegate's `get_template_id`; rows whose template id changes are
/// disposed and rebuilt with that template.
pub const Placement = struct {
    index: usize,
    element: Element,
    top: f64,
    height: f64 = 1,
    template_id: usize = 0,
};

/// Terminal counterpart of reading an unconstrained row's `fit-content`
/// width. The row host first switches every measured row to its natural
/// layout style, then asks the resolver for cell widths. Returning `null`
/// falls back to the row's laid-out content box.
pub const WidthResolver = struct {
    context: *anyopaque,
    resolve: *const fn (context: *anyopaque, element: Element) ?usize,
};

/// Selection/focus/hover state shared by every row of one render.
pub const Selection = struct {
    /// Legacy single selected index. Multi-selection callers also populate
    /// `selected_indexes`; membership checks consider both.
    selected: ?usize = null,
    selected_indexes: []const usize = &.{},
    /// When true, `selected_indexes` is strictly ascending and binary-searched.
    selected_indexes_sorted: bool = false,
    /// Class toggled on rows that belong to `selected_indexes`. Zero leaves
    /// the row classes untouched, preserving callers that only consume
    /// `RowDetails.selected`.
    selected_row_class: ?u16 = null,
    focused: bool = false,
    hovered: ?usize = null,
    list_hovered: bool = false,
    render_indent_guides: bool = false,
    find_matches: []const usize = &.{},
    find_current: ?usize = null,
};

/// One sticky-scroll row, positioned in viewport coordinates.
pub const StickyRow = struct {
    index: usize,
    element: Element,
    top: f64,
    height: f64 = 1,
    template_id: usize = 0,
    focused: bool = false,
    hovered: bool = false,
    list_hovered: bool = false,
    render_indent_guides: bool = false,
    last: bool = false,
};

pub const Options = struct {
    left: f64 = 0,
    top: f64 = 0,
    width: usize,
    height: usize,
    content_height: f64,
    initial_scroll: usize = 0,
    /// Full horizontal content extent in cells. Zero means the viewport.
    content_width: usize = 0,
    /// Enables horizontal scrolling rows and an auto horizontal scrollbar.
    horizontal_scrolling: bool = false,
    initial_scroll_left: usize = 0,
    /// Class applied to every row node (`monaco-list-row` in the workbench).
    row_class: ?u16 = null,
    background: ?style.Color = null,
    track_color: ?style.Color = null,
    thumb_color: style.Color = scroll_view.default_thumb_color,
    thumb_hover_color: ?style.Color = null,
    thumb_active_color: ?style.Color = null,
    scrollbar: bool = true,
    round_thumb: bool = false,
    vertical_visibility: scroll_view.ScrollbarVisibility = .auto,
    horizontal_visibility: scroll_view.ScrollbarVisibility = .auto,
    handle_scrollbar: bool = true,
    /// Lists whose owning widget routes wheel input turn this off to avoid a
    /// second, unmirrored scroll offset inside the row host.
    handle_mouse_wheel: bool = true,
    always_consume_mouse_wheel: bool = false,
    wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
    wheel_scroll_scale: f64 = 3,
    scroll_predominant_axis: bool = false,
    /// Upstream `ScrollableElement.options.scrollByPage` for scrollbar track
    /// presses.
    scroll_by_page: bool = false,
    /// Called after user-driven wheel or scrollbar scrolling, so the owner can
    /// mirror the viewport offset into its model.
    on_scroll: ?scroll_view.ScrollCallback = null,
    /// Maximum released row nodes/templates kept for same-template reuse.
    /// Zero preserves the historical dispose-on-leave behavior.
    row_cache_limit: usize = 0,
};

const Row = struct {
    index: usize,
    element: Element,
    node: *dom.Node,
    template: *anyopaque,
    template_id: usize,
    top: f64,
    height: f64,
    width: usize = 0,
};

pub const RowHost = struct {
    allocator: std.mem.Allocator,
    doc: *dom.Document,
    parent: *dom.Node,
    /// One template per registered renderer. Lookup follows the owning list
    /// delegate's template id; duplicate ids keep the last registration, like
    /// the upstream renderer map.
    renderers: std.ArrayList(Renderer),
    scroll_view: scroll_view.ScrollView = undefined,
    root: ?*dom.Node = null,
    sticky_root: ?*dom.Node = null,
    sticky_root_width: usize = 0,
    sticky_root_height: f64 = -1,
    rows: std.ArrayList(Row),
    row_pool: std.ArrayList(Row),
    sticky_rows: std.ArrayList(Row),
    build_width: usize = 0,
    build_height: usize = 0,
    build_left: f64 = 0,
    build_top: f64 = 0,
    build_content_height: f64 = 0,
    build_content_width: usize = 0,
    build_horizontal_scrolling: bool = false,
    build_bar: bool = false,
    build_background: ?style.Color = null,
    build_track_color: ?style.Color = null,
    build_thumb_color: style.Color = scroll_view.default_thumb_color,
    build_scrollbar: bool = true,
    build_handle_mouse_wheel: bool = true,
    content_height: f64 = 0,
    options: Options,

    /// Creates the host. Its DOM subtree and `ScrollView` are built on the
    /// first render, once the host lives at its caller-owned address, so the
    /// scroll view's captured `self` pointer stays valid. The host must not
    /// outlive the document; call `deinit` (after `destroy` when the document
    /// is still alive) before dropping it.
    pub fn init(
        allocator: std.mem.Allocator,
        doc: *dom.Document,
        parent: *dom.Node,
        renderer: Renderer,
        options: Options,
    ) !RowHost {
        var host = RowHost{
            .allocator = allocator,
            .doc = doc,
            .parent = parent,
            .renderers = .empty,
            .rows = .empty,
            .row_pool = .empty,
            .sticky_rows = .empty,
            .content_height = options.content_height,
            .options = options,
        };
        errdefer {
            host.destroy();
            host.renderers.deinit(host.allocator);
            host.rows.deinit(host.allocator);
            host.row_pool.deinit(host.allocator);
            host.sticky_rows.deinit(host.allocator);
        }
        try host.renderers.append(host.allocator, renderer);
        // The scroll view listeners capture `&host.scroll_view`; build the
        // DOM subtree on the first render after the host has reached its
        // caller-owned address so those listeners never reference the
        // temporary return value.
        return host;
    }

    /// Replaces the renderer table. Existing rows keep their template and
    /// node until the next `render` compares its placement template id.
    pub fn setRenderers(self: *RowHost, renderers: []const Renderer) !void {
        if (renderersEqual(self.renderers.items, renderers)) return;
        self.clearRowPool();
        self.renderers.clearRetainingCapacity();
        try self.renderers.appendSlice(self.allocator, renderers);
    }

    fn renderersEqual(a: []const Renderer, b: []const Renderer) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| {
            if (left.context != right.context or
                left.template_id != right.template_id or
                left.row_class != right.row_class or
                left.render_template != right.render_template or
                left.render_element != right.render_element or
                left.dispose_element != right.dispose_element or
                left.dispose_template != right.dispose_template) return false;
        }
        return true;
    }

    fn rendererFor(self: *const RowHost, template_id: usize) ?Renderer {
        var found: ?Renderer = null;
        for (self.renderers.items) |renderer| {
            if (renderer.template_id == template_id) found = renderer;
        }
        return found;
    }

    /// Disposes row templates and frees the host's row state. Document nodes
    /// are not touched: the caller may be rebuilding from `Document.clear`.
    pub fn deinit(self: *RowHost) void {
        self.clearRowPool();
        self.disposeTemplates();
        self.renderers.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.row_pool.deinit(self.allocator);
        self.sticky_rows.deinit(self.allocator);
    }

    /// Disposes templates and detaches the host's node subtree. Only valid
    /// while the document still owns those nodes.
    pub fn destroy(self: *RowHost) void {
        self.clearRowPool();
        self.disposeTemplates();
        if (self.root) |root| root.remove();
        self.root = null;
        self.sticky_root = null;
    }

    fn clearRowPool(self: *RowHost) void {
        for (self.row_pool.items) |*row| {
            if (self.rendererFor(row.template_id)) |renderer| {
                if (renderer.dispose_template) |dispose|
                    dispose(renderer.context, row.template);
            }
            row.node.release();
        }
        self.row_pool.clearRetainingCapacity();
    }

    fn takePooledRow(self: *RowHost, template_id: usize) ?Row {
        var i: usize = 0;
        while (i < self.row_pool.items.len) : (i += 1) {
            if (self.row_pool.items[i].template_id == template_id)
                return self.row_pool.swapRemove(i);
        }
        return null;
    }

    fn releaseRow(self: *RowHost, row: *const Row) void {
        const renderer = self.rendererFor(row.template_id) orelse return;
        if (renderer.dispose_element) |dispose|
            dispose(renderer.context, row.element, row.index, row.template);
        if (self.options.row_cache_limit > 0 and self.row_pool.items.len < self.options.row_cache_limit) {
            _ = row.node.retain();
            row.node.remove();
            self.row_pool.append(self.allocator, .{
                .index = 0,
                .element = row.element,
                .node = row.node,
                .template = row.template,
                .template_id = row.template_id,
                .top = 0,
                .height = 0,
            }) catch {
                if (renderer.dispose_template) |dispose|
                    dispose(renderer.context, row.template);
                row.node.release();
            };
            return;
        }
        if (renderer.dispose_template) |dispose|
            dispose(renderer.context, row.template);
        row.node.remove();
    }

    fn disposeRow(self: *RowHost, row: *const Row) void {
        const renderer = self.rendererFor(row.template_id) orelse return;
        if (renderer.dispose_element) |dispose|
            dispose(renderer.context, row.element, row.index, row.template);
        if (renderer.dispose_template) |dispose|
            dispose(renderer.context, row.template);
    }

    fn disposeTemplates(self: *RowHost) void {
        for (self.rows.items) |*row| self.disposeRow(row);
        self.rows.clearRetainingCapacity();
        for (self.sticky_rows.items) |*row| self.disposeRow(row);
        self.sticky_rows.clearRetainingCapacity();
    }

    fn rebuild(self: *RowHost) !void {
        self.disposeTemplates();
        if (self.root) |root| root.remove();
        self.root = null;
        self.sticky_root = null;

        const options = self.options;
        const root = try self.doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatCast(options.left) },
            .top = .{ .cells = @floatCast(options.top) },
            .width = .{ .cells = @floatFromInt(options.width) },
            .height = .{ .cells = @floatFromInt(options.height) },
            .background = options.background,
        });
        _ = try self.parent.appendChild(root);
        self.root = root;
        try self.scroll_view.init(self.doc, root, .{
            .width = options.width,
            .height = options.height,
            .content_width = options.content_width,
            .content_height = @max(1, uiRowCount(self.content_height)),
            .initial_scroll = options.initial_scroll,
            .initial_scroll_left = options.initial_scroll_left,
            .scrollbar = options.scrollbar,
            .round_thumb = options.round_thumb,
            .horizontal_scrollbar = options.horizontal_scrolling,
            .background = options.background,
            .track_color = options.track_color,
            .thumb_color = options.thumb_color,
            .thumb_hover_color = options.thumb_hover_color,
            .thumb_active_color = options.thumb_active_color,
            .vertical_visibility = options.vertical_visibility,
            .horizontal_visibility = options.horizontal_visibility,
            .handle_scrollbar = options.handle_scrollbar,
            .handle_mouse_wheel = options.handle_mouse_wheel,
            .always_consume_mouse_wheel = options.always_consume_mouse_wheel,
            .scroll_by_page = options.scroll_by_page,
            .wheel_scroll_sensitivity = options.wheel_scroll_sensitivity,
            .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
            .wheel_scroll_scale = options.wheel_scroll_scale,
            .scroll_predominant_axis = options.scroll_predominant_axis,
            .on_scroll = options.on_scroll,
        });
        self.build_width = options.width;
        self.build_height = options.height;
        self.build_left = options.left;
        self.build_top = options.top;
        self.build_content_height = self.content_height;
        self.build_content_width = options.content_width;
        self.build_horizontal_scrolling = options.horizontal_scrolling;
        self.build_bar = self.scroll_view.hasVerticalScrollbar();
        self.build_background = options.background;
        self.build_track_color = options.track_color;
        self.build_thumb_color = options.thumb_color;
        self.build_scrollbar = options.scrollbar;
        self.build_handle_mouse_wheel = options.handle_mouse_wheel;
    }

    fn ensureGeometry(self: *RowHost) !void {
        const options = self.options;
        const content_rows = uiRowCount(self.content_height);
        const content_cols = if (options.horizontal_scrolling) options.content_width else 0;
        var want_vertical = options.scrollbar and content_rows > options.height;
        var want_horizontal = options.horizontal_scrolling and content_cols > options.width;
        var viewport_width = options.width;
        var viewport_height = options.height;
        for (0..2) |_| {
            viewport_width = options.width -|
                (if (want_vertical) self.scroll_view.scrollbar_width else 0);
            viewport_height = options.height -|
                (if (want_horizontal) self.scroll_view.horizontal_scrollbar_height else 0);
            want_vertical = options.scrollbar and content_rows > viewport_height;
            want_horizontal = options.horizontal_scrolling and content_cols > viewport_width;
        }
        // Replacing the wheel listener is the only option that cannot be
        // applied to the existing scroll view. Geometry, colors and the
        // scrollbar toggle reflow the same root so visible row nodes and
        // renderer templates survive a resize.
        if (self.root == null or options.handle_mouse_wheel != self.build_handle_mouse_wheel) {
            try self.rebuild();
            return;
        }
        if (options.width != self.build_width or
            options.height != self.build_height or
            options.left != self.build_left or
            options.top != self.build_top)
        {
            if (self.root) |root| {
                var root_style = root.style();
                root_style.left = .{ .cells = @floatCast(options.left) };
                root_style.top = .{ .cells = @floatCast(options.top) };
                root_style.width = .{ .cells = @floatFromInt(options.width) };
                root_style.height = .{ .cells = @floatFromInt(options.height) };
                try root.setStyle(root_style);
            }
            self.scroll_view.setViewportRect(0, 0, options.width, options.height);
            self.build_width = options.width;
            self.build_height = options.height;
            self.build_left = options.left;
            self.build_top = options.top;
        }
        try self.scroll_view.setVerticalScrollbar(want_vertical, options.track_color, options.thumb_color);
        try self.scroll_view.setHorizontalScrollbar(want_horizontal, options.track_color, options.thumb_color);
        self.scroll_view.setScrollbarColors(options.track_color, options.thumb_color, options.thumb_hover_color, options.thumb_active_color);
        self.scroll_view.setVisibility(options.vertical_visibility, options.horizontal_visibility);
        self.scroll_view.round_thumb = options.round_thumb;
        self.scroll_view.wheel_scroll_sensitivity = options.wheel_scroll_sensitivity;
        self.scroll_view.fast_scroll_sensitivity = options.fast_scroll_sensitivity;
        self.scroll_view.wheel_scroll_scale = options.wheel_scroll_scale;
        self.scroll_view.scroll_predominant_axis = options.scroll_predominant_axis;
        self.scroll_view.handle_scrollbar = options.handle_scrollbar;
        self.scroll_view.always_consume_mouse_wheel = options.always_consume_mouse_wheel;
        if (!std.meta.eql(options.background, self.build_background)) {
            var root_style = self.root.?.style();
            root_style.background = options.background;
            try self.root.?.setStyle(root_style);
        }
        const desired_content_width = if (options.horizontal_scrolling)
            @max(options.content_width, self.scroll_view.viewportWidth())
        else
            self.scroll_view.viewportWidth();
        if (content_rows != self.scroll_view.content_height or
            desired_content_width != self.scroll_view.contentExtentWidth())
        {
            self.scroll_view.setContentSize(desired_content_width, content_rows);
        }
        self.build_width = options.width;
        self.build_height = options.height;
        self.build_left = options.left;
        self.build_top = options.top;
        self.build_content_height = self.content_height;
        self.build_content_width = options.content_width;
        self.build_horizontal_scrolling = options.horizontal_scrolling;
        self.build_bar = self.scroll_view.hasVerticalScrollbar();
        self.build_background = options.background;
        self.build_track_color = options.track_color;
        self.build_thumb_color = options.thumb_color;
        self.build_scrollbar = options.scrollbar;
        self.build_handle_mouse_wheel = options.handle_mouse_wheel;
        self.scroll_view.on_scroll = options.on_scroll;
        self.scroll_view.scroll_by_page = options.scroll_by_page;
    }

    /// Content width available to rows: viewport width minus the scrollbar.
    pub fn contentWidth(self: *const RowHost) usize {
        return self.scroll_view.viewportWidth();
    }

    /// Full horizontal content extent. Zero-width callers keep the historical
    /// viewport-width extent.
    pub fn contentExtentWidth(self: *const RowHost) usize {
        return self.scroll_view.contentExtentWidth();
    }

    pub fn scrollLeft(self: *const RowHost) usize {
        return self.scroll_view.scrollLeft();
    }

    /// Measures rows after switching every row in the batch to the terminal
    /// equivalent of `width: fit-content`: an in-flow inline block whose
    /// width is its natural max-content width. All rows enter that state
    /// before any width is read and are restored afterwards.
    pub fn measureRowWidths(
        self: *RowHost,
        nodes: []const *dom.Node,
        elements: []const Element,
        widths: []usize,
        resolver: ?WidthResolver,
    ) !void {
        if (nodes.len == 0) return;
        if (nodes.len != elements.len or nodes.len != widths.len) return error.InvalidWidthMeasurement;
        const window = self.doc.defaultView() orelse return error.NoWindow;
        const saved = try self.allocator.alloc(style.Style, nodes.len);
        defer self.allocator.free(saved);
        var applied: usize = 0;
        var restored = false;
        errdefer if (!restored) {
            for (nodes[0..applied], 0..) |node, index| {
                node.setStyle(saved[index]) catch {};
            }
        };
        for (nodes, 0..) |node, index| {
            const original = node.style();
            saved[index] = original;
            var measuring = original;
            measuring.width = .auto;
            measuring.position = .relative;
            measuring.display = .inline_block;
            try node.setStyle(measuring);
            applied += 1;
        }

        const unresolved = try self.allocator.alloc(bool, nodes.len);
        defer self.allocator.free(unresolved);
        var needs_layout = false;
        if (resolver) |provider| {
            for (elements, 0..) |element, index| {
                if (provider.resolve(provider.context, element)) |width| {
                    widths[index] = width;
                    unresolved[index] = false;
                } else {
                    widths[index] = 0;
                    unresolved[index] = true;
                    needs_layout = true;
                }
            }
        } else {
            @memset(unresolved, true);
            needs_layout = true;
        }
        if (needs_layout) {
            try window.ensureLayout();
            for (nodes, 0..) |node, index| {
                if (!unresolved[index]) continue;
                widths[index] = node.boundingRect().w.snap();
            }
        }
        for (nodes, 0..) |node, index| {
            node.setStyle(saved[index]) catch {};
        }
        restored = true;
    }

    /// Number of materialized scrolling rows. Tests use it to assert pooling.
    pub fn rowCount(self: *const RowHost) usize {
        return self.rows.items.len;
    }

    /// Number of materialized sticky rows.
    pub fn stickyRowCount(self: *const RowHost) usize {
        return self.sticky_rows.items.len;
    }

    pub fn scrollTop(self: *const RowHost) usize {
        return self.scroll_view.scrollTop();
    }

    /// Publishes the current visible window. `placements` must be ordered by
    /// index and contain exactly the rows that intersect the viewport.
    pub fn render(
        self: *RowHost,
        content_height: f64,
        scroll_top: usize,
        placements: []const Placement,
        selection: Selection,
    ) !void {
        return self.renderInternal(content_height, scroll_top, placements, selection, true);
    }

    /// Reconciles the same plane without re-rendering existing rows. Used when
    /// a caller supplies a narrower previous render range whose estimated
    /// complement contains rows that are already materialized.
    pub fn renderPreservingExistingRows(
        self: *RowHost,
        content_height: f64,
        scroll_top: usize,
        placements: []const Placement,
        selection: Selection,
    ) !void {
        return self.renderInternal(content_height, scroll_top, placements, selection, false);
    }

    fn renderInternal(
        self: *RowHost,
        content_height: f64,
        scroll_top: usize,
        placements: []const Placement,
        selection: Selection,
        rerender_existing: bool,
    ) !void {
        self.content_height = content_height;
        if (self.options.row_cache_limit == 0) self.clearRowPool();
        try self.ensureGeometry();
        const scroll = @min(scroll_top, self.scroll_view.maxScroll());
        _ = self.scroll_view.scrollTo(scroll);
        const content_width = self.rowWidth();

        // Drop row nodes that left the window, whose element changed, or
        // whose delegate template id changed; rows that stay visible keep
        // their template and node.
        var pool_index: usize = 0;
        while (pool_index < self.rows.items.len) {
            const row = self.rows.items[pool_index];
            const placement = placementFor(placements, row.index);
            if (placement == null or placement.?.element != row.element or placement.?.template_id != row.template_id) {
                self.releaseRow(&row);
                _ = self.rows.swapRemove(pool_index);
                continue;
            }
            pool_index += 1;
        }

        for (placements) |placement| {
            const renderer = self.rendererFor(placement.template_id) orelse return error.NoRendererForTemplate;
            var existing: ?*Row = null;
            for (self.rows.items) |*row| {
                if (row.index == placement.index and row.element == placement.element and row.template_id == placement.template_id) {
                    existing = row;
                    break;
                }
            }
            var row_node: *dom.Node = undefined;
            var template: *anyopaque = undefined;
            var render_row = false;
            if (existing) |row| {
                if (row.top != placement.top or row.height != placement.height or row.width != content_width) {
                    row.top = placement.top;
                    row.height = placement.height;
                    row.width = content_width;
                    try row.node.setStyle(rowStyle(row.top, row.height, content_width));
                }
                row_node = row.node;
                template = row.template;
            } else {
                render_row = true;
                if (self.takePooledRow(placement.template_id)) |pooled| {
                    row_node = pooled.node;
                    template = pooled.template;
                    row_node.removeAttribute("data-sticky-index");
                    try row_node.setStyle(rowStyle(placement.top, placement.height, content_width));
                    try self.rows.append(self.allocator, .{
                        .index = placement.index,
                        .element = placement.element,
                        .node = row_node,
                        .template = template,
                        .template_id = placement.template_id,
                        .top = placement.top,
                        .height = placement.height,
                        .width = content_width,
                    });
                    _ = try self.scroll_view.contentNode().appendChild(row_node);
                    row_node.release();
                } else {
                    row_node = try self.doc.createElement(.div);
                    if (self.options.row_class) |class| try row_node.addClass(class);
                    if (renderer.row_class) |class| try row_node.addClass(class);
                    try row_node.setStyle(rowStyle(placement.top, placement.height, content_width));
                    template = try renderer.render_template(renderer.context, row_node);
                    try self.rows.append(self.allocator, .{
                        .index = placement.index,
                        .element = placement.element,
                        .node = row_node,
                        .template = template,
                        .template_id = placement.template_id,
                        .top = placement.top,
                        .height = placement.height,
                        .width = content_width,
                    });
                    _ = try self.scroll_view.contentNode().appendChild(row_node);
                }
            }
            var index_buffer: [32]u8 = undefined;
            const index_text = std.fmt.bufPrint(&index_buffer, "{d}", .{placement.index}) catch unreachable;
            if (!std.mem.eql(u8, row_node.getAttribute("data-index") orelse "", index_text))
                try row_node.setAttribute("data-index", index_text);
            if (rerender_existing or render_row) {
                try renderer.render_element(
                    renderer.context,
                    placement.element,
                    placement.index,
                    template,
                    detailsFor(selection, placement.index),
                );
            }
            if (selection.selected_row_class) |class| {
                if (isSelected(selection, placement.index)) {
                    try row_node.addClass(class);
                } else {
                    row_node.removeClass(class);
                }
            }
        }
    }

    fn rowWidth(self: *const RowHost) usize {
        return if (self.options.horizontal_scrolling)
            self.scroll_view.contentExtentWidth()
        else
            self.scroll_view.viewportWidth();
    }

    /// Rebuilds the sticky overlay above the scrolling content. Pass an empty
    /// slice to remove the overlay.
    pub fn renderSticky(self: *RowHost, sticky: []const StickyRow) !void {
        if (sticky.len == 0) {
            if (self.sticky_root) |root| {
                for (self.sticky_rows.items) |*row| self.releaseRow(row);
                self.sticky_rows.clearRetainingCapacity();
                root.remove();
                self.sticky_root = null;
                self.sticky_root_width = 0;
                self.sticky_root_height = -1;
            }
            return;
        }
        if (self.root == null) return error.NotInitialized;
        const viewport_width = self.scroll_view.viewportWidth();
        if (self.sticky_root == null) {
            const overlay = try self.doc.createElement(.div);
            try overlay.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(viewport_width) },
                .height = .{ .cells = 0 },
                .overflow = .hidden,
            });
            _ = try self.root.?.appendChild(overlay);
            self.sticky_root = overlay;
            self.sticky_root_width = viewport_width;
            self.sticky_root_height = 0;
        }
        // Upstream sizes the sticky container to the last pinned row
        // (`StickyScrollController.getRootHeight`) so it never extends over the
        // rows below and steals their pointer hits.
        var overlay_height: f64 = 0;
        for (sticky) |row| overlay_height = @max(overlay_height, row.top + row.height);
        if (self.sticky_root_width != viewport_width or self.sticky_root_height != overlay_height) {
            self.sticky_root_width = viewport_width;
            self.sticky_root_height = overlay_height;
            try self.sticky_root.?.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(viewport_width) },
                .height = .{ .cells = @floatCast(overlay_height) },
                .overflow = .hidden,
            });
        }

        // Keep sticky nodes for the same row index/element; evicted sticky rows
        // are recycled into `row_pool` rather than destroyed and re-created.
        var i: usize = 0;
        while (i < self.sticky_rows.items.len) {
            const row = self.sticky_rows.items[i];
            const wanted = stickyFor(sticky, row.index) orelse {
                self.releaseRow(&row);
                _ = self.sticky_rows.swapRemove(i);
                continue;
            };
            if (wanted.element != row.element or wanted.template_id != row.template_id) {
                self.releaseRow(&row);
                _ = self.sticky_rows.swapRemove(i);
                continue;
            }
            i += 1;
        }
        for (sticky, 0..) |wanted, sticky_index| {
            const renderer = self.rendererFor(wanted.template_id) orelse return error.NoRendererForTemplate;
            var existing: ?*Row = null;
            for (self.sticky_rows.items) |*row| {
                if (row.index == wanted.index and row.element == wanted.element and row.template_id == wanted.template_id) {
                    existing = row;
                    break;
                }
            }
            var row_node: *dom.Node = undefined;
            var template: *anyopaque = undefined;
            if (existing) |row| {
                if (row.top != wanted.top or row.height != wanted.height or row.width != viewport_width) {
                    row.top = wanted.top;
                    row.height = wanted.height;
                    row.width = viewport_width;
                    try row.node.setStyle(rowStyle(row.top, row.height, viewport_width));
                }
                row_node = row.node;
                template = row.template;
            } else if (self.takePooledRow(wanted.template_id)) |pooled| {
                row_node = pooled.node;
                template = pooled.template;
                if (self.options.row_class) |class| try row_node.addClass(class);
                try row_node.setStyle(rowStyle(wanted.top, wanted.height, viewport_width));
                try self.sticky_rows.append(self.allocator, .{
                    .index = wanted.index,
                    .element = wanted.element,
                    .node = row_node,
                    .template = template,
                    .template_id = wanted.template_id,
                    .top = wanted.top,
                    .height = wanted.height,
                    .width = viewport_width,
                });
                _ = try self.sticky_root.?.appendChild(row_node);
                row_node.release();
            } else {
                row_node = try self.doc.createElement(.div);
                if (self.options.row_class) |class| try row_node.addClass(class);
                if (renderer.row_class) |class| try row_node.addClass(class);
                try row_node.setStyle(rowStyle(wanted.top, wanted.height, viewport_width));
                template = try renderer.render_template(renderer.context, row_node);
                try self.sticky_rows.append(self.allocator, .{
                    .index = wanted.index,
                    .element = wanted.element,
                    .node = row_node,
                    .template = template,
                    .template_id = wanted.template_id,
                    .top = wanted.top,
                    .height = wanted.height,
                    .width = viewport_width,
                });
                _ = try self.sticky_root.?.appendChild(row_node);
            }
            try renderer.render_element(
                renderer.context,
                wanted.element,
                wanted.index,
                template,
                .{
                    .focused = false,
                    .hovered = wanted.hovered,
                    .list_hovered = wanted.list_hovered,
                    .render_indent_guides = wanted.render_indent_guides,
                    .sticky = true,
                    .sticky_focused = wanted.focused,
                    .sticky_hovered = wanted.hovered,
                    .sticky_last = wanted.last,
                    .sticky_index = sticky_index,
                },
            );
            var index_buffer: [32]u8 = undefined;
            const index_text = std.fmt.bufPrint(&index_buffer, "{d}", .{wanted.index}) catch unreachable;
            if (!std.mem.eql(u8, row_node.getAttribute("data-index") orelse "", index_text))
                try row_node.setAttribute("data-index", index_text);
            var sticky_buffer: [32]u8 = undefined;
            const sticky_text = std.fmt.bufPrint(&sticky_buffer, "{d}", .{sticky_index}) catch unreachable;
            if (!std.mem.eql(u8, row_node.getAttribute("data-sticky-index") orelse "", sticky_text))
                try row_node.setAttribute("data-sticky-index", sticky_text);
        }
    }
};

fn rowStyle(top: f64, height: f64, width: usize) style.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatCast(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatCast(height) },
        .overflow = .hidden,
    };
}

fn containsSorted(sorted: []const usize, target: usize) bool {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] == target) return true;
        if (sorted[mid] < target) lo = mid + 1 else hi = mid;
    }
    return false;
}

fn detailsFor(selection: Selection, index: usize) RowDetails {
    return .{
        .selected = isSelected(selection, index),
        .focused = selection.focused,
        .hovered = selection.hovered != null and selection.hovered.? == index,
        .list_hovered = selection.list_hovered,
        .render_indent_guides = selection.render_indent_guides,
        .find_match = containsSorted(selection.find_matches, index),
        .find_current = selection.find_current != null and selection.find_current.? == index,
    };
}

fn isSelected(selection: Selection, index: usize) bool {
    if (selection.selected) |selected| {
        if (selected == index) return true;
    }
    if (selection.selected_indexes_sorted and selection.selected_indexes.len > 8) {
        return containsSorted(selection.selected_indexes, index);
    }
    for (selection.selected_indexes) |selected| {
        if (selected == index) return true;
    }
    return false;
}

fn placementFor(placements: []const Placement, index: usize) ?Placement {
    // `placements` is ordered ascending by `index` (`render` contract).
    var lo: usize = 0;
    var hi: usize = placements.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (placements[mid].index == index) return placements[mid];
        if (placements[mid].index < index) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn stickyFor(sticky: []const StickyRow, index: usize) ?StickyRow {
    for (sticky) |row| {
        if (row.index == index) return row;
    }
    return null;
}

fn uiRowCount(content_height: f64) usize {
    return @intFromFloat(@max(1, @ceil(content_height)));
}
