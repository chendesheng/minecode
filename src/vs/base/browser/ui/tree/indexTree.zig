// Port of `src/vs/base/browser/ui/tree/indexTree.ts`.
//
// Terminal adaptation: composes `IndexTreeModel` with `AbstractTreeForModel`
// (mirroring upstream `IndexTree extends AbstractTree`), so splices, collapse/
// expand, sticky scroll, find, selection, focus, and keyboard navigation run
// through the same incremental event-driven pipeline as `ObjectTree`.

const std = @import("std");
const ui = @import("ui");
const index_model = @import("./indexTreeModel.zig");
const abstract_tree = @import("./abstractTree.zig");
const list = @import("../list/list.zig");
const tree_mod = @import("./tree.zig");

pub fn IndexTree(comptime T: type) type {
    const IndexModel = index_model.IndexTreeModel(T);
    const IndexNode = IndexModel.Node;
    const View = abstract_tree.AbstractTreeForModel(T, IndexModel);

    return struct {
        const Self = @This();

        pub const Node = IndexNode;
        pub const Model = IndexModel;
        pub const ViewType = View;
        pub const ElementType = T;

        allocator: std.mem.Allocator,
        user: []const u8,
        model: *IndexModel,
        view: *View,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            root_element: T,
        ) !*Self {
            return initWithOptions(allocator, user, root_element, .{}, .{});
        }

        pub fn initWithOptions(
            allocator: std.mem.Allocator,
            user: []const u8,
            root_element: T,
            model_options: IndexModel.Options,
            view_options: abstract_tree.Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const model = try allocator.create(IndexModel);
            errdefer allocator.destroy(model);
            model.* = try IndexModel.init(allocator, user, root_element, model_options);
            errdefer model.deinit();

            const view = try View.init(allocator, model, view_options);
            errdefer view.deinit();

            self.* = .{
                .allocator = allocator,
                .user = user,
                .model = model,
                .view = view,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.view.deinit();
            self.model.deinit();
            self.allocator.destroy(self.model);
            self.allocator.destroy(self);
        }

        pub fn splice(self: *Self, location: []const usize, delete_count: usize, children: []const IndexModel.Element) !void {
            try self.model.splice(location, delete_count, children);
        }

        pub fn spliceWithOptions(
            self: *Self,
            location: []const usize,
            delete_count: usize,
            children: []const IndexModel.Element,
            options: IndexModel.SpliceOptions,
        ) !void {
            try self.model.spliceWithOptions(location, delete_count, children, options);
        }

        pub fn rerender(self: *Self, location: ?[]const usize) !void {
            if (location) |loc| {
                if (loc.len == 0) return error.InvalidTreeLocation;
                const node = try self.model.getNode(loc);
                try self.model.rerender(node);
            } else {
                try self.view.widget.rerender();
            }
        }

        pub fn updateElementHeight(self: *Self, location: []const usize, height: ?f64) !void {
            if (location.len == 0) return error.InvalidTreeLocation;
            const index = (try self.model.getListIndexAt(location)) orelse return;
            try self.view.widget.updateElementHeight(index, height);
        }

        pub fn setCollapsed(self: *Self, location: []const usize, collapsed: ?bool, recursive: bool) !bool {
            return self.model.setCollapsed(location, collapsed, recursive);
        }

        pub fn isCollapsed(self: *Self, location: []const usize) bool {
            return self.model.isCollapsed(location);
        }

        pub fn setCollapsible(self: *Self, location: []const usize, collapsible: ?bool) !bool {
            return self.model.setCollapsible(location, collapsible);
        }

        pub fn isCollapsible(self: *Self, location: []const usize) bool {
            return self.model.isCollapsible(location);
        }

        pub fn expandTo(self: *Self, location: []const usize) !void {
            try self.model.expandTo(location);
        }

        pub fn setFilter(self: *Self, filter: ?tree_mod.TreeFilter(T)) !void {
            try self.view.setModelFilter(filter);
        }

        pub fn refilter(self: *Self) !void {
            try self.model.refilter();
        }

        pub fn updateOptions(self: *Self, update: abstract_tree.OptionsUpdate) void {
            self.view.updateOptions(update);
        }

        pub fn count(self: *const Self) usize {
            return self.view.count();
        }

        pub fn selection(self: *Self) ?*IndexNode {
            return self.view.selection();
        }

        pub fn selectedElement(self: *Self) ?T {
            return self.view.selectedElement();
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            self.view.setFocus(focus);
        }

        pub fn setDomRenderer(self: *Self, renderer: ?list.DomRenderer) void {
            self.view.setDomRenderer(renderer);
        }

        pub fn renderDom(
            self: *Self,
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            try self.view.renderDom(doc, parent, rect, background);
        }

        pub fn handleKey(self: *Self, event: *const ui.KeyEvent) bool {
            return self.view.handleKey(event);
        }

        pub fn handleMouse(self: *Self, event: *const ui.MouseEvent) bool {
            return self.view.handleMouse(event);
        }

        pub fn setActivateHandler(
            self: *Self,
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.view.setActivateHandler(context, handler);
        }
    };
}
