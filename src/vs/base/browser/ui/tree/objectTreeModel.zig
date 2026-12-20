// Port of `src/vs/base/browser/ui/tree/objectTreeModel.ts`.
//
// Terminal adaptation: the element map uses `std.HashMap` instead of a JS Map.
// Collapse-state preservation (`ObjectTreeElementCollapseState` +
// `nodes_by_identity`), `sorter`/`resort`, identity-aware smart splicing,
// incremental model/list splice events, and the index-tree projection follow
// upstream.
//
// Allocation optimizations: splices pass `ObjectTreeElement` directly through
// `IndexTreeModel.spliceNodeFrom` without building an intermediate `TreeElement`
// tree, collapse/collapsible/expandTo operate directly on the mapped `*Node`
// instead of allocating a temporary location path, `resolveCollapse` combines
// collapsible/collapsed state preservation into a single HashMap probe per
// created node, and `resort` reorders children in place.

const std = @import("std");
const event = @import("../../../common/event.zig");
const tree = @import("./tree.zig");
const index_model = @import("./indexTreeModel.zig");

pub fn ObjectTreeElement(comptime T: type) type {
    return struct {
        element: T,
        children: []const ObjectTreeElement(T) = &.{},
        collapsible: ?bool = null,
        collapsed: ?bool = null,
        collapse_state: ?tree.ObjectTreeElementCollapseState = null,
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

        pub const Options = struct {
            collapse_by_default: bool = false,
            allow_non_collapsible_parents: bool = false,
            auto_expand_single_children: bool = false,
            filter: ?tree.TreeFilter(?T) = null,
            sorter: ?tree.TreeSorter(T) = null,
            identity_provider: ?tree.IdentityProvider(T) = null,
        };

        pub const SetChildrenOptions = struct {
            diff_identity_provider: ?tree.IdentityProvider(T) = null,
            diff_depth: usize = 0,
            use_smart_adapter: bool = false,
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
                if (node.element) |element| {
                    self.model.nodes.putAssumeCapacity(element, node);
                    if (self.model.identity_provider) |id_prov| {
                        const id = id_prov.get_id(id_prov.context, element);
                        self.model.nodes_by_identity.putAssumeCapacity(id, node);
                    }
                }
                if (self.user_create) |callback| callback(self.user_context orelse context, node);
            }

            fn delete(context: *anyopaque, node: *Node) void {
                const self: *MapCallbacks = @ptrCast(@alignCast(context));
                if (node.element) |element| {
                    if (self.model.nodes.get(element)) |candidate| {
                        if (candidate == node) _ = self.model.nodes.remove(element);
                    }
                    if (self.model.identity_provider) |id_prov| {
                        const id = id_prov.get_id(id_prov.context, element);
                        if (self.model.nodes_by_identity.get(id)) |candidate| {
                            if (candidate == node) _ = self.model.nodes_by_identity.remove(id);
                        }
                    }
                }
                if (self.user_delete) |callback| callback(self.user_context orelse context, node);
            }
        };

        const CollapseResolution = struct {
            collapsible: bool,
            collapsed: ?bool,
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

            fn lookupOld(self: ObjectElementAdapter, element: T) ?*Node {
                if (self.model.nodes.get(element)) |old| return old;
                if (self.model.identity_provider) |id_prov| {
                    const id = id_prov.get_id(id_prov.context, element);
                    return self.model.nodes_by_identity.get(id);
                }
                return null;
            }

            /// Combines collapsible and collapsed resolution into a single
            /// HashMap probe per created node, matching upstream
            /// `ObjectTreeModel.preserveCollapseState`.
            pub fn resolveCollapse(self: ObjectElementAdapter, item: ObjectTreeElement(T), child_count: usize) CollapseResolution {
                const old: ?*Node = if (self.preserve) self.lookupOld(item.element) else null;

                const resolved_collapsed: ?bool = if (item.collapse_state) |state| switch (state) {
                    .expanded => false,
                    .collapsed => true,
                    .preserve_or_expanded => if (old) |n| n.collapsed else false,
                    .preserve_or_collapsed => if (old) |n| n.collapsed else true,
                } else if (item.collapsed) |value|
                    value
                else if (old) |n|
                    n.collapsed
                else
                    null;

                const collapsible_opt: ?bool = if (item.collapsible) |value|
                    value
                else if (old) |n|
                    n.collapsible
                else
                    null;

                var collapsible = collapsible_opt orelse (resolved_collapsed != null);
                if (!self.model.model.options.allow_non_collapsible_parents) {
                    collapsible = collapsible or child_count > 0;
                }
                return .{
                    .collapsible = collapsible,
                    .collapsed = resolved_collapsed,
                };
            }
        };

        allocator: std.mem.Allocator,
        model: Index,
        nodes: std.HashMap(T, *Node, Context, 80),
        nodes_by_identity: std.StringHashMap(*Node),
        identity_provider: ?tree.IdentityProvider(T) = null,
        sorter: ?tree.TreeSorter(T) = null,
        collapse_by_default: bool,

        pub fn init(allocator: std.mem.Allocator, user: []const u8, collapse_by_default: bool) !Self {
            return initWithOptions(allocator, user, .{
                .collapse_by_default = collapse_by_default,
            });
        }

        pub fn initWithOptions(allocator: std.mem.Allocator, user: []const u8, options: Options) !Self {
            return .{
                .allocator = allocator,
                .model = try Index.init(allocator, user, null, .{
                    .collapse_by_default = options.collapse_by_default,
                    .allow_non_collapsible_parents = options.allow_non_collapsible_parents,
                    .auto_expand_single_children = options.auto_expand_single_children,
                    .filter = options.filter,
                }),
                .nodes = std.HashMap(T, *Node, Context, 80).init(allocator),
                .nodes_by_identity = std.StringHashMap(*Node).init(allocator),
                .identity_provider = options.identity_provider,
                .sorter = options.sorter,
                .collapse_by_default = options.collapse_by_default,
            };
        }

        pub fn deinit(self: *Self) void {
            self.nodes_by_identity.deinit();
            self.nodes.deinit();
            self.model.deinit();
        }

        pub fn onDidSpliceModel(self: *Self) *event.Emitter(Index.ModelSpliceEvent) {
            return &self.model.on_did_splice_model;
        }

        pub fn onDidSpliceRenderedNodes(self: *Self) *event.Emitter(Index.ListSpliceData) {
            return &self.model.on_did_splice_rendered_nodes;
        }

        pub fn onDidChangeCollapseState(self: *Self) *event.Emitter(Index.CollapseStateEvent) {
            return &self.model.on_did_change_collapse_state;
        }

        pub fn onDidChangeRenderNodeCount(self: *Self) *event.Emitter(*Node) {
            return &self.model.on_did_change_render_node_count;
        }

        pub fn size(self: *const Self) usize {
            return self.nodes.count();
        }

        fn countInputElements(items: []const ObjectTreeElement(T)) usize {
            var total: usize = items.len;
            for (items) |item| {
                if (item.children.len > 0) total += countInputElements(item.children);
            }
            return total;
        }

        fn restoreSubtreeInMaps(self: *Self, node: *Node) void {
            if (node.element) |element| {
                self.nodes.putAssumeCapacity(element, node);
                if (self.identity_provider) |id_prov| {
                    const id = id_prov.get_id(id_prov.context, element);
                    self.nodes_by_identity.putAssumeCapacity(id, node);
                }
            }
            for (node.children.items) |child| self.restoreSubtreeInMaps(child);
        }

        fn sortInputRecursive(
            allocator: std.mem.Allocator,
            items: []const ObjectTreeElement(T),
            sorter: tree.TreeSorter(T),
        ) ![]ObjectTreeElement(T) {
            if (items.len == 0) return &.{};
            const copy = try allocator.alloc(ObjectTreeElement(T), items.len);
            for (items, 0..) |item, i| {
                copy[i] = item;
                if (item.children.len > 0) {
                    copy[i].children = try sortInputRecursive(allocator, item.children, sorter);
                }
            }
            const SortCtx = struct {
                s: tree.TreeSorter(T),
                fn lessThan(ctx: @This(), a: ObjectTreeElement(T), b: ObjectTreeElement(T)) bool {
                    return ctx.s.compare(ctx.s.context, a.element, b.element) < 0;
                }
            };
            std.mem.sort(ObjectTreeElement(T), copy, SortCtx{ .s = sorter }, SortCtx.lessThan);
            return copy;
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

            var sort_arena: ?std.heap.ArenaAllocator = null;
            defer if (sort_arena) |*arena| arena.deinit();
            const effective_children: []const ObjectTreeElement(T) = if (self.sorter) |sorter| blk: {
                sort_arena = std.heap.ArenaAllocator.init(self.allocator);
                break :blk try sortInputRecursive(sort_arena.?.allocator(), children, sorter);
            } else children;

            const incoming = countInputElements(effective_children);
            if (incoming > 0) {
                try self.nodes.ensureUnusedCapacity(@intCast(incoming));
                if (self.identity_provider != null) {
                    try self.nodes_by_identity.ensureUnusedCapacity(@intCast(incoming));
                }
            }
            errdefer for (parent.children.items) |child| self.restoreSubtreeInMaps(child);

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
                effective_children,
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

        /// Direct splice from an external adapter (used by `DataTree`,
        /// `AsyncDataTree`, and `CompressedObjectTreeModel` to avoid
        /// intermediate `ObjectTreeElement` allocations).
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
            const incoming = countAdapterElements(children, adapter);
            if (incoming > 0) {
                try self.nodes.ensureUnusedCapacity(@intCast(incoming));
                if (self.identity_provider != null) {
                    try self.nodes_by_identity.ensureUnusedCapacity(@intCast(incoming));
                }
            }
            errdefer for (parent.children.items) |child| self.restoreSubtreeInMaps(child);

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
                    .use_smart_adapter = options.use_smart_adapter,
                    .on_did_create_node = MapCallbacks.create,
                    .on_did_delete_node = MapCallbacks.delete,
                    .callback_context = &callbacks,
                },
                create_before_delete,
            );
        }

        fn countAdapterElements(items: anytype, adapter: anytype) usize {
            var total: usize = items.len;
            for (items) |item| {
                const sub = adapter.getChildren(item);
                if (sub.len > 0) total += countAdapterElements(sub, adapter);
            }
            return total;
        }

        /// Port of `ObjectTreeModel.resort`: reorders children in place under
        /// `element` (or root when `null`) using `self.sorter` and emits a
        /// surgical rendered-nodes splice.
        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            const sorter = self.sorter orelse return;
            const node = try self.getNode(element);
            sortNodeChildren(node, sorter, recursive);
            try self.model.notifyChildrenReordered(node, recursive);
        }

        fn sortNodeChildren(parent: *Node, sorter: tree.TreeSorter(T), recursive: bool) void {
            const SortCtx = struct {
                s: tree.TreeSorter(T),
                fn lessThan(ctx: @This(), a: *Node, b: *Node) bool {
                    const ae = a.element orelse return false;
                    const be = b.element orelse return false;
                    return ctx.s.compare(ctx.s.context, ae, be) < 0;
                }
            };
            if (parent.children.items.len > 1) {
                std.mem.sort(*Node, parent.children.items, SortCtx{ .s = sorter }, SortCtx.lessThan);
            }
            if (recursive) {
                for (parent.children.items) |child| sortNodeChildren(child, sorter, true);
            }
        }

        pub fn getNode(self: *Self, element: ?T) !*Node {
            if (element == null) return self.model.root;
            return self.nodes.get(element.?) orelse error.TreeNotFound;
        }

        /// Port of `ObjectTreeModel.has`: returns false for `null` (root is not
        /// in `this.nodes` upstream).
        pub fn has(self: *const Self, element: ?T) bool {
            const value = element orelse return false;
            return self.nodes.contains(value);
        }

        pub fn getNodeLocation(_: *const Self, node: *const Node) ?T {
            return node.element;
        }

        pub fn getParentNodeLocation(self: *Self, element: ?T) !?T {
            const value = element orelse return error.InvalidTreeLocation;
            const node = self.nodes.get(value) orelse return error.TreeNotFound;
            const parent = node.parent orelse return null;
            return parent.element;
        }

        pub fn getFirstElementChild(self: *Self, element: ?T) !?T {
            const node = try self.getNode(element);
            return self.model.getFirstElementChild(node) orelse null;
        }

        pub fn getLastElementAncestor(self: *Self, element: ?T) !?T {
            const node = try self.getNode(element);
            return self.model.getLastElementAncestor(node) orelse null;
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            const node = try self.getNode(element);
            return self.model.getListIndex(node);
        }

        pub fn getListIndexNode(self: *const Self, node: *const Node) ?usize {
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

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            const node = try self.getNode(element);
            return self.model.setCollapsedNode(node, collapsed, recursive);
        }

        pub fn setCollapsedNode(self: *Self, node: *Node, collapsed: ?bool, recursive: bool) !bool {
            return self.model.setCollapsedNode(node, collapsed, recursive);
        }

        /// Model-agnostic collapse entry point used by `AbstractTreeForModel`.
        pub fn setCollapsedElement(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            return self.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            const node = self.getNode(element) catch return false;
            return node.collapsible;
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: ?bool) !bool {
            const node = try self.getNode(element);
            return self.model.setCollapsibleNode(node, collapsible);
        }

        pub fn expandTo(self: *Self, element: ?T) !void {
            const node = try self.getNode(element);
            try self.model.expandToNode(node);
        }

        pub fn collectRendered(self: *const Self, allocator: std.mem.Allocator, out: *std.ArrayList(*Node)) !void {
            try self.model.collectRendered(allocator, out);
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
