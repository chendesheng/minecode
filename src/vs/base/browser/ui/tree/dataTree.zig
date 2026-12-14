// Port of `src/vs/base/browser/ui/tree/dataTree.ts`.
//
// Terminal adaptation: this is the synchronous data-tree shell. Children are
// resolved eagerly from an `IDataSource`. The asynchronous data tree lives in
// `asyncDataTree.zig` and is used by the Explorer; this adapter remains the
// terminal `DataTree` for synchronous callers. The rendered view is the same
// `ObjectTree`/`AbstractTree` path as the object tree.
//
// Allocation optimization: `setInput` populates the underlying `ObjectTreeModel`
// directly through a comptime `DataSourceAdapter` instead of allocating an
// intermediate tree of `ObjectTreeElement` slices.

const std = @import("std");
const ui = @import("ui");
const object_tree = @import("./objectTree.zig");
const abstract_tree = @import("./abstractTree.zig");

pub fn DataTree(comptime T: type) type {
    const Tree = object_tree.ObjectTree(T);

    return struct {
        pub const Node = Tree.Model.Node;
        pub const View = Tree.View;

        pub const DataSource = struct {
            context: *anyopaque,
            get_children: *const fn (context: *anyopaque, element: T) []const T,
            has_children: ?*const fn (context: *anyopaque, element: T) bool = null,
        };

        const DataSourceAdapter = struct {
            data_source: DataSource,
            model: *Tree.Model,

            pub fn getElement(_: DataSourceAdapter, item: T) ?T {
                return item;
            }

            pub fn getChildren(self: DataSourceAdapter, item: T) []const T {
                return self.data_source.get_children(self.data_source.context, item);
            }

            pub fn isCollapsible(self: DataSourceAdapter, item: T, child_count: usize) bool {
                if (self.data_source.has_children) |check| {
                    return check(self.data_source.context, item) or child_count > 0;
                }
                return child_count > 0;
            }

            pub fn isCollapsed(self: DataSourceAdapter, item: T) ?bool {
                if (self.model.nodes.get(item)) |old| return old.collapsed;
                return self.model.collapse_by_default;
            }
        };

        allocator: std.mem.Allocator,
        tree: *Tree,
        data_source: DataSource,
        input: ?T = null,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            data_source: DataSource,
            collapse_by_default: bool,
            options: abstract_tree.Options,
        ) !*DataTree(T) {
            const self = try allocator.create(DataTree(T));
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .tree = try Tree.init(allocator, user, collapse_by_default, options),
                .data_source = data_source,
            };
            return self;
        }

        pub fn deinit(self: *DataTree(T)) void {
            self.tree.deinit();
            self.allocator.destroy(self);
        }

        pub fn setInput(self: *DataTree(T), input: ?T) !void {
            self.input = input;
            if (input) |element| {
                const children = self.data_source.get_children(self.data_source.context, element);
                const adapter = DataSourceAdapter{
                    .data_source = self.data_source,
                    .model = self.tree.model,
                };
                try self.tree.model.spliceNodeFrom(
                    self.tree.model.model.root,
                    0,
                    std.math.maxInt(usize),
                    children,
                    adapter,
                    .{},
                    true,
                );
                try self.tree.view.refresh();
            } else {
                try self.tree.setChildren(null, &.{});
            }
            self.tree.view.setSelectionNode(null);
        }

        pub fn getInput(self: *const DataTree(T)) ?T {
            return self.input;
        }

        pub fn updateChildren(self: *DataTree(T)) !void {
            try self.setInput(self.input);
        }

        pub fn count(self: *DataTree(T)) usize {
            return self.tree.count();
        }

        pub fn setFocus(self: *DataTree(T), focus: bool) void {
            self.tree.setFocus(focus);
        }

        pub fn setDomRenderer(self: *DataTree(T), renderer: ?@import("../list/list.zig").DomRenderer) void {
            self.tree.setDomRenderer(renderer);
        }

        pub fn renderDom(
            self: *DataTree(T),
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            try self.tree.renderDom(doc, parent, rect, background);
        }

        pub fn handleKey(self: *DataTree(T), event: *const ui.KeyEvent) bool {
            return self.tree.handleKey(event);
        }

        pub fn handleMouse(self: *DataTree(T), event: *const ui.MouseEvent) bool {
            return self.tree.handleMouse(event);
        }
    };
}
