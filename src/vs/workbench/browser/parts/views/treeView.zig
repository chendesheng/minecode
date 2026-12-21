// Port of the CustomTreeView/TreeViewPane boundary in
// src/vs/workbench/browser/parts/views/treeView.ts. Extension providers
// populate the existing AsyncDataTree, with window-dispatched completions.
// The message and visible tree rows are retained `ui` DOM nodes under a
// per-view `BodySurface`. Visible rows are materialized through the shared
// `ui.RowHost` with one retained template per visible row; row nodes and
// templates survive repaint and same-row resize. The tree model, range map,
// selection, focus, hover, wheel handling and commands stay in the shared
// AsyncDataTree. Drag/drop and rich tooltips are not implemented.
const std = @import("std");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const async_tree = @import("../../../../base/browser/ui/tree/asyncDataTree.zig");
const Row = @import("../../../../base/browser/ui/list/list.zig").Row;
const tree_css = @import("../../../../base/browser/ui/tree/media/tree_css.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const Pane = @import("viewPaneContainer.zig").Pane;
const views = @import("../../../common/views.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;

pub const ItemData = struct {
    label: []const u8 = "",
    description: []const u8 = "",
    parent_handle: ?[]const u8 = null,
    collapsible_state: enum { none, collapsed, expanded } = .none,
    command: ?struct { id: []const u8, arguments: std.json.Value } = null,
    checked: ?bool = null,
};

pub const Item = struct {
    owner: *CustomTreeView,
    handle: []const u8,
    storage: std.heap.ArenaAllocator,
    data: ItemData = .{},

    pub fn update(self: *Item, data: ItemData) !void {
        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var next = data;
        next.label = try a.dupe(u8, data.label);
        next.description = try a.dupe(u8, data.description);
        if (data.parent_handle) |parent| next.parent_handle = try a.dupe(u8, parent);
        if (data.command) |command| next.command = .{
            .id = try a.dupe(u8, command.id),
            .arguments = try cloneJson(a, command.arguments),
        };
        self.storage.deinit();
        self.storage = arena;
        self.data = next;
    }

    fn destroy(self: *Item) void {
        const a = self.owner.allocator;
        self.storage.deinit();
        a.free(self.handle);
        a.destroy(self);
    }
};

fn cloneJson(a: Allocator, value: std.json.Value) Allocator.Error!std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try a.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try a.dupe(u8, text) },
        .array => |array| blk: {
            var next = std.json.Array.init(a);
            for (array.items) |entry| try next.append(try cloneJson(a, entry));
            break :blk .{ .array = next };
        },
        .object => |object| blk: {
            var next: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |key, entry| try next.put(a, try a.dupe(u8, key), try cloneJson(a, entry));
            break :blk .{ .object = next };
        },
        else => value,
    };
}

pub const Completion = async_tree.Completion(*Item);
pub const Reveal = struct {
    handle: []const u8,
    parents: []const []const u8,
    select: bool,
    expand: usize,
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!void) void,
};
pub const Provider = struct {
    context: *anyopaque,
    request_children: *const fn (*anyopaque, *CustomTreeView, ?[]const u8, Completion) anyerror!IDisposable,
    visibility: *const fn (*anyopaque, *CustomTreeView, bool) void,
    selection: *const fn (*anyopaque, *CustomTreeView, ?[]const u8) void,
    expansion: *const fn (*anyopaque, *CustomTreeView, []const u8, bool) void,
    checkbox: *const fn (*anyopaque, *CustomTreeView, []const u8, bool) void,
    execute: *const fn (*anyopaque, *const Item) void,
};

pub const Host = struct {
    context: *anyopaque,
    activate: *const fn (*anyopaque, []const u8) void,
    changed: *const fn (*anyopaque) void,
};

const Tree = async_tree.AsyncDataTree(*CustomTreeView, *Item);

