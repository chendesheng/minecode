// Port of `src/vs/base/browser/ui/tree/objectTreeModel.ts`.
//
// Terminal adaptation: the element map uses `std.AutoHashMap` instead of a JS
// Map. Collapse-state preservation, setChildren/resort order, identity-aware
// smart splicing and the index-tree projection follow upstream.
//
// Allocation optimizations: splices pass `ObjectTreeElement` directly through
// `IndexTreeModel.spliceNodeFrom` without building an intermediate `TreeElement`
// tree, and collapse/collapsible/expandTo operate directly on the mapped `*Node`
// instead of allocating a temporary location path.

const std = @import("std");
const tree = @import("./tree.zig");
const index_model = @import("./indexTreeModel.zig");

pub fn ObjectTreeElement(comptime T: type) type {
    return struct {
        element: T,
        children: []const ObjectTreeElement(T) = &.{},
        collapsible: ?bool = null,
        collapsed: ?bool = null,
    };
}

pub fn ObjectTreeModel(comptime T: type) type {
    return ObjectTreeModelWithHash(T, std.hash_map.AutoContext(T));
}

pub fn ObjectTreeModelWithHash(comptime T: type, comptime Context: type) type {
    return struct {
        const Self = @This();

        pub const Index = index_model.IndexTreeModel(?T);
        pub const Node = Index.Node;
        pub const Element = tree.TreeElement(?T);

        pub const SetChildrenOptions = struct {
            diff_identity_provider: ?tree.IdentityProvider(T) = null,
            diff_depth: usize = 0,
            on_did_create_node: ?Index.NodeCallback = null,
            on_did_delete_node: ?Index.NodeCallback = null,
            callback_context: ?*anyopaque = null,
        };

        const OptionalIdentity = struct {
            base: tree.IdentityProvider(T),

            fn getId(context: *anyopaque, element: ?T) []const u8 {
                const self: *OptionalIdentity = @ptrCast(@alignCast(context));
                return self.base.get_id(self.base.context, element.?);
            }
        };

        const MapCallbacks = struct {
            model: *Self,
            user_create: ?Index.NodeCallback,
            user_delete: ?Index.NodeCallback,
            user_context: ?*anyopaque,

            fn create(context: *anyopaque, node: *Node) void {
                const self: *MapCallbacks = @ptrCast(@alignCast(context));
                if (node.element) |element| self.model.nodes.put(element, node) catch {};
                if (self.user_create) |callback| callback(self.user_context orelse context, node);
            }

            fn delete(context: *anyopaque, node: *Node) void {
                const self: *MapCallbacks = @ptrCast(@alignCast(context));
                if (node.element) |element| {
                    if (self.model.nodes.get(element)) |candidate| {
                        if (candidate == node) _ = self.model.nodes.remove(element);
                    }
                }
                if (self.user_delete) |callback| callback(self.user_context orelse context, node);
            }
        };

        const ObjectElementAdapter = struct {
            model: *Self,
            preserve: bool,

            pub fn getElement(_: ObjectElementAdapter, item: ObjectTreeElement(T)) ?T {
                return item.element;
            }

            pub fn getChildren(_: ObjectElementAdapter, item: ObjectTreeElement(T)) []const ObjectTreeElement(T) {
                return item.children;
            }

            /// Same result as the former two-step conversion:
            /// `ObjectTreeModel` resolved `collapsible ?? preserved ?? hasChildren`
            /// and `IndexTreeModel` then OR-ed in `hasChildren`.
            pub fn isCollapsible(self: ObjectElementAdapter, item: ObjectTreeElement(T), child_count: usize) bool {
                var collapsible = item.collapsible;
                if (collapsible == null and self.preserve) {
                    if (self.model.nodes.get(item.element)) |old| collapsible = old.collapsible;
                }
                return (collapsible orelse false) or child_count > 0;
            }

            pub fn isCollapsed(self: ObjectElementAdapter, item: ObjectTreeElement(T)) ?bool {
                if (item.collapsed) |value| return value;
                if (self.preserve) {
                    if (self.model.nodes.get(item.element)) |old| return old.collapsed;
                }
                return self.model.collapse_by_default;
            }
        };

        allocator: std.mem.Allocator,
        model: Index,
        nodes: std.HashMap(T, *Node, Context, 80),
        collapse_by_default: bool,

        pub fn init(allocator: std.mem.Allocator, user: []const u8, collapse_by_default: bool) !Self {
            return .{
                .allocator = allocator,
                .model = try Index.init(allocator, user, null, .{
                    .collapse_by_default = collapse_by_default,
                }),
                .nodes = std.HashMap(T, *Node, Context, 80).init(allocator),
                .collapse_by_default = collapse_by_default,
            };
        }

        pub fn deinit(self: *Self) void {
            self.nodes.deinit();
            self.model.deinit();
        }

        pub fn size(self: *const Self) usize {
            return self.nodes.count();
        }

        pub fn setChildren(
            self: *Self,
            element: ?T,
            children: []const ObjectTreeElement(T),
        ) !void {
            return self.setChildrenWithOptions(element, children, .{});
        }

        /// Port of upstream `ObjectTreeModel.setChildren` options: the identity
        /// provider enables smart splicing, while create/delete callbacks keep
        /// the element map in sync without rebuilding it from the whole tree.
        pub fn setChildrenWithOptions(
            self: *Self,
            element: ?T,
            children: []const ObjectTreeElement(T),
            options: SetChildrenOptions,
        ) !void {
            const parent = try self.getNode(element);
            var callbacks = MapCallbacks{
                .model = self,
                .user_create = options.on_did_create_node,
                .user_delete = options.on_did_delete_node,
                .user_context = options.callback_context,
            };
            var optional_identity: OptionalIdentity = undefined;
            var index_identity: ?tree.IdentityProvider(?T) = null;
            if (options.diff_identity_provider) |provider| {
                optional_identity = .{ .base = provider };
                index_identity = .{
                    .context = &optional_identity,
                    .get_id = OptionalIdentity.getId,
                };
            }
            const adapter = ObjectElementAdapter{
                .model = self,
                .preserve = true,
            };
            try self.model.spliceNodeFrom(
                parent,
                0,
                std.math.maxInt(usize),
                children,
                adapter,
                .{
                    .identity_provider = index_identity,
                    .diff_depth = options.diff_depth,
                    .on_did_create_node = MapCallbacks.create,
                    .on_did_delete_node = MapCallbacks.delete,
                    .callback_context = &callbacks,
                },
                true,
            );
        }

        /// Direct splice from an external adapter (used by `DataTree` and
        /// `CompressedObjectTreeModel` to avoid intermediate `ObjectTreeElement`
        /// allocations).
        pub fn spliceNodeFrom(
            self: *Self,
            parent: *Node,
            index: usize,
            delete_count: usize,
            children: anytype,
            adapter: anytype,
            options: SetChildrenOptions,
            comptime create_before_delete: bool,
        ) !void {
            var callbacks = MapCallbacks{
                .model = self,
                .user_create = options.on_did_create_node,
                .user_delete = options.on_did_delete_node,
                .user_context = options.callback_context,
            };
            var optional_identity: OptionalIdentity = undefined;
            var index_identity: ?tree.IdentityProvider(?T) = null;
            if (options.diff_identity_provider) |provider| {
                optional_identity = .{ .base = provider };
                index_identity = .{
                    .context = &optional_identity,
                    .get_id = OptionalIdentity.getId,
                };
            }
            try self.model.spliceNodeFrom(
                parent,
                index,
                delete_count,
                children,
                adapter,
                .{
                    .identity_provider = index_identity,
                    .diff_depth = options.diff_depth,
                    .on_did_create_node = MapCallbacks.create,
                    .on_did_delete_node = MapCallbacks.delete,
                    .callback_context = &callbacks,
                },
                create_before_delete,
            );
        }

        pub fn getNode(self: *Self, element: ?T) !*Node {
            if (element == null) return self.model.root;
            return self.nodes.get(element.?) orelse error.TreeNotFound;
        }

        pub fn has(self: *Self, element: ?T) bool {
            if (element == null) return true;
            return self.nodes.contains(element.?);
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            const node = try self.getNode(element);
            return self.model.getListIndex(node);
        }

        pub fn getListRenderCount(self: *Self, element: ?T) !usize {
            const node = try self.getNode(element);
            return self.model.getListRenderCount(node);
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            const node = self.getNode(element) catch return false;
            return node.collapsed;
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: bool, recursive: bool) !bool {
            const node = try self.getNode(element);
            return self.model.setCollapsedNode(node, collapsed, recursive);
        }

        /// Model-agnostic collapse entry point used by `AbstractTreeForModel`.
        pub fn setCollapsedElement(self: *Self, element: ?T, collapsed: bool, recursive: bool) !bool {
            return self.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            const node = self.getNode(element) catch return false;
            return node.collapsible;
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: bool) !bool {
            const node = try self.getNode(element);
            return self.model.setCollapsibleNode(node, collapsible);
        }

        pub fn expandTo(self: *Self, element: ?T) !void {
            const node = try self.getNode(element);
            try self.model.expandToNode(node);
        }

        pub fn collectRendered(self: *Self, out: *std.array_list.Managed(*Node)) !void {
            try self.model.collectRendered(out);
        }

        pub fn rerender(self: *Self, element: ?T) !void {
            const node = try self.getNode(element);
            try self.model.rerender(node);
        }

        pub fn refilter(self: *Self) !void {
            try self.model.refilter();
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(?T)) !void {
            try self.model.setFilter(filter);
        }
    };
}
