// Port of the CustomTreeView/TreeViewPane boundary in
// src/vs/workbench/browser/parts/views/treeView.ts. Extension providers
// populate the existing AsyncDataTree, with window-dispatched completions.
// Terminal rows replace icon/label DOM widgets; drag/drop and rich tooltips
// are not implemented by this port.
const std = @import("std");
const ui = @import("ui");
const async_tree = @import("../../../../base/browser/ui/tree/asyncDataTree.zig");
const Row = @import("../../../../base/browser/ui/list/list.zig").Row;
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
        }, .{ .context = self, .render = renderRow }, .{ .compression_enabled = false });
        self.tree.setCollapseByDefault(.{ .context = self, .callback = defaultCollapsed });
        self.tree.setActivateHandler(self, activateItem);
        self.tree.on_change = .{ .context = self, .callback = treeChanged };
        return self;
    }

    pub fn deinit(self: *CustomTreeView) void {
        self.cancelReveals();
        self.reveals.deinit(self.allocator);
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
            .render_body = renderBody,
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
        const consumed = self.tree.handleMouse(event);
        self.sendSelection(previous);
        if (consumed) self.host.changed(self.host.context);
        return consumed;
    }

    fn renderBody(context: *anyopaque, grid: *ui.CellGrid, rect: ui.Rect, focused: bool) !void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        _ = focused;
        var body = rect;
        const message = if (self.message.len > 0) self.message else if (self.tree.count() == 0) if (self.tree.hasPending()) "Loading..." else "No items" else "";
        if (message.len > 0 and body.h >= 1) {
            _ = drawText(grid, ui.cell.snap(body.x) + 1, ui.cell.snap(body.y), ui.cell.snap(body.w) -| 1, message, .{ .fg = ui.cell.packColor(.{ .r = 160, .g = 160, .b = 160 }) });
            body.y += 1;
            body.h -= 1;
        }
        self.tree.render(grid, body);
    }

    fn renderRow(context: *anyopaque, row: *const Row, node: *Tree.Node, _: []const *Tree.Node) void {
        const self: *CustomTreeView = @ptrCast(@alignCast(context));
        const item = node.element orelse return;
        const bg: ui.Color = if (row.selected) if (row.focused_selection) .{ .r = 4, .g = 57, .b = 94 } else .{ .r = 55, .g = 55, .b = 61 } else if (row.hovered) .{ .r = 42, .g = 45, .b = 46 } else .{ .r = 30, .g = 30, .b = 33 };
        const style: ui.cell.PaintStyle = .{ .fg = ui.cell.packColor(.{ .r = 204, .g = 204, .b = 204 }), .bg = ui.cell.packColor(bg) };
        row.grid.fillRect(@floatFromInt(row.x), @floatFromInt(row.y), @floatFromInt(row.width), 1, style);
        const right = row.x + row.width;
        var x = @min(right, row.x + 1);
        for (0..node.depth -| 1) |_| {
            if (x >= right) break;
            if (row.render_indent_guides) row.grid.putCodepoint(x, row.y, '│', 1, style);
            x = @min(right, x + 2);
        }
        if (x < right) {
            row.grid.putCodepoint(x, row.y, if (node.has_children) if (self.tree.isCollapsed(item)) '▸' else '▾' else ' ', 1, style);
            x = @min(right, x + 2);
        }
        if (item.data.checked) |checked| if (x < right) {
            row.grid.putCodepoint(x, row.y, if (checked) '☑' else '☐', 1, style);
            x = @min(right, x + 2);
        };
        x += drawText(row.grid, x, row.y, right - x, item.data.label, style);
        if (x < right and item.data.description.len > 0) _ = drawText(row.grid, x + 1, row.y, right - x - 1, item.data.description, .{ .fg = ui.cell.packColor(.{ .r = 145, .g = 145, .b = 145 }), .bg = style.bg });
    }
};

fn drawText(grid: *ui.CellGrid, x: usize, y: usize, width: usize, text: []const u8, style: ui.cell.PaintStyle) usize {
    var col: usize = 0;
    var offset: usize = 0;
    while (offset < text.len and col < width) {
        const decoded = ui.dom.decodeAt(text, offset);
        const cells = ui.dom.defaultMeasureWidth(decoded.cp);
        if (col + cells > width) break;
        grid.putCodepoint(x + col, y, decoded.cp, cells, style);
        col += cells;
        offset += decoded.len;
    }
    return col;
}