pub const CustomTreeView = struct {
    allocator: Allocator,
    id: []const u8,
    name: []const u8,
    host: Host,
    icons: ?icon_presentation.IIconPresenter = null,
    tree: *Tree,
    items: std.StringHashMapUnmanaged(*Item) = .empty,
    provider: ?Provider = null,
    body_visible: bool = false,
    activated: bool = false,
    activation_enabled: bool = false,
    needs_refresh: bool = false,
    message: []u8,
    show_collapse_all: bool = false,
    reveals: std.ArrayList(Reveal) = .empty,
    /// Visible rows are DOM nodes under this view. The tree/list range map, selection, focus,
    /// hover, wheel handling and commands stay in the shared tree.
    body: ViewBody = .{},
    row_host: ?ui.RowHost = null,
    message_node: ?*ui.Node = null,

    pub fn create(a: Allocator, id: []const u8, name: []const u8, host: Host) !*CustomTreeView {
        const self = try a.create(CustomTreeView);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .id = id,
            .name = name,
            .host = host,
            .tree = undefined,
            .message = try a.dupe(u8, ""),
        };
        errdefer a.free(self.message);
        self.tree = try Tree.init(a, id, .{
            .context = self,
            .has_children = hasChildren,
            .get_children = getChildren,
        }, .{ .compression_enabled = false });
        self.tree.setCollapseByDefault(.{ .context = self, .callback = defaultCollapsed });
        self.tree.setActivateHandler(self, activateItem);
        self.tree.on_change = .{ .context = self, .callback = treeChanged };
        return self;
    }

    pub fn deinit(self: *CustomTreeView) void {
        self.cancelReveals();
        self.reveals.deinit(self.allocator);
        if (self.row_host) |*host| {
            host.destroy();
            host.deinit();
            self.row_host = null;
        }
        self.body.deinit();
        self.tree.deinit();
        self.clearItems();
        self.items.deinit(self.allocator);
        self.allocator.free(self.message);
        self.allocator.destroy(self);
    }

    fn clearItems(self: *CustomTreeView) void {
        var iterator = self.items.valueIterator();
        while (iterator.next()) |item| item.*.destroy();
        self.items.clearRetainingCapacity();
    }

    pub fn setDataProvider(self: *CustomTreeView, provider: ?Provider, collapse_all: bool) !void {
        self.cancelReveals();
        _ = try self.tree.setInput(null);
        self.clearItems();
        self.provider = provider;
        self.show_collapse_all = collapse_all;
        self.needs_refresh = provider != null;
        if (provider) |p| p.visibility(p.context, self, self.body_visible);
        if (self.body_visible and provider != null) try self.refresh();
        self.host.changed(self.host.context);
    }

    pub fn refresh(self: *CustomTreeView) !void {
        if (self.provider == null or !self.body_visible) {
            self.needs_refresh = true;
            return;
        }
        self.needs_refresh = false;
        self.tree.cancelAllRefreshPromises(true);
        if (self.tree.getInput() == null) {
            _ = try self.tree.setInput(self);
        } else {
            _ = try self.tree.updateChildren(null, true, true);
        }
        self.host.changed(self.host.context);
    }

    pub fn setMessage(self: *CustomTreeView, value: []const u8) !void {
        const next = try self.allocator.dupe(u8, value);
        self.allocator.free(self.message);
        self.message = next;
        self.host.changed(self.host.context);
    }

    pub fn intern(self: *CustomTreeView, handle: []const u8, data: ItemData) !*Item {
        if (self.items.get(handle)) |item| {
            try item.update(data);
            return item;
        }
        const a = self.allocator;
        const item = try a.create(Item);
        errdefer a.destroy(item);
        const id = try a.dupe(u8, handle);
        errdefer a.free(id);
        item.* = .{ .owner = self, .handle = id, .storage = .init(a) };
        errdefer item.storage.deinit();
        try item.update(data);
        try self.items.putNoClobber(a, id, item);
        return item;
    }

    fn treeChanged(context: *anyopaque) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        // RPC results own the item payload only until the callback returns.
        // Stable handle identities survive refresh; removed nodes release
        // their data after the shared tree finishes swapping the children.
        var iterator = self.items.iterator();
        var removed: std.ArrayList(*Item) = .empty;
        defer removed.deinit(self.allocator);
        while (iterator.next()) |entry| {
            if (!self.tree.hasNode(entry.value_ptr.*)) removed.append(self.allocator, entry.value_ptr.*) catch break;
        }
        for (removed.items) |item| {
            _ = self.items.remove(item.handle);
            item.destroy();
        }
        self.processReveals();
        self.host.changed(self.host.context);
    }

    fn hasChildren(_: *anyopaque, item: *Item) bool {
        return item.data.collapsible_state != .none;
    }
    fn defaultCollapsed(_: *anyopaque, item: *Item) bool {
        return item.data.collapsible_state != .expanded;
    }

    fn getChildren(context: *anyopaque, element: async_tree.DataElement(*CustomTreeView, *Item)) async_tree.Children(*Item) {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        if (self.provider == null) return .{ .items = &.{} };
        return switch (element) {
            .input => .{ .event_pending = .{ .context = self, .start = requestRoot } },
            .item => |item| .{ .event_pending = .{ .context = item, .start = requestItem } },
        };
    }

    fn requestRoot(context: *anyopaque, complete: Completion) !IDisposable {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        const provider = self.provider orelse return error.NoTreeProvider;
        return provider.request_children(provider.context, self, null, complete);
    }

    fn requestItem(context: *anyopaque, complete: Completion) !IDisposable {
        const item: *Item = @ptrCast(@alignCast(context));
        const provider = item.owner.provider orelse return error.NoTreeProvider;
        return provider.request_children(provider.context, item.owner, item.handle, complete);
    }

    pub fn pane(self: *CustomTreeView) Pane {
        return .{
            .id = self.id,
            .title = self.name,
            .context = self,
            .mount = mountBody,
            .render_body = renderBody,
            .set_icon_presenter = setIconPresenter,
            .handle_key = handleKey,
            .handle_mouse = handleMouse,
            .set_focused = setFocused,
            .set_body_visible = setBodyVisible,
            .title_actions = titleActions,
            .run_title_action = runTitleAction,
        };
    }

    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        if (self.body_visible == visible) return;
        self.body_visible = visible;
        self.activateIfVisible();
        if (self.provider) |provider| {
            provider.visibility(provider.context, self, visible);
            if (visible and self.needs_refresh) self.refresh() catch {};
        }
    }

    pub fn enableActivation(self: *CustomTreeView) void {
        self.activation_enabled = true;
        self.activateIfVisible();
    }

    fn activateIfVisible(self: *CustomTreeView) void {
        if (self.body_visible and self.activation_enabled and !self.activated) {
            self.activated = true;
            self.host.activate(self.host.context, self.id);
        }
    }

    /// Upstream MainThreadTreeViews.reveal traverses and expands the
    /// parent chain, awaiting each lazy provider result. Keep the request
    /// attached to the tree until these events have completed.
    pub fn reveal(self: *CustomTreeView, request: Reveal) !void {
        if (self.provider == null) return error.NoTreeProvider;
        try self.reveals.append(self.allocator, request);
        self.processReveals();
    }

    fn cancelReveals(self: *CustomTreeView) void {
        while (self.reveals.pop()) |request| request.complete(request.context, error.Canceled);
    }

    fn processReveals(self: *CustomTreeView) void {
        var index: usize = 0;
        while (index < self.reveals.items.len) {
            const request = self.reveals.items[index];
            const done = self.advanceReveal(request) catch |err| {
                _ = self.reveals.swapRemove(index);
                request.complete(request.context, err);
                continue;
            };
            if (done) {
                _ = self.reveals.swapRemove(index);
                request.complete(request.context, {});
            } else index += 1;
        }
    }

    fn advanceReveal(self: *CustomTreeView, request: Reveal) !bool {
        if (self.tree.inputNode().pending) return false;
        for (request.parents) |handle| {
            const parent = self.items.get(handle) orelse return error.TreeItemNotLoaded;
            const node = try self.tree.getNode(parent);
            if (!node.has_children) return error.TreeItemNotLoaded;
            self.setExpanded(parent, true, false);
            if (node.pending) return false;
        }
        const target = self.items.get(request.handle) orelse return error.TreeItemNotLoaded;
        if (!self.tree.hasNode(target)) return error.TreeItemNotLoaded;
        if (!self.expandDepth(target, @min(request.expand, 3))) return false;
        if (request.select) {
            const previous = self.tree.selectionElement();
            self.tree.setSelectionElement(target);
            self.sendSelection(previous);
        } else {
            self.tree.revealElement(target);
        }
        self.host.changed(self.host.context);
        return true;
    }

    fn expandDepth(self: *CustomTreeView, item: *Item, depth: usize) bool {
        if (depth == 0 or !self.tree.isCollapsible(item)) return true;
        self.setExpanded(item, true, false);
        const node = self.tree.getNode(item) catch return false;
        if (node.pending) return false;
        var complete = true;
        for (node.children.items) |child| {
            if (child.element) |element| if (!self.expandDepth(element, depth - 1)) {
                complete = false;
            };
        }
        return complete;
    }

    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        self.tree.setFocus(focused);
    }

    fn titleActions(context: *anyopaque) []const views.TitleAction {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        return if (self.show_collapse_all) &.{.{ .id = "treeView.collapseAll", .label = "Collapse All", .glyph = 0xeac5 }} else &.{};
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, id, "treeView.collapseAll")) return;
        for (self.tree.inputNode().children.items) |node| {
            if (node.element) |item| self.setExpanded(item, false, true);
        }
    }

    fn setExpanded(self: *CustomTreeView, item: *Item, expanded: bool, recursive: bool) void {
        const old = self.tree.isCollapsed(item);
        if (expanded) _ = self.tree.expand(item, recursive) else _ = self.tree.collapse(item, recursive);
        if (old != self.tree.isCollapsed(item)) if (self.provider) |provider| {
            provider.expansion(provider.context, self, item.handle, expanded);
        };
        self.host.changed(self.host.context);
    }

    fn sendSelection(self: *CustomTreeView, previous: ?*Item) void {
        const selected = self.tree.selectionElement();
        if (selected == previous) return;
        if (self.provider) |provider| provider.selection(provider.context, self, if (selected) |item| item.handle else null);
    }

    fn activateItem(context: ?*anyopaque, item: *Item) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context orelse return));
        if (item.data.command != null) {
            if (self.provider) |provider| provider.execute(provider.context, item);
        } else if (self.tree.isCollapsible(item)) {
            self.setExpanded(item, self.tree.isCollapsed(item), false);
        }
    }

    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        const previous = self.tree.selectionElement();
        const old = if (previous) |item| self.tree.isCollapsed(item) else false;
        if (event.key == .char and event.key.char == ' ') {
            if (previous) |item| if (item.data.checked) |checked| {
                item.data.checked = !checked;
                if (self.provider) |provider| provider.checkbox(provider.context, self, item.handle, !checked);
                self.host.changed(self.host.context);
                return true;
            };
        }
        const consumed = self.tree.handleKey(event);
        if (event.key != .enter) if (previous) |item| if (old != self.tree.isCollapsed(item)) {
            if (self.provider) |provider| provider.expansion(provider.context, self, item.handle, old);
        };
        self.sendSelection(previous);
        if (consumed) self.host.changed(self.host.context);
        return consumed;
    }

    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, _: ui.Rect) !bool {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        const previous = self.tree.selectionElement();
        var adjusted = event.*;
        if (event.target != null) {
            // The view owns its RowHost directly, so `ListView.dom_host` is not
            // involved. Resolve a nested row target through the shared
            // data-index contract and feed the tree its coordinate path.
            if (self.rowIndexFromEventTarget(event)) |index| {
                const rect = self.tree.tree.view.widget.last_rect;
                const scroll_top = ui.cell.snap(self.tree.scrollTop());
                adjusted.target = null;
                adjusted.x = rect.x.snap();
                adjusted.y = rect.y.snap() + @min(index -| scroll_top, rect.h.snap() -| 1);
            }
        }
        const consumed = self.tree.handleMouse(&adjusted);
        self.sendSelection(previous);
        if (consumed) self.host.changed(self.host.context);
        return consumed;
    }

    /// Port of `ListView.getItemIndexFromEventTarget` for the view-owned
    /// `ui.RowHost`: walk from a nested row target to the indexed row, bounded
    /// by the row host's rows container and scrollable element.
    fn rowIndexFromEventTarget(self: *const CustomTreeView, event: *const ui.MouseEvent) ?usize {
        const host = if (self.row_host) |*value| value else return null;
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

    fn setIconPresenter(context: *anyopaque, icons: ?icon_presentation.IIconPresenter) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        self.icons = icons;
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        try self.body.mount(parent);
    }

    fn renderBody(context: *anyopaque, rect: ui.Rect, focused: bool) !void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        _ = focused;
        try self.renderDomBody(rect);
    }

    /// Builds the message row and the visible extension-tree rows as DOM
    /// elements under a retained `ui.RowHost`. The tree owns state and input.
    fn renderDomBody(self: *CustomTreeView, rect: ui.Rect) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;

        const message = if (self.message.len > 0)
            self.message
        else if (self.tree.count() == 0)
            if (self.tree.hasPending()) "Loading..." else "No items"
        else
            "";
        const message_rows: usize = @intFromBool(message.len > 0 and height >= 1);

        const root = try self.body.layout(x, y, width, height, tree_row_background);
        const doc = root.ownerDocument();
        _ = try doc.registerSheet(tree_css.sheet);

        if (message_rows > 0) {
            const message_node = self.message_node orelse blk: {
                const node = try createCellRun(doc, root);
                self.message_node = node;
                break :blk node;
            };
            _ = try setCellRun(message_node, 1, 0, width -| 1, message, .{ .fg = tree_message_foreground });
        } else if (self.message_node) |node| {
            try hideCellRun(node);
        }

        const rows = height -| message_rows;
        if (rows == 0) {
            if (self.row_host) |*host| {
                host.options.top = @floatFromInt(message_rows);
                host.options.width = width;
                host.options.height = 0;
                host.options.background = tree_row_background;
                try host.render(@floatFromInt(self.tree.count()), 0, &.{}, .{});
            }
            return;
        }

        const list_rect = ui.Rect.fromFloats(rect.floatX(), rect.floatY() + @as(f64, @floatFromInt(message_rows)), rect.floatW(), @floatFromInt(rows));
        self.tree.tree.view.prepareRender(list_rect);

        const total = self.tree.count();
        const scroll_top = @min(ui.cell.snap(self.tree.scrollTop()), total);
        const view = &self.tree.tree.view.widget.view;
        const list_hovered = view.mouse_inside;
        const selection: ui.RowSelection = .{
            .selected = view.selection(),
            .focused = view.focused,
            .hovered = view.hovered,
            .list_hovered = list_hovered,
            .render_indent_guides = switch (self.tree.tree.view.options.render_indent_guides) {
                .none => false,
                .always => true,
                .on_hover => list_hovered,
            },
        };

        if (self.row_host) |*host| {
            if (host.doc != doc or host.parent != root) {
                if (host.doc == doc) host.destroy();
                host.deinit();
                self.row_host = null;
            }
        }
        if (self.row_host == null) {
            self.row_host = try ui.RowHost.init(self.allocator, doc, root, treeDomRenderer(self), .{
                .left = 0,
                .top = @floatFromInt(message_rows),
                .width = width,
                .height = rows,
                .content_height = @floatFromInt(total),
                .initial_scroll = scroll_top,
                .row_class = @backingInt(tree_css.Class.monaco_tl_row),
                .background = tree_row_background,
                .track_color = null,
                .handle_mouse_wheel = true,
                .wheel_scroll_scale = 3,
                .scrollbar = true,
                .on_scroll = .{ .context = self, .callback = onRowHostScroll },
            });
        }
        var host = &self.row_host.?;
        host.options.left = 0;
        host.options.top = @floatFromInt(message_rows);
        host.options.width = width;
        host.options.height = rows;
        host.options.background = tree_row_background;
        host.options.initial_scroll = scroll_top;
        host.options.track_color = null;
        host.options.handle_mouse_wheel = true;
        host.options.wheel_scroll_scale = 3;
        host.options.scrollbar = true;

        var placements: std.ArrayList(ui.RowPlacement) = .empty;
        defer placements.deinit(self.allocator);
        var index = scroll_top;
        const end = @min(scroll_top + rows, total);
        while (index < end) : (index += 1) {
            const row = self.tree.renderedRow(index) orelse continue;
            if (row.elements.len == 0) continue;
            const item = row.elements[row.elements.len - 1].element orelse continue;
            try placements.append(self.allocator, .{
                .index = index,
                .element = @ptrCast(item),
                .top = @floatFromInt(index),
                .height = 1,
            });
        }
        try host.render(@floatFromInt(total), scroll_top, placements.items, selection);
        for (host.rows.items) |row| try dom_list.setRowIndex(row.node, row.index);
        try self.renderSticky(host, rows, selection.render_indent_guides);
    }

    fn onRowHostScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context orelse return));
        const view = &self.tree.tree.view.widget.view;
        if (@as(usize, @intFromFloat(@max(0, @round(view.scroll_top)))) == top) return;
        view.setScrollTop(@floatFromInt(top));
        self.host.changed(self.host.context);
    }

    fn renderSticky(self: *CustomTreeView, host: *ui.RowHost, list_height: usize, guides_enabled: bool) !void {
        const sticky = self.tree.stickyScrollNodes();
        if (sticky.len == 0 or list_height == 0) {
            try host.renderSticky(&.{});
            return;
        }

        var last_painted: ?usize = null;
        for (sticky, 0..) |sticky_node, sticky_index| {
            const visible_top = @ceil(sticky_node.position);
            const visible_bottom = @floor(sticky_node.position + sticky_node.height);
            if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(list_height))) continue;
            last_painted = sticky_index;
        }
        if (last_painted == null) {
            try host.renderSticky(&.{});
            return;
        }

        var rows: std.ArrayList(ui.StickyRow) = .empty;
        defer rows.deinit(self.allocator);
        const sticky_hovered = self.tree.stickyScrollHovered();
        const list_hovered = self.tree.tree.view.widget.view.mouse_inside;
        for (sticky, 0..) |sticky_node, sticky_index| {
            const visible_top = @ceil(sticky_node.position);
            const visible_bottom = @floor(sticky_node.position + sticky_node.height);
            if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(list_height))) continue;
            const clipped_top = @max(visible_top, 0);
            const clipped_bottom = @min(visible_bottom, @as(f64, @floatFromInt(list_height)));
            if (clipped_bottom <= clipped_top) continue;
            const row = self.tree.stickyRenderedRow(sticky_index) orelse continue;
            if (row.elements.len == 0) continue;
            const item = row.elements[row.elements.len - 1].element orelse continue;
            try rows.append(self.allocator, .{
                .index = sticky_node.start_index,
                .element = @ptrCast(item),
                .top = clipped_top,
                .height = clipped_bottom - clipped_top,
                .hovered = sticky_hovered != null and sticky_hovered.? == sticky_index,
                .list_hovered = list_hovered,
                .render_indent_guides = guides_enabled,
                .last = last_painted.? == sticky_index,
            });
        }
        try host.renderSticky(rows.items);
    }

    const TreeRowTemplate = struct {
        row: *ui.Node,
        surface: *ui.Node,
        guides: *ui.Node,
        twistie: *ui.Node,
        checkbox: *ui.Node,
        label: *ui.Node,
        description: *ui.Node,
    };

    fn treeDomRenderer(self: *CustomTreeView) ui.RowRenderer {
        return .{
            .context = self,
            .template_id = 0,
            .render_template = renderTreeTemplate,
            .render_element = renderTreeElement,
            .dispose_template = disposeTreeTemplate,
        };
    }

    fn disposeTreeTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *TreeRowTemplate = @ptrCast(@alignCast(template_ptr));
        template.row.ownerDocument().allocator.destroy(template);
    }

    fn renderTreeTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(TreeRowTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try doc.createElement(.div);
        try surface.addClass(tree_css.Class.monaco_tl_row);
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        _ = try container.appendChild(surface);
        template.* = .{
            .row = container,
            .surface = surface,
            .guides = try createCellRun(doc, surface),
            .twistie = try createCellRun(doc, surface),
            .checkbox = try createCellRun(doc, surface),
            .label = try createCellRun(doc, surface),
            .description = try createCellRun(doc, surface),
        };
        return @ptrCast(template);
    }

    fn renderTreeElement(
        context: *anyopaque,
        _: dom_list.Element,
        index: usize,
        template_ptr: *anyopaque,
        details: ui.RowDetails,
    ) anyerror!void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        const template: *TreeRowTemplate = @ptrCast(@alignCast(template_ptr));
        const row_data = if (details.sticky)
            self.tree.stickyRenderedRow(details.sticky_index orelse return) orelse return
        else
            self.tree.renderedRow(index) orelse return;
        const elements = row_data.elements;
        if (elements.len == 0) return;
        const leaf = elements[elements.len - 1];
        const item = leaf.element orelse return;

        const width_f = switch (template.row.style().width orelse .auto) {
            .cells => |value| value,
            else => 0,
        };
        const width: usize = @intFromFloat(@max(0, width_f));
        const row_bg = if (details.selected)
            (if (details.focused) tree_selected_background else tree_inactive_selected_background)
        else if (details.hovered)
            tree_hover_background
        else
            tree_row_background;
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = row_bg,
        });

        // The row template is retained across paints; clear every field before
        // rebinding it to the current element.
        try hideCellRun(template.guides);
        try hideCellRun(template.twistie);
        try hideCellRun(template.checkbox);
        try hideCellRun(template.label);
        try hideCellRun(template.description);

        const base = DomTextStyle{ .fg = tree_row_foreground };
        const right = width;
        if (details.render_indent_guides and row_data.depth > 1 and right > 1) {
            const guides_width = @min((row_data.depth -| 1) * 2, right - 1);
            var guides: std.ArrayList(u8) = .empty;
            defer guides.deinit(self.allocator);
            for (0..row_data.depth -| 1) |_| {
                try guides.appendSlice(self.allocator, "│ ");
            }
            _ = try setCellRun(template.guides, 1, 0, guides_width, guides.items, base);
        }
        var x: usize = @min(right, 1 + (row_data.depth -| 1) * 2);
        if (x >= right) return;
        _ = try setCellRun(template.twistie, x, 0, right - x, if (leaf.has_children)
            icon_presentation.disclosureGlyph(self.icons, !row_data.collapsed)
        else
            " ", base);
        x = @min(right, x + 2);
        if (item.data.checked) |checked| if (x < right) {
            _ = try setCellRun(template.checkbox, x, 0, right - x, if (checked) "☑" else "☐", base);
            x = @min(right, x + 2);
        };

        var label_text: std.ArrayList(u8) = .empty;
        defer label_text.deinit(self.allocator);
        var label: []const u8 = item.data.label;
        if (elements.len > 1) {
            var wrote = false;
            for (elements) |part| {
                const part_item = part.element orelse continue;
                if (wrote) try label_text.append(self.allocator, '/');
                try label_text.appendSlice(self.allocator, part_item.data.label);
                wrote = true;
            }
            label = label_text.items;
        }
        x += try setCellRun(template.label, x, 0, right - x, label, base);
        if (x < right and item.data.description.len > 0) {
            _ = try setCellRun(template.description, x + 1, 0, right - x - 1, item.data.description, .{ .fg = tree_description_foreground });
        }
    }
};

