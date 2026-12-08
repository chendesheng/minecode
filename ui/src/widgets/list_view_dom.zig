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
};

/// Port of `IListRenderer` for DOM rows. `render_template` builds the row
/// structure once per live row; `render_element` updates it for an item.
pub const Renderer = struct {
    context: *anyopaque,
    template_id: usize = 0,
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

/// One visible row in content coordinates.
pub const Placement = struct {
    index: usize,
    element: Element,
    top: f64,
    height: f64 = 1,
};

/// Selection/focus/hover state shared by every row of one render.
pub const Selection = struct {
    selected: ?usize = null,
    focused: bool = false,
    hovered: ?usize = null,
    list_hovered: bool = false,
    render_indent_guides: bool = false,
};

/// One sticky-scroll row, positioned in viewport coordinates.
pub const StickyRow = struct {
    index: usize,
    element: Element,
    top: f64,
    height: f64 = 1,
    focused: bool = false,
    hovered: bool = false,
    last: bool = false,
};

pub const Options = struct {
    left: f64 = 0,
    top: f64 = 0,
    width: usize,
    height: usize,
    content_height: f64,
    initial_scroll: usize = 0,
    /// Class applied to every row node (`monaco-list-row` in the workbench).
    row_class: ?u16 = null,
    background: ?style.Color = null,
    track_color: ?style.Color = scroll_view.default_track_color,
    thumb_color: style.Color = scroll_view.default_thumb_color,
    scrollbar: bool = true,
};

const Row = struct {
    index: usize,
    element: Element,
    node: *dom.Node,
    template: *anyopaque,
    top: f64,
    height: f64,
};

pub const RowHost = struct {
    allocator: std.mem.Allocator,
    doc: *dom.Document,
    parent: *dom.Node,
    renderer: Renderer,
    scroll_view: scroll_view.ScrollView = undefined,
    root: ?*dom.Node = null,
    sticky_root: ?*dom.Node = null,
    rows: std.array_list.Managed(Row),
    sticky_rows: std.array_list.Managed(Row),
    build_width: usize = 0,
    build_height: usize = 0,
    build_left: f64 = 0,
    build_top: f64 = 0,
    build_content_height: f64 = 0,
    build_bar: bool = false,
    content_height: f64 = 0,
    options: Options,

    /// Creates the host and its scroll view under `parent`. The host must not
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
            .renderer = renderer,
            .rows = std.array_list.Managed(Row).init(allocator),
            .sticky_rows = std.array_list.Managed(Row).init(allocator),
            .content_height = options.content_height,
            .options = options,
        };
        errdefer {
            host.destroy();
            host.rows.deinit();
            host.sticky_rows.deinit();
        }
        try host.rebuild();
        return host;
    }

    /// Disposes row templates and frees the host's row state. Document nodes
    /// are not touched: the caller may be rebuilding from `Document.clear`.
    pub fn deinit(self: *RowHost) void {
        self.disposeTemplates();
        self.rows.deinit();
        self.sticky_rows.deinit();
    }

    /// Disposes templates and detaches the host's node subtree. Only valid
    /// while the document still owns those nodes.
    pub fn destroy(self: *RowHost) void {
        self.disposeTemplates();
        if (self.root) |root| root.remove();
        self.root = null;
        self.sticky_root = null;
    }

    fn disposeRow(self: *RowHost, row: *const Row) void {
        if (self.renderer.dispose_element) |dispose|
            dispose(self.renderer.context, row.element, row.index, row.template);
        if (self.renderer.dispose_template) |dispose|
            dispose(self.renderer.context, row.template);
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
            .content_height = @max(1, uiRowCount(self.content_height)),
            .initial_scroll = options.initial_scroll,
            .scrollbar = options.scrollbar,
            .background = options.background,
            .track_color = options.track_color,
            .thumb_color = options.thumb_color,
        });
        self.build_width = options.width;
        self.build_height = options.height;
        self.build_left = options.left;
        self.build_top = options.top;
        self.build_content_height = self.content_height;
        self.build_bar = self.scroll_view.hasVerticalScrollbar();
    }

    fn ensureGeometry(self: *RowHost) !void {
        const options = self.options;
        const bar = options.scrollbar and self.content_height > @as(f64, @floatFromInt(options.height));
        if (self.root == null or
            options.width != self.build_width or
            options.height != self.build_height or
            options.left != self.build_left or
            options.top != self.build_top or
            bar != self.build_bar)
        {
            try self.rebuild();
            return;
        }
        if (self.content_height != self.build_content_height) {
            self.scroll_view.setContentSize(self.scroll_view.viewportWidth(), uiRowCount(self.content_height));
            self.build_content_height = self.content_height;
        }
    }

    /// Content width available to rows: viewport width minus the scrollbar.
    pub fn contentWidth(self: *const RowHost) usize {
        return self.scroll_view.viewportWidth();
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
        self.content_height = content_height;
        try self.ensureGeometry();
        const scroll = @min(scroll_top, self.scroll_view.maxScroll());
        _ = self.scroll_view.scrollTo(scroll);
        const content_width = self.scroll_view.viewportWidth();

        // Drop row nodes that left the window or whose element changed; rows
        // that stay visible keep their template and node.
        var pool_index: usize = 0;
        while (pool_index < self.rows.items.len) {
            const row = self.rows.items[pool_index];
            const placement = placementFor(placements, row.index);
            if (placement == null or placement.?.element != row.element) {
                self.disposeRow(&row);
                row.node.remove();
                _ = self.rows.swapRemove(pool_index);
                continue;
            }
            pool_index += 1;
        }

        for (placements) |placement| {
            var existing: ?*Row = null;
            for (self.rows.items) |*row| {
                if (row.index == placement.index and row.element == placement.element) {
                    existing = row;
                    break;
                }
            }
            var row_node: *dom.Node = undefined;
            var template: *anyopaque = undefined;
            if (existing) |row| {
                row.top = placement.top;
                row.height = placement.height;
                try row.node.setStyle(rowStyle(row.top, row.height, content_width));
                row_node = row.node;
                template = row.template;
            } else {
                row_node = try self.doc.createElement(.div);
                if (self.options.row_class) |class| try row_node.addClass(class);
                try row_node.setStyle(rowStyle(placement.top, placement.height, content_width));
                template = try self.renderer.render_template(self.renderer.context, row_node);
                try self.rows.append(.{
                    .index = placement.index,
                    .element = placement.element,
                    .node = row_node,
                    .template = template,
                    .top = placement.top,
                    .height = placement.height,
                });
                _ = try self.scroll_view.contentNode().appendChild(row_node);
            }
            try self.renderer.render_element(
                self.renderer.context,
                placement.element,
                placement.index,
                template,
                detailsFor(selection, placement.index),
            );
        }
    }

    /// Rebuilds the sticky overlay above the scrolling content. Pass an empty
    /// slice to remove the overlay.
    pub fn renderSticky(self: *RowHost, sticky: []const StickyRow) !void {
        if (sticky.len == 0) {
            if (self.sticky_root) |root| {
                for (self.sticky_rows.items) |*row| self.disposeRow(row);
                self.sticky_rows.clearRetainingCapacity();
                root.remove();
                self.sticky_root = null;
            }
            return;
        }
        if (self.root == null) return error.NotInitialized;
        if (self.sticky_root == null) {
            const overlay = try self.doc.createElement(.div);
            try overlay.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(self.scroll_view.viewportWidth()) },
                .height = .{ .cells = @floatFromInt(self.options.height) },
                .overflow = .hidden,
            });
            _ = try self.root.?.appendChild(overlay);
            self.sticky_root = overlay;
        }
        try self.sticky_root.?.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(self.scroll_view.viewportWidth()) },
            .height = .{ .cells = @floatFromInt(self.options.height) },
            .overflow = .hidden,
        });

        // Keep sticky nodes for the same row index/element; the overlay only
        // holds a handful of rows, so a small linear scan matches the list's
        // own sticky behavior.
        var i: usize = 0;
        while (i < self.sticky_rows.items.len) {
            const row = self.sticky_rows.items[i];
            const wanted = stickyFor(sticky, row.index) orelse {
                self.disposeRow(&row);
                row.node.remove();
                _ = self.sticky_rows.swapRemove(i);
                continue;
            };
            if (wanted.element != row.element) {
                self.disposeRow(&row);
                row.node.remove();
                _ = self.sticky_rows.swapRemove(i);
                continue;
            }
            i += 1;
        }
        for (sticky, 0..) |wanted, sticky_index| {
            var existing: ?*Row = null;
            for (self.sticky_rows.items) |*row| {
                if (row.index == wanted.index and row.element == wanted.element) {
                    existing = row;
                    break;
                }
            }
            var row_node: *dom.Node = undefined;
            var template: *anyopaque = undefined;
            if (existing) |row| {
                row.top = wanted.top;
                row.height = wanted.height;
                try row.node.setStyle(rowStyle(row.top, row.height, self.scroll_view.viewportWidth()));
                row_node = row.node;
                template = row.template;
            } else {
                row_node = try self.doc.createElement(.div);
                if (self.options.row_class) |class| try row_node.addClass(class);
                try row_node.setStyle(rowStyle(wanted.top, wanted.height, self.scroll_view.viewportWidth()));
                template = try self.renderer.render_template(self.renderer.context, row_node);
                try self.sticky_rows.append(.{
                    .index = wanted.index,
                    .element = wanted.element,
                    .node = row_node,
                    .template = template,
                    .top = wanted.top,
                    .height = wanted.height,
                });
                _ = try self.sticky_root.?.appendChild(row_node);
            }
            try self.renderer.render_element(
                self.renderer.context,
                wanted.element,
                wanted.index,
                template,
                .{
                    .focused = wanted.focused,
                    .hovered = wanted.hovered,
                    .sticky = true,
                    .sticky_focused = wanted.focused,
                    .sticky_hovered = wanted.hovered,
                    .sticky_last = wanted.last,
                    .sticky_index = sticky_index,
                },
            );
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

fn detailsFor(selection: Selection, index: usize) RowDetails {
    return .{
        .selected = selection.selected != null and selection.selected.? == index,
        .focused = selection.focused,
        .hovered = selection.hovered != null and selection.hovered.? == index,
        .list_hovered = selection.list_hovered,
        .render_indent_guides = selection.render_indent_guides,
    };
}

fn placementFor(placements: []const Placement, index: usize) ?Placement {
    for (placements) |placement| {
        if (placement.index == index) return placement;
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
