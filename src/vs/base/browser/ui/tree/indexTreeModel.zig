// Port of `src/vs/base/browser/ui/tree/indexTreeModel.ts`.
//
// Terminal adaptation: `TFilterData` generics and the microtask
// `refilterDelayer` are omitted (when an ancestor has `TreeVisibility.recurse`,
// `refilter` runs synchronously after the splice so synchronous terminal tests
// and views observe consistent visibility immediately). Storage is a pooled
// node tree instead of JS objects.
//
// Upstream event & splice architecture: `splice`, `setCollapsed`,
// `setCollapsible`, `expandTo`, `rerender` and `refilter` emit surgical
// `on_did_splice_rendered_nodes`, `on_did_splice_model`,
// `on_did_change_collapse_state` and `on_did_change_render_node_count` events
// (with `EventBufferer` coalescing collapse/render-count updates) so views can
// splice their `ListView` incrementally in O(delta) without flattening the
// whole tree.
//
// Allocation optimizations: nodes are slab-allocated and recycled through a
// `MemoryPool(Node)`, child pointer buffers are rounded up to power-of-2 bucket
// sizes and recycled by size class, smart splicing strips matching
// prefixes/suffixes in place before allocating a diff map, and `spliceNodeFrom`
// allows higher layers (`ObjectTreeModel`, `CompressedObjectTreeModel`,
// `DataTree`, `AsyncDataTree`) to construct nodes directly without intermediate
// element trees or heap-allocated location paths.

const std = @import("std");
const event = @import("../../../common/event.zig");
const tree = @import("./tree.zig");