/// One styled run of cells for the DOM row body. Colors and attributes are the
/// same terminal theme end states the cell renderer used.
const DomTextStyle = struct {
    fg: ui.Color,
    bg: ?ui.Color = null,
    bold: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
};

/// Creates one retained absolutely positioned text run.
fn createCellRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn hideCellRun(span: *ui.Node) !void {
    try span.setStyle(.{ .display = .none });
}

/// Updates a retained text run and returns the cells it used. The tree row is
/// a cell layout: indentation, twisties and labels are placed by this view, and
/// the DOM span is clipped to the accepted cells.
fn setCellRun(
    span: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    text: []const u8,
    paint: DomTextStyle,
) !usize {
    const clipped = trimRightToFit(text, width);
    const used = textWidth(clipped);
    if (used == 0) {
        try hideCellRun(span);
        return 0;
    }
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(used) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .background = paint.bg,
    });
    const text_node = span.firstChild() orelse return error.MissingCellRunText;
    try text_node.setTextContent(clipped);
    try text_node.setStyle(.{
        .color = paint.fg,
        .bold = paint.bold,
        .underline = paint.underline,
        .strikethrough = paint.strikethrough,
    });
    return used;
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}

fn trimRightToFit(text: []const u8, width: usize) []const u8 {
    var remaining = width;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        const cells = ui.dom.defaultMeasureWidth(decoded.cp);
        if (cells > remaining) break;
        remaining -= cells;
        offset += decoded.len;
    }
    return text[0..offset];
}

const tree_row_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const tree_description_foreground = ui.Color{ .r = 145, .g = 145, .b = 145 };
const tree_message_foreground = ui.Color{ .r = 160, .g = 160, .b = 160 };
const tree_row_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const tree_selected_background = ui.Color{ .r = 4, .g = 57, .b = 94 };
const tree_inactive_selected_background = ui.Color{ .r = 55, .g = 55, .b = 61 };
const tree_hover_background = ui.Color{ .r = 42, .g = 46, .b = 46 };