pub fn IndexTreeModel(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Element = tree.TreeElement(T);

        pub const Node = struct {
            element: T,
            parent: ?*Node = null,
            children: std.ArrayList(*Node) = .empty,
            depth: usize,
            /// Index inside `parent.children.items` (0 for root). Maintained on
            /// splice so `getNodeLocation` is O(depth) and `getListIndex` never
            /// compares pointers while summing preceding siblings.
            index_in_parent: usize = 0,
            visible_children_count: usize = 0,
            visible_child_index: i64 = -1,
            collapsible: bool = false,
            collapsed: bool = false,
            render_node_count: usize = 0,
            visibility: tree.TreeVisibility = .visible,
            visible: bool = true,
        };

        pub const Options = struct {
            collapse_by_default: bool = false,
            allow_non_collapsible_parents: bool = false,
            filter: ?tree.TreeFilter(T) = null,
            auto_expand_single_children: bool = false,
        };

        pub const NodeCallback = *const fn (context: *anyopaque, node: *Node) void;
        pub const SpliceOptions = struct {
            identity_provider: ?tree.IdentityProvider(T) = null,
            diff_depth: usize = 0,
            use_smart_adapter: bool = false,
            on_did_create_node: ?NodeCallback = null,
            on_did_delete_node: ?NodeCallback = null,
            callback_context: ?*anyopaque = null,
        };

        pub const CollapseStateEvent = tree.CollapseStateChangeEvent(Node);
        pub const ListSpliceData = tree.TreeListSpliceData(Node);
        pub const ModelSpliceEvent = tree.TreeModelSpliceEvent(Node);

        const children_bucket_count = 11; // 2^0 .. 2^10 (1 .. 1024)
        const max_pooled_per_bucket = 256;

        allocator: std.mem.Allocator,
        user: []const u8,
        root: *Node,
        options: Options,
        event_bufferer: event.EventBufferer,
        on_did_splice_model: event.Emitter(ModelSpliceEvent),
        on_did_splice_rendered_nodes: event.Emitter(ListSpliceData),
        on_did_change_collapse_state: event.Emitter(CollapseStateEvent),
        on_did_change_render_node_count: event.Emitter(*Node),
        node_pool: std.heap.MemoryPool(Node) = .empty,
        children_pool: [children_bucket_count]std.ArrayList([]*Node) = @splat(.empty),
        /// Reusable scratch buffer for incremental list-splice payloads.
        list_insert_scratch: std.ArrayList(*Node) = .empty,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            root_element: T,
            options: Options,
        ) !Self {
            var model = Self{
                .allocator = allocator,
                .user = user,
                .root = undefined,
                .options = options,
                .event_bufferer = event.EventBufferer.init(allocator),
                .on_did_splice_model = event.Emitter(ModelSpliceEvent).init(allocator),
                .on_did_splice_rendered_nodes = event.Emitter(ListSpliceData).init(allocator),
                .on_did_change_collapse_state = event.Emitter(CollapseStateEvent).init(allocator),
                .on_did_change_render_node_count = event.Emitter(*Node).init(allocator),
            };
            errdefer {
                model.event_bufferer.deinit();
                model.on_did_splice_model.deinit();
                model.on_did_splice_rendered_nodes.deinit();
                model.on_did_change_collapse_state.deinit();
                model.on_did_change_render_node_count.deinit();
                model.node_pool.deinit(allocator);
            }
            const root = try model.node_pool.create(allocator);
            root.* = .{
                .element = root_element,
                .depth = 0,
                .visibility = .visible,
                .visible = true,
                .render_node_count = 0,
            };
            model.root = root;
            return model;
        }

        pub fn deinit(self: *Self) void {
            self.on_did_change_collapse_state.setEventBufferer(null);
            self.on_did_change_render_node_count.setEventBufferer(null);
            self.on_did_splice_model.deinit();
            self.on_did_splice_rendered_nodes.deinit();
            self.on_did_change_collapse_state.deinit();
            self.on_did_change_render_node_count.deinit();
            self.event_bufferer.deinit();
            self.freeLiveChildren(self.root);
            for (&self.children_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.list_insert_scratch.deinit(self.allocator);
            self.node_pool.deinit(self.allocator);
        }

        fn beginBufferedEvents(self: *Self) void {
            self.on_did_change_collapse_state.setEventBufferer(&self.event_bufferer);
            self.on_did_change_render_node_count.setEventBufferer(&self.event_bufferer);
            self.event_bufferer.begin();
        }

        fn endBufferedEvents(self: *Self) anyerror!void {
            defer if (!self.event_bufferer.isBuffering()) {
                self.on_did_change_collapse_state.setEventBufferer(null);
                self.on_did_change_render_node_count.setEventBufferer(null);
            };
            try self.event_bufferer.end();
        }

        fn freeLiveChildren(self: *Self, node: *Node) void {
            for (node.children.items) |child| self.freeLiveChildren(child);
            node.children.deinit(self.allocator);
        }

        fn bucketForCapacity(cap: usize) ?usize {
            if (cap == 0 or cap > 1024) return null;
            // Exact power-of-two capacity bucket: 2^b for b in 0..10.
            if (!std.math.isPowerOfTwo(cap)) return null;
            return std.math.log2_int(usize, cap);
        }

        fn bucketIndexForRequest(count: usize) ?usize {
            if (count == 0 or count > 1024) return null;
            const pow2 = std.math.ceilPowerOfTwo(usize, count) catch return null;
            return std.math.log2_int(usize, pow2);
        }

        fn allocChildren(self: *Self, count: usize) !std.ArrayList(*Node) {
            if (count == 0) return .empty;
            if (bucketIndexForRequest(count)) |b| {
                if (self.children_pool[b].pop()) |buf| {
                    return .initBuffer(buf);
                }
                const cap: usize = @as(usize, 1) << @intCast(b);
                return .initBuffer(try self.allocator.alloc(*Node, cap));
            }
            return .initBuffer(try self.allocator.alloc(*Node, count));
        }

        fn recycleChildren(self: *Self, children: *std.ArrayList(*Node)) void {
            if (children.capacity == 0) return;
            const buf = children.allocatedSlice();
            children.* = .empty;
            if (bucketForCapacity(buf.len)) |b| {
                if (self.children_pool[b].items.len < max_pooled_per_bucket) {
                    self.children_pool[b].append(self.allocator, buf) catch {
                        self.allocator.free(buf);
                    };
                    return;
                }
            }
            self.allocator.free(buf);
        }

        fn notifyDeleteRecursive(self: *Self, node: *Node, options: SpliceOptions) void {
            if (options.on_did_delete_node) |callback| {
                const context = options.callback_context orelse @as(*anyopaque, @ptrCast(self));
                callback(context, node);
            }
            for (node.children.items) |child| self.notifyDeleteRecursive(child, options);
        }

        fn freeNodeSubtree(self: *Self, node: *Node) void {
            for (node.children.items) |child| self.freeNodeSubtree(child);
            self.recycleChildren(&node.children);
            self.node_pool.destroy(node);
        }

        fn destroyNodeWithOptions(self: *Self, node: *Node, options: SpliceOptions) void {
            self.notifyDeleteRecursive(node, options);
            self.freeNodeSubtree(node);
        }

        pub fn getNode(self: *Self, location: []const usize) tree.TreeError!*Node {
            var node = self.root;
            for (location) |index| {
                if (index >= node.children.items.len) return error.TreeNotFound;
                node = node.children.items[index];
            }
            return node;
        }

        pub fn has(self: *Self, location: []const usize) bool {
            _ = self.getNode(location) catch return false;
            return true;
        }

        /// Port of `IndexTreeModel.getNodeLocation`: returns the index path
        /// from root to `node` into `out` in O(depth).
        pub fn getNodeLocation(_: *const Self, node: *const Node, out: *std.ArrayList(usize), allocator: std.mem.Allocator) !void {
            out.clearRetainingCapacity();
            var current = node;
            while (current.parent) |parent| {
                try out.append(allocator, current.index_in_parent);
                current = parent;
            }
            std.mem.reverse(usize, out.items);
        }

        /// Port of `IndexTreeModel.getParentNodeLocation`.
        pub fn getParentNodeLocation(location: []const usize) ?[]const usize {
            if (location.len == 0) return null;
            return location[0 .. location.len - 1];
        }

        const DirectAdapter = struct {
            pub fn getElement(_: DirectAdapter, item: Element) T {
                return item.element;
            }
            pub fn getChildren(_: DirectAdapter, item: Element) []const Element {
                return item.children;
            }
            pub fn getCollapsible(_: DirectAdapter, item: Element) ?bool {
                return item.collapsible;
            }
            pub fn isCollapsed(_: DirectAdapter, item: Element) ?bool {
                return item.collapsed;
            }
        };

        fn filterNode(self: *Self, node: *Node, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
            const filter = self.options.filter orelse return .visible;
            return filter.filter(filter.context, node.element, parent_visibility);
        }

        /// Port of `IndexTreeModel.createTreeNode`: filters the node, builds
        /// its subtree, computes `visible_children_count`, `visible_child_index`,
        /// `visible`, and `render_node_count`, appends visible revealed nodes to
        /// `list_insert`, and invokes `on_did_create_node` once complete.
        fn createNodeFrom(
            self: *Self,
            parent: *Node,
            item: anytype,
            adapter: anytype,
            parent_visibility: tree.TreeVisibility,
            revealed: bool,
            list_insert: ?*std.ArrayList(*Node),
            options: SpliceOptions,
        ) !*Node {
            const node = try self.node_pool.create(self.allocator);
            errdefer self.node_pool.destroy(node);

            const child_items = adapter.getChildren(item);
            const element_value = if (@hasDecl(@TypeOf(adapter), "createElement"))
                try adapter.createElement(item)
            else
                adapter.getElement(item);

            const collapsed_opt: ?bool = if (@hasDecl(@TypeOf(adapter), "resolveCollapse"))
                undefined
            else
                adapter.isCollapsed(item);
            const resolved_collapse = if (@hasDecl(@TypeOf(adapter), "resolveCollapse"))
                adapter.resolveCollapse(item, child_items.len)
            else
                .{
                    .collapsible = if (@hasDecl(@TypeOf(adapter), "getCollapsible"))
                        adapter.getCollapsible(item) orelse (collapsed_opt != null)
                    else
                        adapter.isCollapsible(item, child_items.len),
                    .collapsed = collapsed_opt,
                };
            const initial_collapsible: bool = resolved_collapse.collapsible;
            const final_collapsed: bool = resolved_collapse.collapsed orelse self.options.collapse_by_default;

            var node_children = try self.allocChildren(child_items.len);
            errdefer {
                for (node_children.items) |child| self.destroyNodeWithOptions(child, options);
                self.recycleChildren(&node_children);
            }

            node.* = .{
                .element = element_value,
                .parent = parent,
                .children = .empty,
                .depth = parent.depth + 1,
                .collapsible = initial_collapsible,
                .collapsed = final_collapsed,
                .render_node_count = 1,
                .visibility = .visible,
                .visible = true,
            };

            const visibility = self.filterNode(node, parent_visibility);
            node.visibility = visibility;

            const list_start_len = if (list_insert) |buf| buf.items.len else 0;
            if (revealed) {
                if (list_insert) |buf| try buf.append(self.allocator, node);
            }
            errdefer if (revealed) {
                if (list_insert) |buf| buf.items.len = list_start_len;
            };

            const child_revealed = revealed and visibility != .hidden and !node.collapsed;
            var visible_children_count: usize = 0;
            var render_node_count: usize = 1;

            for (child_items, 0..) |child_item, i| {
                const child_node = try self.createNodeFrom(
                    node,
                    child_item,
                    adapter,
                    visibility,
                    child_revealed,
                    list_insert,
                    options,
                );
                child_node.index_in_parent = i;
                node_children.appendAssumeCapacity(child_node);
                render_node_count += child_node.render_node_count;
                if (child_node.visible) {
                    child_node.visible_child_index = @intCast(visible_children_count);
                    visible_children_count += 1;
                }
            }
            node.children = node_children;

            if (!self.options.allow_non_collapsible_parents) {
                node.collapsible = node.collapsible or node.children.items.len > 0;
            }
            node.visible_children_count = visible_children_count;
            node.visible = if (visibility == .recurse)
                visible_children_count > 0
            else
                (visibility == .visible);

            if (!node.visible) {
                node.render_node_count = 0;
                if (revealed) {
                    if (list_insert) |buf| buf.items.len = list_start_len;
                }
            } else if (!node.collapsed) {
                node.render_node_count = render_node_count;
            }

            if (options.on_did_create_node) |callback| {
                const context = options.callback_context orelse @as(*anyopaque, @ptrCast(self));
                callback(context, node);
            }
            return node;
        }

        const ParentRevealState = struct {
            revealed: bool,
            visible: bool,
            list_index: usize,
        };

        /// Computes whether `parent`'s child slot at `index` is revealed and
        /// visible, and when `compute_list_index` is true, its flat list index.
        fn parentRevealState(self: *const Self, parent: *const Node, index: usize, compute_list_index: bool) ParentRevealState {
            var revealed = true;
            var visible = true;
            var current: ?*const Node = parent;
            while (current) |node| : (current = node.parent) {
                if (node.collapsed) revealed = false;
                if (!node.visible) visible = false;
                if (!revealed or !visible) {
                    return .{ .revealed = revealed, .visible = visible, .list_index = 0 };
                }
            }
            if (!compute_list_index) {
                return .{ .revealed = true, .visible = true, .list_index = 0 };
            }
            var list_index: usize = 0;
            for (parent.children.items[0..index]) |sibling| {
                list_index += sibling.render_node_count;
            }
            if (parent != self.root) {
                list_index += 1;
                var cur = parent;
                while (cur.parent) |p| {
                    for (p.children.items[0..cur.index_in_parent]) |sibling| {
                        list_index += sibling.render_node_count;
                    }
                    if (p != self.root) list_index += 1;
                    cur = p;
                }
            }
            return .{ .revealed = true, .visible = true, .list_index = list_index };
        }

        fn maybeRefilterRecurseAncestors(self: *Self, start: *Node) !void {
            if (self.options.filter == null) return;
            var cur: ?*Node = start;
            while (cur) |node| : (cur = node.parent) {
                if (node.visibility == .recurse) {
                    try self.refilter();
                    return;
                }
            }
        }

        fn updateChildIndices(parent: *Node, from_index: usize) void {
            for (parent.children.items[from_index..], from_index..) |child, i| {
                child.index_in_parent = i;
            }
        }

        fn updateVisibleChildIndicesAfterSplice(
            parent: *Node,
            splice_index: usize,
            inserted_count: usize,
            deleted_visible_count: usize,
        ) void {
            // Find the visible child index right before `splice_index`.
            var visible_start: usize = 0;
            var i: usize = splice_index;
            while (i > 0) {
                i -= 1;
                const child = parent.children.items[i];
                if (child.visible) {
                    visible_start = @as(usize, @intCast(child.visible_child_index)) + 1;
                    break;
                }
            }

            var inserted_visible: usize = 0;
            for (parent.children.items[splice_index .. splice_index + inserted_count]) |child| {
                if (child.visible) {
                    child.visible_child_index = @intCast(visible_start + inserted_visible);
                    inserted_visible += 1;
                } else {
                    child.visible_child_index = -1;
                }
            }

            const delta: i64 = @as(i64, @intCast(inserted_visible)) - @as(i64, @intCast(deleted_visible_count));
            if (delta != 0) {
                for (parent.children.items[splice_index + inserted_count ..]) |child| {
                    if (child.visible) {
                        child.visible_child_index += delta;
                    }
                }
            }
            parent.visible_children_count = @intCast(@as(i64, @intCast(parent.visible_children_count)) + delta);
        }

        /// Replaces `delete_count` children at `location` with `children`.
        /// `location` is the parent path; the last index is the insertion point.
        pub fn splice(
            self: *Self,
            location: []const usize,
            delete_count: usize,
            children: []const Element,
        ) !void {
            return self.spliceWithOptions(location, delete_count, children, .{});
        }

        pub fn spliceWithOptions(
            self: *Self,
            location: []const usize,
            delete_count: usize,
            children: []const Element,
            options: SpliceOptions,
        ) !void {
            if (location.len == 0) return error.InvalidTreeLocation;
            const parent_location = location[0 .. location.len - 1];
            const parent = try self.getNode(parent_location);
            const index = location[location.len - 1];
            try self.spliceNodeFrom(parent, index, delete_count, children, DirectAdapter{}, options, false);
        }

        /// Direct node-targeted splice accepting any input slice + comptime adapter.
        /// When `create_before_delete` is true, new nodes are created before old
        /// siblings are notified/destroyed so callers (e.g. `ObjectTreeModel`)
        /// can read preserved collapse state from existing nodes without building
        /// an intermediate element tree.
        pub fn spliceNodeFrom(
            self: *Self,
            parent: *Node,
            index: usize,
            delete_count: usize,
            children: anytype,
            adapter: anytype,
            options: SpliceOptions,
            comptime create_before_delete: bool,
        ) !void {
            if (index > parent.children.items.len) return error.InvalidTreeLocation;

            const end = if (delete_count >= parent.children.items.len - index)
                parent.children.items.len
            else
                index + delete_count;

            if ((comptime @hasDecl(@TypeOf(adapter), "matchesNode")) and options.use_smart_adapter) {
                try self.spliceSmartAdapter(parent, index, end, children, adapter, options.diff_depth, options);
            } else if ((comptime @hasDecl(@TypeOf(adapter), "getElement")) and options.identity_provider != null) {
                try self.spliceSmartFrom(parent, index, end, children, adapter, options.identity_provider.?, options.diff_depth, options);
            } else {
                try self.spliceSimpleRange(parent, index, end, children, adapter, options, create_before_delete);
            }
        }

        fn spliceSimpleRange(
            self: *Self,
            parent: *Node,
            index: usize,
            end: usize,
            children: anytype,
            adapter: anytype,
            options: SpliceOptions,
            comptime create_before_delete: bool,
        ) !void {
            const deleted = end - index;
            const added = children.len;
            if (deleted == 0 and added == 0) return;

            const need_list_splice = self.on_did_splice_rendered_nodes.hasListeners();
            const need_model_splice = self.on_did_splice_model.hasListeners();
            const state = self.parentRevealState(parent, index, need_list_splice);
            const collect_list = need_list_splice and state.revealed and state.visible;
            const list_start_len = self.list_insert_scratch.items.len;
            defer self.list_insert_scratch.items.len = list_start_len;

            const parent_vis: tree.TreeVisibility = if (parent.visible) .visible else .hidden;

            // Fast path when deleting without model listeners and not needing create_before_delete:
            // destroy old nodes first so they return to the pool before creating new ones,
            // avoiding 2x peak memory on full refreshes.
            if (!create_before_delete and !need_model_splice) {
                var deleted_render_count: usize = 0;
                var deleted_visible_count: usize = 0;
                for (parent.children.items[index..end]) |child| {
                    if (child.visible) {
                        deleted_render_count += child.render_node_count;
                        deleted_visible_count += 1;
                    }
                    self.destroyNodeWithOptions(child, options);
                }

                const old_len = parent.children.items.len;
                const new_len = old_len - deleted + added;
                const tail_len = old_len - end;

                if (new_len == 0) {
                    self.recycleChildren(&parent.children);
                } else {
                    if (parent.children.capacity < new_len) {
                        if (old_len == deleted) {
                            self.recycleChildren(&parent.children);
                            parent.children = try self.allocChildren(new_len);
                        } else {
                            try parent.children.ensureTotalCapacity(self.allocator, new_len);
                        }
                    }

                    if (added != deleted and tail_len > 0) {
                        const items = parent.children.allocatedSlice();
                        if (added > deleted) {
                            std.mem.copyBackwards(*Node, items[index + added .. new_len], items[end..old_len]);
                        } else {
                            std.mem.copyForwards(*Node, items[index + added .. new_len], items[end..old_len]);
                        }
                    }

                    var created: usize = 0;
                    errdefer {
                        const items = parent.children.allocatedSlice();
                        for (items[index .. index + created]) |node| {
                            self.destroyNodeWithOptions(node, options);
                        }
                        if (tail_len > 0) {
                            std.mem.copyForwards(*Node, items[index .. index + tail_len], items[index + added .. new_len]);
                        }
                        parent.children.items.len = index + tail_len;
                        updateChildIndices(parent, index);
                    }

                    const items = parent.children.allocatedSlice();
                    for (children, 0..) |child_item, i| {
                        const node = try self.createNodeFrom(
                            parent,
                            child_item,
                            adapter,
                            parent_vis,
                            state.revealed,
                            if (collect_list) &self.list_insert_scratch else null,
                            options,
                        );
                        node.index_in_parent = index + i;
                        items[index + i] = node;
                        created = i + 1;
                    }
                    parent.children.items.len = new_len;
                    if (added != deleted) updateChildIndices(parent, index + added);
                }

                var inserted_render_count: usize = 0;
                for (parent.children.items[index .. index + added]) |child| {
                    inserted_render_count += child.render_node_count;
                }
                updateVisibleChildIndicesAfterSplice(parent, index, added, deleted_visible_count);

                if (parent.visible and !parent.collapsed) {
                    const old_count = parent.render_node_count;
                    const delta: isize = @as(isize, @intCast(inserted_render_count)) - @as(isize, @intCast(deleted_render_count));
                    parent.render_node_count = @intCast(@as(isize, @intCast(old_count)) + delta);
                    self.propagateRenderCountDelta(parent.parent, old_count, parent.render_node_count);
                    if (delta != 0) try self.on_did_change_render_node_count.fire(parent);
                }

                if (collect_list) {
                    try self.on_did_splice_rendered_nodes.fire(.{
                        .start = state.list_index,
                        .delete_count = deleted_render_count,
                        .elements = self.list_insert_scratch.items[list_start_len..],
                    });
                }

                try self.maybeRefilterRecurseAncestors(parent);
                return;
            }

            // General path (either `create_before_delete` or `on_did_splice_model` has listeners):
            // Create new nodes into a local stack/heap buffer, swap them in, keep deleted
            // nodes alive while firing `on_did_splice_rendered_nodes` and `on_did_splice_model`,
            // then destroy the deleted nodes back into the pool.
            var new_stack: [64]*Node = undefined;
            var new_heap: std.ArrayList(*Node) = .empty;
            defer new_heap.deinit(self.allocator);
            const new_nodes: []*Node = if (added <= new_stack.len)
                new_stack[0..added]
            else blk: {
                try new_heap.resize(self.allocator, added);
                break :blk new_heap.items;
            };

            var created: usize = 0;
            errdefer {
                for (new_nodes[0..created]) |node| {
                    self.destroyNodeWithOptions(node, options);
                }
            }
            for (children, 0..) |child_item, i| {
                const node = try self.createNodeFrom(
                    parent,
                    child_item,
                    adapter,
                    parent_vis,
                    state.revealed,
                    if (collect_list) &self.list_insert_scratch else null,
                    options,
                );
                node.index_in_parent = index + i;
                new_nodes[i] = node;
                created = i + 1;
            }

            // Copy out deleted node pointers so we can release them AFTER firing model splice events.
            var del_stack: [64]*Node = undefined;
            var del_heap: std.ArrayList(*Node) = .empty;
            defer del_heap.deinit(self.allocator);
            const deleted_nodes: []*Node = if (deleted <= del_stack.len)
                del_stack[0..deleted]
            else blk: {
                try del_heap.resize(self.allocator, deleted);
                break :blk del_heap.items;
            };
            @memcpy(deleted_nodes, parent.children.items[index..end]);

            const old_len = parent.children.items.len;
            const new_len = old_len - deleted + added;
            if (new_len == 0) {
                self.recycleChildren(&parent.children);
            } else {
                try self.replaceChildRange(parent, index, end, new_nodes);
            }

            // After `replaceChildRange` succeeds, `new_nodes` are owned by `parent.children`
            // and `deleted_nodes` must always be freed.
            created = 0;
            defer for (deleted_nodes) |node| self.freeNodeSubtree(node);

            var deleted_render_count: usize = 0;
            var deleted_visible_count: usize = 0;
            for (deleted_nodes) |child| {
                if (child.visible) {
                    deleted_render_count += child.render_node_count;
                    deleted_visible_count += 1;
                }
                self.notifyDeleteRecursive(child, options);
            }

            var inserted_render_count: usize = 0;
            for (new_nodes) |child| {
                inserted_render_count += child.render_node_count;
            }
            updateVisibleChildIndicesAfterSplice(parent, index, added, deleted_visible_count);

            if (parent.visible and !parent.collapsed) {
                const old_count = parent.render_node_count;
                const delta: isize = @as(isize, @intCast(inserted_render_count)) - @as(isize, @intCast(deleted_render_count));
                parent.render_node_count = @intCast(@as(isize, @intCast(old_count)) + delta);
                self.propagateRenderCountDelta(parent.parent, old_count, parent.render_node_count);
                if (delta != 0) try self.on_did_change_render_node_count.fire(parent);
            }

            if (collect_list) {
                try self.on_did_splice_rendered_nodes.fire(.{
                    .start = state.list_index,
                    .delete_count = deleted_render_count,
                    .elements = self.list_insert_scratch.items[list_start_len..],
                });
            }

            if (need_model_splice) {
                try self.on_did_splice_model.fire(.{
                    .inserted_nodes = new_nodes,
                    .deleted_nodes = deleted_nodes,
                });
            }

            try self.maybeRefilterRecurseAncestors(parent);
        }

        fn spliceSmartFrom(
            self: *Self,
            parent: *Node,
            index: usize,
            end: usize,
            children: anytype,
            adapter: anytype,
            provider: tree.IdentityProvider(T),
            depth: usize,
            options: SpliceOptions,
        ) !void {
            const old_slice = parent.children.items[index..end];
            const old_len = old_slice.len;
            const new_len = children.len;

            if (new_len == 0) {
                if (old_len > 0) {
                    try self.spliceSimpleRange(parent, index, end, children, adapter, options, false);
                }
                return;
            }
            if (old_len == 0) {
                try self.spliceSimpleRange(parent, index, end, children, adapter, options, false);
                return;
            }

            // Fast path: match unchanged prefix in place with zero allocations.
            var prefix: usize = 0;
            while (prefix < old_len and prefix < new_len) : (prefix += 1) {
                const old_node = old_slice[prefix];
                const new_item = children[prefix];
                const old_id = provider.get_id(provider.context, old_node.element);
                const new_id = provider.get_id(provider.context, adapter.getElement(new_item));
                if (!std.mem.eql(u8, old_id, new_id)) break;
                if (depth > 0) {
                    const grand_children = adapter.getChildren(new_item);
                    try self.spliceSmartFrom(old_node, 0, old_node.children.items.len, grand_children, adapter, provider, depth - 1, options);
                }
            }
            if (prefix == old_len and prefix == new_len) return;

            // Match unchanged suffix in place with zero allocations.
            var suffix: usize = 0;
            while (suffix < old_len - prefix and suffix < new_len - prefix) : (suffix += 1) {
                const old_node = old_slice[old_len - 1 - suffix];
                const new_item = children[new_len - 1 - suffix];
                const old_id = provider.get_id(provider.context, old_node.element);
                const new_id = provider.get_id(provider.context, adapter.getElement(new_item));
                if (!std.mem.eql(u8, old_id, new_id)) break;
                if (depth > 0) {
                    const grand_children = adapter.getChildren(new_item);
                    try self.spliceSmartFrom(old_node, 0, old_node.children.items.len, grand_children, adapter, provider, depth - 1, options);
                }
            }

            const mid_start = index + prefix;
            const mid_end = end - suffix;
            const old_mid = parent.children.items[mid_start..mid_end];
            const new_mid = children[prefix .. new_len - suffix];

            if (old_mid.len == 0 or new_mid.len == 0 or (old_mid.len == 1 and new_mid.len == 1)) {
                try self.spliceSimpleRange(parent, mid_start, mid_end, new_mid, adapter, options, false);
                return;
            }

            var removed_by_id = std.StringHashMap(*Node).init(self.allocator);
            defer removed_by_id.deinit();
            try removed_by_id.ensureTotalCapacity(@intCast(old_mid.len));
            var duplicate_removed: std.ArrayList(*Node) = .empty;
            defer duplicate_removed.deinit(self.allocator);
            for (old_mid) |candidate| {
                const gop = removed_by_id.getOrPutAssumeCapacity(provider.get_id(provider.context, candidate.element));
                if (gop.found_existing) {
                    try duplicate_removed.append(self.allocator, gop.value_ptr.*);
                }
                gop.value_ptr.* = candidate;
            }

            var stack_buf: [64]*Node = undefined;
            var heap_mid: std.ArrayList(*Node) = .empty;
            defer heap_mid.deinit(self.allocator);
            const resolved: []*Node = if (new_mid.len <= stack_buf.len)
                stack_buf[0..new_mid.len]
            else blk: {
                try heap_mid.resize(self.allocator, new_mid.len);
                break :blk heap_mid.items;
            };

            var created_nodes: std.ArrayList(*Node) = .empty;
            defer created_nodes.deinit(self.allocator);
            var committed = false;
            errdefer if (!committed) {
                for (created_nodes.items) |node| self.destroyNodeWithOptions(node, options);
            };

            const parent_vis: tree.TreeVisibility = if (parent.visible) .visible else .hidden;
            const reveal_info = self.parentRevealState(parent, mid_start, false);

            for (new_mid, 0..) |element, i| {
                const id = provider.get_id(provider.context, adapter.getElement(element));
                if (removed_by_id.fetchRemove(id)) |entry| {
                    const node = entry.value;
                    if (depth > 0) {
                        const grand_children = adapter.getChildren(element);
                        try self.spliceSmartFrom(node, 0, node.children.items.len, grand_children, adapter, provider, depth - 1, options);
                    }
                    resolved[i] = node;
                } else {
                    const created = try self.createNodeFrom(parent, element, adapter, parent_vis, reveal_info.revealed, null, options);
                    errdefer self.destroyNodeWithOptions(created, options);
                    try created_nodes.append(self.allocator, created);
                    resolved[i] = created;
                }
            }

            // Collect genuinely deleted nodes so they stay alive during model splice event delivery.
            var leftover_deleted: std.ArrayList(*Node) = .empty;
            defer leftover_deleted.deinit(self.allocator);
            try leftover_deleted.ensureTotalCapacity(self.allocator, removed_by_id.count() + duplicate_removed.items.len);
            var leftover = removed_by_id.valueIterator();
            while (leftover.next()) |node| leftover_deleted.appendAssumeCapacity(node.*);
            leftover_deleted.appendSliceAssumeCapacity(duplicate_removed.items);

            // Compute old_mid render/visible counts AFTER any recursive smart splices on reused nodes.
            const need_list_splice = self.on_did_splice_rendered_nodes.hasListeners();
            const need_model_splice = self.on_did_splice_model.hasListeners();
            const state = self.parentRevealState(parent, mid_start, need_list_splice);
            var old_mid_render_count: usize = 0;
            var old_mid_visible_count: usize = 0;
            for (parent.children.items[mid_start..mid_end]) |child| {
                if (child.visible) {
                    old_mid_render_count += child.render_node_count;
                    old_mid_visible_count += 1;
                }
            }

            try self.replaceChildRange(parent, mid_start, mid_end, resolved);
            committed = true; // Now owned by `parent.children`.
            defer for (leftover_deleted.items) |node| self.freeNodeSubtree(node);

            for (leftover_deleted.items) |node| self.notifyDeleteRecursive(node, options);

            var new_mid_render_count: usize = 0;
            for (resolved) |node| new_mid_render_count += node.render_node_count;
            updateVisibleChildIndicesAfterSplice(parent, mid_start, resolved.len, old_mid_visible_count);

            if (parent.visible and !parent.collapsed) {
                const old_count = parent.render_node_count;
                const delta: isize = @as(isize, @intCast(new_mid_render_count)) - @as(isize, @intCast(old_mid_render_count));
                parent.render_node_count = @intCast(@as(isize, @intCast(old_count)) + delta);
                self.propagateRenderCountDelta(parent.parent, old_count, parent.render_node_count);
                if (delta != 0) try self.on_did_change_render_node_count.fire(parent);
            }

            if (need_list_splice and state.revealed and state.visible) {
                const list_start_len = self.list_insert_scratch.items.len;
                defer self.list_insert_scratch.items.len = list_start_len;
                for (resolved) |node| try self.collectRenderedInto(node, &self.list_insert_scratch);
                try self.on_did_splice_rendered_nodes.fire(.{
                    .start = state.list_index,
                    .delete_count = old_mid_render_count,
                    .elements = self.list_insert_scratch.items[list_start_len..],
                });
            }

            if (need_model_splice and (created_nodes.items.len > 0 or leftover_deleted.items.len > 0)) {
                try self.on_did_splice_model.fire(.{
                    .inserted_nodes = created_nodes.items,
                    .deleted_nodes = leftover_deleted.items,
                });
            }

            try self.maybeRefilterRecurseAncestors(parent);
        }

        /// Adapter-driven smart splice (avoids string ID formatting/arenas for
        /// models like `CompressedObjectTreeModel` whose identity is structural).
        /// Uses collision-safe bucket matching (never evicting on raw `u64` hash collisions).
        fn spliceSmartAdapter(
            self: *Self,
            parent: *Node,
            index: usize,
            end: usize,
            children: anytype,
            adapter: anytype,
            depth: usize,
            options: SpliceOptions,
        ) !void {
            const old_slice = parent.children.items[index..end];
            const old_len = old_slice.len;
            const new_len = children.len;

            if (new_len == 0) {
                if (old_len > 0) {
                    try self.spliceSimpleRange(parent, index, end, children, adapter, options, false);
                }
                return;
            }
            if (old_len == 0) {
                try self.spliceSimpleRange(parent, index, end, children, adapter, options, false);
                return;
            }

            var prefix: usize = 0;
            while (prefix < old_len and prefix < new_len) : (prefix += 1) {
                const old_node = old_slice[prefix];
                const new_item = children[prefix];
                if (!adapter.matchesNode(old_node, new_item)) break;
                if (depth > 0) {
                    const grand_children = adapter.getChildren(new_item);
                    try self.spliceSmartAdapter(old_node, 0, old_node.children.items.len, grand_children, adapter, depth - 1, options);
                }
            }
            if (prefix == old_len and prefix == new_len) return;

            var suffix: usize = 0;
            while (suffix < old_len - prefix and suffix < new_len - prefix) : (suffix += 1) {
                const old_node = old_slice[old_len - 1 - suffix];
                const new_item = children[new_len - 1 - suffix];
                if (!adapter.matchesNode(old_node, new_item)) break;
                if (depth > 0) {
                    const grand_children = adapter.getChildren(new_item);
                    try self.spliceSmartAdapter(old_node, 0, old_node.children.items.len, grand_children, adapter, depth - 1, options);
                }
            }

            const mid_start = index + prefix;
            const mid_end = end - suffix;
            const old_mid = parent.children.items[mid_start..mid_end];
            const new_mid = children[prefix .. new_len - suffix];

            if (old_mid.len == 0 or new_mid.len == 0 or (old_mid.len == 1 and new_mid.len == 1)) {
                try self.spliceSimpleRange(parent, mid_start, mid_end, new_mid, adapter, options, false);
                return;
            }

            // Collision-safe bucketed hash table: store indices into `old_mid` linked by `next_in_bucket`.
            const Entry = struct {
                node: ?*Node,
                next: ?usize,
            };
            var entries = try self.allocator.alloc(Entry, old_mid.len);
            defer self.allocator.free(entries);
            var head_by_hash = std.AutoHashMap(u64, usize).init(self.allocator);
            defer head_by_hash.deinit();
            try head_by_hash.ensureTotalCapacity(@intCast(old_mid.len));

            for (old_mid, 0..) |candidate, i| {
                const h = adapter.nodeHash(candidate);
                const gop = head_by_hash.getOrPutAssumeCapacity(h);
                entries[i] = .{
                    .node = candidate,
                    .next = if (gop.found_existing) gop.value_ptr.* else null,
                };
                gop.value_ptr.* = i;
            }

            var stack_buf: [64]*Node = undefined;
            var heap_mid: std.ArrayList(*Node) = .empty;
            defer heap_mid.deinit(self.allocator);
            const resolved: []*Node = if (new_mid.len <= stack_buf.len)
                stack_buf[0..new_mid.len]
            else blk: {
                try heap_mid.resize(self.allocator, new_mid.len);
                break :blk heap_mid.items;
            };

            var created_nodes: std.ArrayList(*Node) = .empty;
            defer created_nodes.deinit(self.allocator);
            var committed = false;
            errdefer if (!committed) {
                for (created_nodes.items) |node| self.destroyNodeWithOptions(node, options);
            };

            const parent_vis: tree.TreeVisibility = if (parent.visible) .visible else .hidden;
            const reveal_info = self.parentRevealState(parent, mid_start, false);

            for (new_mid, 0..) |element, i| {
                const h = adapter.itemHash(element);
                var matched: ?*Node = null;
                if (head_by_hash.get(h)) |first_idx| {
                    var cur_opt: ?usize = first_idx;
                    while (cur_opt) |ei| : (cur_opt = entries[ei].next) {
                        if (entries[ei].node) |candidate| {
                            if (adapter.matchesNode(candidate, element)) {
                                entries[ei].node = null;
                                matched = candidate;
                                break;
                            }
                        }
                    }
                }
                if (matched) |candidate| {
                    if (depth > 0) {
                        const grand_children = adapter.getChildren(element);
                        try self.spliceSmartAdapter(candidate, 0, candidate.children.items.len, grand_children, adapter, depth - 1, options);
                    }
                    resolved[i] = candidate;
                } else {
                    const created = try self.createNodeFrom(parent, element, adapter, parent_vis, reveal_info.revealed, null, options);
                    errdefer self.destroyNodeWithOptions(created, options);
                    try created_nodes.append(self.allocator, created);
                    resolved[i] = created;
                }
            }

            var leftover_deleted: std.ArrayList(*Node) = .empty;
            defer leftover_deleted.deinit(self.allocator);
            for (entries) |entry| {
                if (entry.node) |node| try leftover_deleted.append(self.allocator, node);
            }

            const need_list_splice = self.on_did_splice_rendered_nodes.hasListeners();
            const need_model_splice = self.on_did_splice_model.hasListeners();
            const state = self.parentRevealState(parent, mid_start, need_list_splice);
            var old_mid_render_count: usize = 0;
            var old_mid_visible_count: usize = 0;
            for (parent.children.items[mid_start..mid_end]) |child| {
                if (child.visible) {
                    old_mid_render_count += child.render_node_count;
                    old_mid_visible_count += 1;
                }
            }

            try self.replaceChildRange(parent, mid_start, mid_end, resolved);
            committed = true;
            defer for (leftover_deleted.items) |node| self.freeNodeSubtree(node);

            for (leftover_deleted.items) |node| self.notifyDeleteRecursive(node, options);

            var new_mid_render_count: usize = 0;
            for (resolved) |node| new_mid_render_count += node.render_node_count;
            updateVisibleChildIndicesAfterSplice(parent, mid_start, resolved.len, old_mid_visible_count);

            if (parent.visible and !parent.collapsed) {
                const old_count = parent.render_node_count;
                const delta: isize = @as(isize, @intCast(new_mid_render_count)) - @as(isize, @intCast(old_mid_render_count));
                parent.render_node_count = @intCast(@as(isize, @intCast(old_count)) + delta);
                self.propagateRenderCountDelta(parent.parent, old_count, parent.render_node_count);
                if (delta != 0) try self.on_did_change_render_node_count.fire(parent);
            }

            if (need_list_splice and state.revealed and state.visible) {
                const list_start_len = self.list_insert_scratch.items.len;
                defer self.list_insert_scratch.items.len = list_start_len;
                for (resolved) |node| try self.collectRenderedInto(node, &self.list_insert_scratch);
                try self.on_did_splice_rendered_nodes.fire(.{
                    .start = state.list_index,
                    .delete_count = old_mid_render_count,
                    .elements = self.list_insert_scratch.items[list_start_len..],
                });
            }

            if (need_model_splice and (created_nodes.items.len > 0 or leftover_deleted.items.len > 0)) {
                try self.on_did_splice_model.fire(.{
                    .inserted_nodes = created_nodes.items,
                    .deleted_nodes = leftover_deleted.items,
                });
            }

            try self.maybeRefilterRecurseAncestors(parent);
        }

        fn replaceChildRange(
            self: *Self,
            parent: *Node,
            start: usize,
            end: usize,
            replacement: []const *Node,
        ) !void {
            const deleted = end - start;
            const added = replacement.len;
            const old_len = parent.children.items.len;
            const new_len = old_len - deleted + added;
            const tail_len = old_len - end;

            if (parent.children.capacity < new_len) {
                if (old_len == deleted) {
                    self.recycleChildren(&parent.children);
                    parent.children = try self.allocChildren(new_len);
                } else {
                    try parent.children.ensureTotalCapacity(self.allocator, new_len);
                }
            }
            const items = parent.children.allocatedSlice();
            if (added != deleted and tail_len > 0) {
                if (added > deleted) {
                    std.mem.copyBackwards(*Node, items[start + added .. new_len], items[end..old_len]);
                } else {
                    std.mem.copyForwards(*Node, items[start + added .. new_len], items[end..old_len]);
                }
            }
            if (added > 0) @memcpy(items[start .. start + added], replacement);
            parent.children.items.len = new_len;
            updateChildIndices(parent, start);
        }

        fn propagateRenderCountDelta(self: *Self, start_parent: ?*Node, old_count: usize, new_count: usize) void {
            if (old_count == new_count) return;
            const delta: isize = @as(isize, @intCast(new_count)) - @as(isize, @intCast(old_count));
            var current = start_parent;
            while (current) |parent| : (current = parent.parent) {
                if (parent.collapsed or !parent.visible) break;
                parent.render_node_count = @intCast(@as(isize, @intCast(parent.render_node_count)) + delta);
                self.on_did_change_render_node_count.fire(parent) catch {};
            }
        }

        fn collectRenderedInto(self: *Self, node: *Node, out: *std.ArrayList(*Node)) !void {
            if (!node.visible) return;
            try out.append(self.allocator, node);
            if (node.collapsed) return;
            for (node.children.items) |child| {
                try self.collectRenderedInto(child, out);
            }
        }

        /// Port of `IndexTreeModel.updateNodeAfterCollapseChange`: updates
        /// `render_node_count` only along visible uncollapsed descendants
        /// without re-invoking `filter`.
        fn updateNodeAfterCollapseChange(
            self: *Self,
            node: *Node,
            out: ?*std.ArrayList(*Node),
        ) !usize {
            const previous_count = node.render_node_count;
            const new_count = try self.updateNodeAfterCollapseChangeInner(node, out);
            self.propagateRenderCountDelta(node.parent, previous_count, new_count);
            return new_count;
        }

        fn updateNodeAfterCollapseChangeInner(
            self: *Self,
            node: *Node,
            out: ?*std.ArrayList(*Node),
        ) !usize {
            if (!node.visible) return 0;
            if (node != self.root) {
                if (out) |buf| try buf.append(self.allocator, node);
            }
            var count: usize = if (node == self.root) 0 else 1;
            if (!node.collapsed) {
                for (node.children.items) |child| {
                    count += try self.updateNodeAfterCollapseChangeInner(child, out);
                }
            }
            node.render_node_count = count;
            try self.on_did_change_render_node_count.fire(node);
            return count;
        }

        /// Port of `IndexTreeModel._updateNodeAfterFilterChange`.
        fn updateNodeAfterFilterChange(
            self: *Self,
            node: *Node,
            parent_visibility: tree.TreeVisibility,
            out: ?*std.ArrayList(*Node),
            revealed: bool,
        ) !bool {
            var visibility: tree.TreeVisibility = .visible;
            if (node != self.root) {
                visibility = self.filterNode(node, parent_visibility);
                if (visibility == .hidden) {
                    node.visibility = .hidden;
                    node.visible = false;
                    node.render_node_count = 0;
                    return false;
                }
            }

            const out_start = if (out) |buf| buf.items.len else 0;
            if (node != self.root and revealed) {
                if (out) |buf| try buf.append(self.allocator, node);
            }
            const children_out_start = if (out) |buf| buf.items.len else 0;

            var child_render_count: usize = 0;
            var has_visible_descendants = false;
            var visible_child_index: usize = 0;
            for (node.children.items) |child| {
                const child_vis = try self.updateNodeAfterFilterChange(
                    child,
                    visibility,
                    out,
                    revealed and !node.collapsed,
                );
                if (child_vis) {
                    has_visible_descendants = true;
                    child.visible_child_index = @intCast(visible_child_index);
                    visible_child_index += 1;
                    child_render_count += child.render_node_count;
                } else {
                    child.visible_child_index = -1;
                }
            }
            node.visible_children_count = visible_child_index;

            if (node != self.root) {
                node.visibility = visibility;
                node.visible = if (visibility == .recurse) has_visible_descendants else (visibility == .visible);
            }

            if (!node.visible) {
                node.render_node_count = 0;
                if (revealed) {
                    if (out) |buf| buf.items.len = out_start;
                }
            } else if (!node.collapsed) {
                node.render_node_count = (if (node == self.root) @as(usize, 0) else 1) + child_render_count;
                _ = children_out_start;
            } else {
                node.render_node_count = if (node == self.root) 0 else 1;
            }

            try self.on_did_change_render_node_count.fire(node);
            return node.visible;
        }

        pub fn getListRenderCount(self: *const Self, node: *const Node) usize {
            _ = self;
            return node.render_node_count;
        }

        pub fn getListRenderCountAt(self: *Self, location: []const usize) tree.TreeError!usize {
            const node = try self.getNode(location);
            return node.render_node_count;
        }

        /// The zero-based rendered-row index of `node`, or null when filtered
        /// or hidden by a collapsed or filtered ancestor. Matches upstream
        /// `getListIndex`.
        pub fn getListIndex(self: *const Self, node: *const Node) ?usize {
            if (node == self.root or !node.visible) return null;
            var index: usize = 0;
            var current = node;
            while (current.parent) |parent| {
                if (!parent.visible or parent.collapsed) return null;
                for (parent.children.items[0..current.index_in_parent]) |sibling| {
                    index += sibling.render_node_count;
                }
                if (parent != self.root) index += 1;
                current = parent;
            }
            return index;
        }

        pub fn getListIndexAt(self: *Self, location: []const usize) tree.TreeError!?usize {
            if (location.len == 0) return null;
            const node = try self.getNode(location);
            return self.getListIndex(node);
        }

        pub fn isCollapsible(self: *Self, location: []const usize) bool {
            const node = self.getNode(location) catch return false;
            return node.collapsible;
        }

        pub fn setCollapsibleNode(self: *Self, node: *Node, collapsible: ?bool) !bool {
            if (node == self.root) return false;
            const target = collapsible orelse !node.collapsible;
            if (node.collapsible == target) return false;
            self.beginBufferedEvents();
            defer self.endBufferedEvents() catch {};
            node.collapsible = target;
            try self.on_did_change_collapse_state.fire(.{ .node = node, .deep = false });
            // If making a collapsed node non-collapsible, reveal its children
            // by uncollapsing it if needed? Upstream keeps `collapsed` and only
            // updates `collapsible` while firing collapse-state + splice.
            if (self.getListIndex(node)) |list_index| {
                const previous_count = node.render_node_count;
                const need_list = self.on_did_splice_rendered_nodes.hasListeners();
                const list_start = self.list_insert_scratch.items.len;
                defer self.list_insert_scratch.items.len = list_start;
                _ = try self.updateNodeAfterCollapseChange(node, if (need_list) &self.list_insert_scratch else null);
                if (need_list) {
                    const slice = self.list_insert_scratch.items[list_start..];
                    const descendants = if (slice.len > 1) slice[1..] else slice[0..0];
                    try self.on_did_splice_rendered_nodes.fire(.{
                        .start = list_index + 1,
                        .delete_count = previous_count -| 1,
                        .elements = descendants,
                    });
                }
            }
            return true;
        }

        pub fn setCollapsible(self: *Self, location: []const usize, collapsible: ?bool) !bool {
            const node = try self.getNode(location);
            return self.setCollapsibleNode(node, collapsible);
        }

        pub fn isCollapsed(self: *Self, location: []const usize) bool {
            const node = self.getNode(location) catch return false;
            return node.collapsed;
        }

        pub fn setCollapsedNode(
            self: *Self,
            node: *Node,
            collapsed: ?bool,
            recursive: bool,
        ) !bool {
            const target = collapsed orelse !node.collapsed;
            const buffer_events = self.on_did_change_collapse_state.hasListeners() or
                self.on_did_change_render_node_count.hasListeners();
            if (!buffer_events) {
                return self.setCollapsedNodeInner(node, target, recursive);
            }
            self.beginBufferedEvents();
            var changed = false;
            {
                errdefer self.endBufferedEvents() catch {};
                changed = try self.setCollapsedNodeInner(node, target, recursive);
            }
            try self.endBufferedEvents();
            return changed;
        }

        fn setCollapsedNodeInner(
            self: *Self,
            node: *Node,
            collapsed: bool,
            recursive: bool,
        ) anyerror!bool {
            const changed = try self.setCollapsedRecursive(node, collapsed, recursive, false);
            if (!changed) return false;

            const is_root = node == self.root;
            const has_list_listeners = self.on_did_splice_rendered_nodes.hasListeners();
            const list_index: ?usize = if (is_root or !has_list_listeners) null else self.getListIndex(node);
            const need_list = has_list_listeners and (is_root or list_index != null);

            const previous_count = node.render_node_count;
            if (!recursive and !is_root and !need_list) {
                // Fast path for non-recursive toggle with no render-splice listeners:
                // children's `render_node_count` are already up to date.
                var child_sum: usize = 0;
                if (!node.collapsed) {
                    for (node.children.items) |child| child_sum += child.render_node_count;
                }
                const new_count = (if (node.visible) @as(usize, 1) else 0) + child_sum;
                node.render_node_count = new_count;
                self.propagateRenderCountDelta(node.parent, previous_count, new_count);
                try self.on_did_change_render_node_count.fire(node);
            } else {
                const list_start = self.list_insert_scratch.items.len;
                defer self.list_insert_scratch.items.len = list_start;
                _ = try self.updateNodeAfterCollapseChange(node, if (need_list) &self.list_insert_scratch else null);
                if (need_list) {
                    const slice = self.list_insert_scratch.items[list_start..];
                    if (is_root) {
                        try self.on_did_splice_rendered_nodes.fire(.{
                            .start = 0,
                            .delete_count = previous_count,
                            .elements = slice,
                        });
                    } else {
                        const descendants = if (slice.len > 1) slice[1..] else slice[0..0];
                        try self.on_did_splice_rendered_nodes.fire(.{
                            .start = list_index.? + 1,
                            .delete_count = previous_count -| 1,
                            .elements = descendants,
                        });
                    }
                }
            }

            // Upstream `autoExpandSingleChildren` (`indexTreeModel.ts:392-411`).
            if (!is_root and self.options.auto_expand_single_children and node.collapsible and !node.collapsed and !recursive) {
                var only_visible: ?*Node = null;
                for (node.children.items) |child| {
                    if (child.visible) {
                        if (only_visible != null) {
                            only_visible = null;
                            break;
                        }
                        only_visible = child;
                    }
                }
                if (only_visible) |child| {
                    _ = try self.setCollapsedNodeInner(child, false, false);
                }
            }

            return true;
        }

        pub fn setCollapsed(
            self: *Self,
            location: []const usize,
            collapsed: ?bool,
            recursive: bool,
        ) !bool {
            const node = try self.getNode(location);
            return self.setCollapsedNode(node, collapsed, recursive);
        }

        fn setCollapsedRecursive(
            self: *Self,
            node: *Node,
            collapsed: bool,
            recursive: bool,
            deep: bool,
        ) !bool {
            var changed = false;
            // Upstream _setNodeCollapseState leaves the synthetic root and
            // non-collapsible nodes unchanged but still recurses into children.
            if (node != self.root and node.collapsible and node.collapsed != collapsed) {
                node.collapsed = collapsed;
                changed = true;
                try self.on_did_change_collapse_state.fire(.{ .node = node, .deep = deep });
            }
            if (recursive) {
                for (node.children.items) |child| {
                    if (try self.setCollapsedRecursive(child, collapsed, true, true)) changed = true;
                }
            }
            return changed;
        }

        pub fn expandToNode(self: *Self, node: *Node) !void {
            self.beginBufferedEvents();
            {
                errdefer self.endBufferedEvents() catch {};
                // Walk up ancestors; expand top-down or bottom-up (upstream walks
                // `node.parent` up to root calling `_setCollapseState` on each
                // collapsed ancestor). Walking up with `setCollapsedNodeInner`
                // updates counts and fires surgical splices once ancestors become
                // revealed.
                var current = node.parent;
                while (current) |ancestor| : (current = ancestor.parent) {
                    if (ancestor.collapsed and ancestor.collapsible) {
                        _ = try self.setCollapsedNodeInner(ancestor, false, false);
                    }
                }
            }
            try self.endBufferedEvents();
        }

        pub fn expandTo(self: *Self, location: []const usize) !void {
            const node = try self.getNode(location);
            try self.expandToNode(node);
        }

        pub fn refilter(self: *Self) !void {
            const previous_count = self.root.render_node_count;
            const need_list = self.on_did_splice_rendered_nodes.hasListeners();
            const list_start = self.list_insert_scratch.items.len;
            defer self.list_insert_scratch.items.len = list_start;

            _ = try self.updateNodeAfterFilterChange(
                self.root,
                .visible,
                if (need_list) &self.list_insert_scratch else null,
                true,
            );

            if (need_list) {
                try self.on_did_splice_rendered_nodes.fire(.{
                    .start = 0,
                    .delete_count = previous_count,
                    .elements = self.list_insert_scratch.items[list_start..],
                });
            }
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            self.options.filter = filter;
            try self.refilter();
        }

        /// Port of `IndexTreeModel.getFirstElementChild`: returns the first
        /// child element regardless of collapse state.
        pub fn getFirstElementChild(_: *const Self, node: *const Node) ?T {
            if (node.children.items.len == 0) return null;
            return node.children.items[0].element;
        }

        /// Port of `IndexTreeModel.getLastElementAncestor`: walks down the
        /// rightmost child chain to return the deepest last descendant.
        pub fn getLastElementAncestor(_: *const Self, node: ?*const Node) ?T {
            const start = node orelse return null;
            if (start.children.items.len == 0) return null;
            var current = start.children.items[start.children.items.len - 1];
            while (current.children.items.len > 0) {
                current = current.children.items[current.children.items.len - 1];
            }
            return current.element;
        }

        /// Flattens the currently rendered nodes in list order.
        pub fn collectRendered(self: *const Self, allocator: std.mem.Allocator, out: *std.ArrayList(*Node)) !void {
            // The root render count is the rendered row count; reserve it once
            // so the walk does not regrow the output list.
            try out.ensureTotalCapacity(allocator, out.items.len + self.root.render_node_count);
            try self.collectNode(self.root, allocator, out, false);
        }

        fn collectNode(
            self: *const Self,
            node: *Node,
            allocator: std.mem.Allocator,
            out: *std.ArrayList(*Node),
            include_self: bool,
        ) !void {
            if (include_self and !node.visible) return;
            if (include_self and node.visible) try out.append(allocator, node);
            if (node.collapsed) return;
            for (node.children.items) |child| {
                try self.collectNode(child, allocator, out, true);
            }
        }

        /// Recomputes `index_in_parent` and `visible_child_index` under `parent`
        /// after an in-place child reorder (e.g. `ObjectTreeModel.resort`) and
        /// emits a single surgical rendered-nodes splice if `parent` is visible
        /// and uncollapsed.
        pub fn notifyChildrenReordered(self: *Self, parent: *Node, recursive: bool) !void {
            recomputeOrderRecursive(parent, recursive);
            const need_list = self.on_did_splice_rendered_nodes.hasListeners();
            if (!need_list) return;
            const state = self.parentRevealState(parent, 0, true);
            if (!state.revealed or !state.visible) return;

            const delete_count = if (parent == self.root)
                parent.render_node_count
            else
                parent.render_node_count -| 1;
            const list_start = self.list_insert_scratch.items.len;
            defer self.list_insert_scratch.items.len = list_start;
            for (parent.children.items) |child| {
                try self.collectRenderedInto(child, &self.list_insert_scratch);
            }
            try self.on_did_splice_rendered_nodes.fire(.{
                .start = state.list_index,
                .delete_count = delete_count,
                .elements = self.list_insert_scratch.items[list_start..],
            });
        }

        fn recomputeOrderRecursive(parent: *Node, recursive: bool) void {
            var vis_idx: usize = 0;
            for (parent.children.items, 0..) |child, i| {
                child.index_in_parent = i;
                if (child.visible) {
                    child.visible_child_index = @intCast(vis_idx);
                    vis_idx += 1;
                } else {
                    child.visible_child_index = -1;
                }
                if (recursive) recomputeOrderRecursive(child, true);
            }
            parent.visible_children_count = vis_idx;
        }

        /// Port of `IndexTreeModel.rerender`: emits a single-row splice for
        /// `node` when it is visible and revealed, without mutating model state
        /// or re-filtering.
        pub fn rerender(self: *Self, node: *Node) !void {
            if (node == self.root) return error.InvalidTreeLocation;
            const list_index = self.getListIndex(node) orelse return;
            if (self.on_did_splice_rendered_nodes.hasListeners()) {
                const one = [_]*Node{node};
                try self.on_did_splice_rendered_nodes.fire(.{
                    .start = list_index,
                    .delete_count = 1,
                    .elements = &one,
                });
            }
        }
    };
}
