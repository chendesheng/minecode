// Port of `src/vs/base/browser/ui/tree/indexTreeModel.ts`.
//
// Terminal adaptation: this slice ports the model's node/splice/collapse/render
// projection, identity-aware smart splicing and create/delete callbacks used by
// the object/compressed models. Event emitters are not ported; storage is an
// allocated node tree instead of JS objects.
//
// Allocation optimizations: nodes are slab-allocated and recycled through a
// `MemoryPool(Node)`, child pointer buffers are recycled by size class, smart
// splicing strips matching prefixes/suffixes in place before allocating a diff
// map, and `spliceNodeFrom` allows higher layers (`ObjectTreeModel`,
// `CompressedObjectTreeModel`, `DataTree`) to construct nodes directly without
// intermediate element trees or heap-allocated location paths.

const std = @import("std");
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
        };

        pub const NodeCallback = *const fn (context: *anyopaque, node: *Node) void;
        pub const SpliceOptions = struct {
            identity_provider: ?tree.IdentityProvider(T) = null,
            diff_depth: usize = 0,
            on_did_create_node: ?NodeCallback = null,
            on_did_delete_node: ?NodeCallback = null,
            callback_context: ?*anyopaque = null,
        };

        const children_bucket_count = 11; // 2^0 .. 2^10 (up to 2047)
        const max_pooled_per_bucket = 256;

        allocator: std.mem.Allocator,
        user: []const u8,
        root: *Node,
        options: Options,
        node_pool: std.heap.MemoryPool(Node) = .empty,
        children_pool: [children_bucket_count]std.ArrayList([]*Node) = @splat(.empty),
        splice_scratch: std.ArrayList(*Node) = .empty,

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
            };
            errdefer model.node_pool.deinit(allocator);
            const root = try model.node_pool.create(allocator);
            root.* = .{
                .element = root_element,
                .depth = 0,
            };
            model.root = root;
            _ = try model.updateRenderCount(root, .visible);
            return model;
        }

        pub fn deinit(self: *Self) void {
            self.freeLiveChildren(self.root);
            for (&self.children_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.splice_scratch.deinit(self.allocator);
            self.node_pool.deinit(self.allocator);
        }

        fn freeLiveChildren(self: *Self, node: *Node) void {
            for (node.children.items) |child| self.freeLiveChildren(child);
            node.children.deinit(self.allocator);
        }

        fn bucketIndex(len: usize) usize {
            if (len == 0) return 0;
            return @min(std.math.log2_int(usize, len), children_bucket_count - 1);
        }

        fn allocChildren(self: *Self, count: usize) !std.ArrayList(*Node) {
            if (count == 0) return .empty;
            const b = bucketIndex(count);
            if (self.children_pool[b].items.len > 0) {
                const last = self.children_pool[b].items[self.children_pool[b].items.len - 1];
                if (last.len >= count) {
                    _ = self.children_pool[b].pop();
                    return .initBuffer(last);
                }
            }
            if (b + 1 < children_bucket_count and self.children_pool[b + 1].items.len > 0) {
                return .initBuffer(self.children_pool[b + 1].pop().?);
            }
            // The buffer is owned by `self.allocator`, so the list may still
            // grow through it (unlike a caller-owned `initBuffer` buffer).
            return .initBuffer(try self.allocator.alloc(*Node, count));
        }

        fn recycleChildren(self: *Self, children: *std.ArrayList(*Node)) void {
            if (children.capacity == 0) return;
            const buf = children.allocatedSlice();
            children.* = .empty;
            if (buf.len <= 1024) {
                const b = bucketIndex(buf.len);
                if (self.children_pool[b].items.len < max_pooled_per_bucket) {
                    self.children_pool[b].append(self.allocator, buf) catch {
                        self.allocator.free(buf);
                    };
                    return;
                }
            }
            self.allocator.free(buf);
        }

        fn destroyNodeWithOptions(self: *Self, node: *Node, options: SpliceOptions) void {
            if (options.on_did_delete_node) |callback| {
                const context = options.callback_context orelse @as(*anyopaque, @ptrCast(self));
                callback(context, node);
            }
            for (node.children.items) |child| self.destroyNodeWithOptions(child, options);
            self.recycleChildren(&node.children);
            self.node_pool.destroy(node);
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

        const DirectAdapter = struct {
            pub fn getElement(_: DirectAdapter, item: Element) T {
                return item.element;
            }
            pub fn getChildren(_: DirectAdapter, item: Element) []const Element {
                return item.children;
            }
            pub fn isCollapsible(_: DirectAdapter, item: Element, child_count: usize) bool {
                return item.collapsible or child_count > 0;
            }
            pub fn isCollapsed(_: DirectAdapter, item: Element) ?bool {
                return item.collapsed;
            }
        };

        fn createNodeFrom(
            self: *Self,
            parent: *Node,
            item: anytype,
            adapter: anytype,
            options: SpliceOptions,
        ) !*Node {
            const node = try self.node_pool.create(self.allocator);
            errdefer self.node_pool.destroy(node);

            const child_items = adapter.getChildren(item);
            const element_value = if (@hasDecl(@TypeOf(adapter), "createElement"))
                try adapter.createElement(item)
            else
                adapter.getElement(item);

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
                .collapsible = adapter.isCollapsible(item, child_items.len),
                .collapsed = adapter.isCollapsed(item) orelse self.options.collapse_by_default,
            };

            for (child_items) |child_item| {
                const child_node = try self.createNodeFrom(node, child_item, adapter, options);
                node_children.appendAssumeCapacity(child_node);
            }
            node.children = node_children;

            if (options.on_did_create_node) |callback| {
                const context = options.callback_context orelse @as(*anyopaque, @ptrCast(self));
                callback(context, node);
            }
            return node;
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
        /// siblings are destroyed so callers (e.g. `ObjectTreeModel`) can read
        /// preserved collapse state from existing nodes without building an
        /// intermediate element tree.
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

            if (comptime @hasDecl(@TypeOf(adapter), "matchesNode")) {
                try self.spliceSmartAdapter(parent, index, end, children, adapter, options.diff_depth, options);
            } else if ((comptime @hasDecl(@TypeOf(adapter), "getElement")) and options.identity_provider != null) {
                try self.spliceSmartFrom(parent, index, end, children, adapter, options.identity_provider.?, options.diff_depth, options);
            } else if (create_before_delete and end > index and children.len > 0) {
                try self.spliceCreateBeforeDelete(parent, index, end, children, adapter, options);
            } else {
                try self.spliceDirect(parent, index, end, children, adapter, options);
            }

            try self.updateRenderCountAfterSubtreeChange(parent);
        }

        fn spliceDirect(
            self: *Self,
            parent: *Node,
            index: usize,
            end: usize,
            children: anytype,
            adapter: anytype,
            options: SpliceOptions,
        ) !void {
            for (parent.children.items[index..end]) |child| {
                self.destroyNodeWithOptions(child, options);
            }

            const deleted = end - index;
            const added = children.len;
            const old_len = parent.children.items.len;
            const new_len = old_len - deleted + added;
            const tail_len = old_len - end;

            if (new_len == 0) {
                parent.children.clearRetainingCapacity();
                return;
            }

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
            }

            const items = parent.children.allocatedSlice();
            for (children, 0..) |child_item, i| {
                items[index + i] = try self.createNodeFrom(parent, child_item, adapter, options);
                created = i + 1;
            }
            parent.children.items.len = new_len;
        }

        fn spliceCreateBeforeDelete(
            self: *Self,
            parent: *Node,
            index: usize,
            end: usize,
            children: anytype,
            adapter: anytype,
            options: SpliceOptions,
        ) !void {
            self.splice_scratch.clearRetainingCapacity();
            try self.splice_scratch.ensureTotalCapacity(self.allocator, children.len);
            errdefer {
                for (self.splice_scratch.items) |node| {
                    self.destroyNodeWithOptions(node, options);
                }
                self.splice_scratch.clearRetainingCapacity();
            }

            for (children) |child_item| {
                const node = try self.createNodeFrom(parent, child_item, adapter, options);
                self.splice_scratch.appendAssumeCapacity(node);
            }

            // Now destroy the old children; newly created nodes have already
            // updated owner maps (e.g. ObjectTreeModel.nodes), so deleting old
            // nodes will only remove genuinely dropped elements.
            for (parent.children.items[index..end]) |child| {
                self.destroyNodeWithOptions(child, options);
            }

            const deleted = end - index;
            const added = self.splice_scratch.items.len;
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
                    std.mem.copyBackwards(*Node, items[index + added .. new_len], items[end..old_len]);
                } else {
                    std.mem.copyForwards(*Node, items[index + added .. new_len], items[end..old_len]);
                }
            }
            @memcpy(items[index .. index + added], self.splice_scratch.items);
            parent.children.items.len = new_len;
            self.splice_scratch.clearRetainingCapacity();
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
                    try self.spliceDirect(parent, index, end, children, adapter, options);
                }
                return;
            }
            if (old_len == 0) {
                try self.spliceDirect(parent, index, end, children, adapter, options);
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
                const grand_children = adapter.getChildren(new_item);
                old_node.collapsible = adapter.isCollapsible(new_item, grand_children.len);
                if (depth > 0) {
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
                const grand_children = adapter.getChildren(new_item);
                old_node.collapsible = adapter.isCollapsible(new_item, grand_children.len);
                if (depth > 0) {
                    try self.spliceSmartFrom(old_node, 0, old_node.children.items.len, grand_children, adapter, provider, depth - 1, options);
                }
            }

            const mid_start = index + prefix;
            const mid_end = end - suffix;
            const old_mid = parent.children.items[mid_start..mid_end];
            const new_mid = children[prefix .. new_len - suffix];

            if (old_mid.len == 0 or new_mid.len == 0) {
                try self.spliceDirect(parent, mid_start, mid_end, new_mid, adapter, options);
                return;
            }

            // Single-element mismatch: we already know the IDs differ.
            if (old_mid.len == 1 and new_mid.len == 1) {
                const created = try self.createNodeFrom(parent, new_mid[0], adapter, options);
                self.destroyNodeWithOptions(old_mid[0], options);
                parent.children.items[mid_start] = created;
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

            for (new_mid, 0..) |element, i| {
                const id = provider.get_id(provider.context, adapter.getElement(element));
                if (removed_by_id.fetchRemove(id)) |entry| {
                    const node = entry.value;
                    const grand_children = adapter.getChildren(element);
                    node.collapsible = adapter.isCollapsible(element, grand_children.len);
                    if (depth > 0) {
                        try self.spliceSmartFrom(node, 0, node.children.items.len, grand_children, adapter, provider, depth - 1, options);
                    }
                    resolved[i] = node;
                } else {
                    resolved[i] = try self.createNodeFrom(parent, element, adapter, options);
                }
            }

            var leftover = removed_by_id.valueIterator();
            while (leftover.next()) |node| self.destroyNodeWithOptions(node.*, options);
            for (duplicate_removed.items) |node| self.destroyNodeWithOptions(node, options);

            try self.replaceChildRange(parent, mid_start, mid_end, resolved);
        }

        /// Adapter-driven smart splice (avoids string ID formatting/arenas for
        /// models like `CompressedObjectTreeModel` whose identity is structural).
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
                    try self.spliceDirect(parent, index, end, children, adapter, options);
                }
                return;
            }
            if (old_len == 0) {
                try self.spliceDirect(parent, index, end, children, adapter, options);
                return;
            }

            var prefix: usize = 0;
            while (prefix < old_len and prefix < new_len) : (prefix += 1) {
                const old_node = old_slice[prefix];
                const new_item = children[prefix];
                if (!adapter.matchesNode(old_node, new_item)) break;
                const grand_children = adapter.getChildren(new_item);
                old_node.collapsible = adapter.isCollapsible(new_item, grand_children.len);
                if (depth > 0) {
                    try self.spliceSmartAdapter(old_node, 0, old_node.children.items.len, grand_children, adapter, depth - 1, options);
                }
            }
            if (prefix == old_len and prefix == new_len) return;

            var suffix: usize = 0;
            while (suffix < old_len - prefix and suffix < new_len - prefix) : (suffix += 1) {
                const old_node = old_slice[old_len - 1 - suffix];
                const new_item = children[new_len - 1 - suffix];
                if (!adapter.matchesNode(old_node, new_item)) break;
                const grand_children = adapter.getChildren(new_item);
                old_node.collapsible = adapter.isCollapsible(new_item, grand_children.len);
                if (depth > 0) {
                    try self.spliceSmartAdapter(old_node, 0, old_node.children.items.len, grand_children, adapter, depth - 1, options);
                }
            }

            const mid_start = index + prefix;
            const mid_end = end - suffix;
            const old_mid = parent.children.items[mid_start..mid_end];
            const new_mid = children[prefix .. new_len - suffix];

            if (old_mid.len == 0 or new_mid.len == 0) {
                try self.spliceDirect(parent, mid_start, mid_end, new_mid, adapter, options);
                return;
            }

            if (old_mid.len == 1 and new_mid.len == 1) {
                const created = try self.createNodeFrom(parent, new_mid[0], adapter, options);
                self.destroyNodeWithOptions(old_mid[0], options);
                parent.children.items[mid_start] = created;
                return;
            }

            var removed_by_hash = std.AutoHashMap(u64, *Node).init(self.allocator);
            defer removed_by_hash.deinit();
            try removed_by_hash.ensureTotalCapacity(@intCast(old_mid.len));
            var duplicate_removed: std.ArrayList(*Node) = .empty;
            defer duplicate_removed.deinit(self.allocator);
            for (old_mid) |candidate| {
                const h = adapter.nodeHash(candidate);
                const gop = removed_by_hash.getOrPutAssumeCapacity(h);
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

            for (new_mid, 0..) |element, i| {
                const h = adapter.itemHash(element);
                if (removed_by_hash.get(h)) |candidate| {
                    if (adapter.matchesNode(candidate, element)) {
                        _ = removed_by_hash.remove(h);
                        const grand_children = adapter.getChildren(element);
                        candidate.collapsible = adapter.isCollapsible(element, grand_children.len);
                        if (depth > 0) {
                            try self.spliceSmartAdapter(candidate, 0, candidate.children.items.len, grand_children, adapter, depth - 1, options);
                        }
                        resolved[i] = candidate;
                        continue;
                    }
                }
                resolved[i] = try self.createNodeFrom(parent, element, adapter, options);
            }

            var leftover = removed_by_hash.valueIterator();
            while (leftover.next()) |node| self.destroyNodeWithOptions(node.*, options);
            for (duplicate_removed.items) |node| self.destroyNodeWithOptions(node, options);

            try self.replaceChildRange(parent, mid_start, mid_end, resolved);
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
                try parent.children.ensureTotalCapacity(self.allocator, new_len);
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
        }

        fn updateRenderCountAfterSubtreeChange(self: *Self, node: *Node) !void {
            if (self.options.filter != null) {
                _ = try self.updateRenderCount(self.root, .visible);
                return;
            }
            const old_count = node.render_node_count;
            const new_count = try self.updateRenderCount(node, .visible);
            self.propagateRenderCountDelta(node.parent, old_count, new_count);
        }

        fn propagateRenderCountDelta(_: *Self, start_parent: ?*Node, old_count: usize, new_count: usize) void {
            if (old_count == new_count) return;
            const delta: isize = @as(isize, @intCast(new_count)) - @as(isize, @intCast(old_count));
            var current = start_parent;
            while (current) |parent| : (current = parent.parent) {
                if (parent.collapsed) break;
                parent.render_node_count = @intCast(@as(isize, @intCast(parent.render_node_count)) + delta);
            }
        }

        fn updateRenderCount(
            self: *Self,
            node: *Node,
            parent_visibility: tree.TreeVisibility,
        ) !usize {
            var own_visible = true;
            var visibility = tree.TreeVisibility.visible;
            if (node.parent != null) {
                if (self.options.filter) |filter| {
                    visibility = filter.filter(filter.context, node.element, parent_visibility);
                    switch (visibility) {
                        .hidden => {
                            node.visibility = .hidden;
                            node.visible = false;
                            node.render_node_count = 0;
                            return 0;
                        },
                        .visible => own_visible = true,
                        .recurse => own_visible = false,
                    }
                }
            }
            node.visibility = visibility;

            var child_count: usize = 0;
            var any_child_visible = false;
            for (node.children.items) |child| {
                const child_rows = try self.updateRenderCount(child, visibility);
                child_count += child_rows;
                if (child_rows > 0) any_child_visible = true;
            }
            if (visibility == .recurse) own_visible = any_child_visible;
            node.visible = own_visible;
            node.render_node_count = (if (own_visible and node.parent != null) @as(usize, 1) else 0) +
                (if (node.collapsed) @as(usize, 0) else child_count);
            return node.render_node_count;
        }

        pub fn getListRenderCount(self: *Self, node: *Node) usize {
            _ = self;
            return node.render_node_count;
        }

        /// The zero-based rendered-row index of `node`, or null when filtered
        /// or hidden by a collapsed or filtered ancestor. Matches upstream
        /// `getListIndex`: visibility and reveal state are inherited from the
        /// entire parent chain, and preceding visible siblings contribute
        /// their rendered row counts.
        pub fn getListIndex(self: *Self, node: *Node) ?usize {
            if (node == self.root or !node.visible) return null;
            var index: usize = 0;
            var current = node;
            while (current.parent) |parent| {
                if (!parent.visible or parent.collapsed) return null;
                for (parent.children.items) |sibling| {
                    if (sibling == current) break;
                    index += sibling.render_node_count;
                }
                if (parent != self.root) index += 1;
                current = parent;
            }
            return index;
        }

        pub fn isCollapsible(self: *Self, location: []const usize) bool {
            const node = self.getNode(location) catch return false;
            return node.collapsible;
        }

        pub fn setCollapsibleNode(_: *Self, node: *Node, collapsible: bool) bool {
            if (node.collapsible == collapsible) return false;
            node.collapsible = collapsible;
            return true;
        }

        pub fn setCollapsible(self: *Self, location: []const usize, collapsible: bool) bool {
            const node = self.getNode(location) catch return false;
            return self.setCollapsibleNode(node, collapsible);
        }

        pub fn isCollapsed(self: *Self, location: []const usize) bool {
            const node = self.getNode(location) catch return false;
            return node.collapsed;
        }

        pub fn setCollapsedNode(
            self: *Self,
            node: *Node,
            collapsed: bool,
            recursive: bool,
        ) !bool {
            const changed = try self.setCollapsedRecursive(node, collapsed, recursive);
            if (changed) {
                if (self.options.filter != null) {
                    _ = try self.updateRenderCount(self.root, .visible);
                } else if (recursive) {
                    try self.updateRenderCountAfterSubtreeChange(node);
                } else {
                    const old_count = node.render_node_count;
                    var child_sum: usize = 0;
                    if (!node.collapsed) {
                        for (node.children.items) |child| child_sum += child.render_node_count;
                    }
                    const new_count = (if (node.visible and node.parent != null) @as(usize, 1) else 0) + child_sum;
                    node.render_node_count = new_count;
                    self.propagateRenderCountDelta(node.parent, old_count, new_count);
                }
            }
            return changed;
        }

        pub fn setCollapsed(
            self: *Self,
            location: []const usize,
            collapsed: bool,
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
        ) !bool {
            var changed = false;
            // Upstream _setNodeCollapseState leaves the synthetic root and
            // non-collapsible nodes unchanged but still recurses into children.
            if (node != self.root and node.collapsible and node.collapsed != collapsed) {
                node.collapsed = collapsed;
                changed = true;
            }
            if (recursive) {
                for (node.children.items) |child| {
                    if (try self.setCollapsedRecursive(child, collapsed, true)) changed = true;
                }
            }
            return changed;
        }

        pub fn expandToNode(self: *Self, node: *Node) !void {
            var highest_changed: ?*Node = null;
            var current = node.parent;
            while (current) |ancestor| : (current = ancestor.parent) {
                if (ancestor.collapsed) {
                    ancestor.collapsed = false;
                    highest_changed = ancestor;
                }
            }
            if (highest_changed) |top| {
                if (self.options.filter != null) {
                    _ = try self.updateRenderCount(self.root, .visible);
                } else {
                    // Recompute render_node_count along the uncollapsed chain
                    // from bottom-most changed ancestor up to `top`, then
                    // propagate the net delta above `top`.
                    var cur = node.parent;
                    var top_old: usize = top.render_node_count;
                    while (cur) |ancestor| {
                        var sum: usize = if (ancestor.visible and ancestor.parent != null) 1 else 0;
                        if (!ancestor.collapsed) {
                            for (ancestor.children.items) |child| sum += child.render_node_count;
                        }
                        if (ancestor == top) {
                            top_old = ancestor.render_node_count;
                            ancestor.render_node_count = sum;
                            self.propagateRenderCountDelta(ancestor.parent, top_old, sum);
                            break;
                        }
                        ancestor.render_node_count = sum;
                        cur = ancestor.parent;
                    }
                }
            }
        }

        pub fn expandTo(self: *Self, location: []const usize) !void {
            const node = try self.getNode(location);
            try self.expandToNode(node);
        }

        pub fn refilter(self: *Self) !void {
            _ = try self.updateRenderCount(self.root, .visible);
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            self.options.filter = filter;
            _ = try self.updateRenderCount(self.root, .visible);
        }

        pub fn getFirstElementChild(_: *Self, node: *Node) ?T {
            if (node.collapsed or node.children.items.len == 0) return null;
            return node.children.items[0].element;
        }

        pub fn getLastElementAncestor(_: *Self, node: ?*Node) ?T {
            var current = node;
            var last: ?T = null;
            while (current) |value| : (current = value.parent) last = value.element;
            return last;
        }

        /// Flattens the currently rendered nodes in list order.
        pub fn collectRendered(self: *Self, out: *std.array_list.Managed(*Node)) !void {
            // The root render count is the rendered row count; reserve it once
            // so the walk does not regrow the output list.
            try out.ensureTotalCapacity(out.items.len + self.root.render_node_count);
            try self.collectNode(self.root, out, false);
        }

        fn collectNode(
            self: *Self,
            node: *Node,
            out: *std.array_list.Managed(*Node),
            include_self: bool,
        ) !void {
            if (include_self and !node.visible) return;
            if (include_self and node.visible) try out.append(node);
            if (node.collapsed) return;
            for (node.children.items) |child| {
                try self.collectNode(child, out, true);
            }
        }

        pub fn rerender(self: *Self, node: *Node) !void {
            _ = try self.updateRenderCount(node, .visible);
        }
    };
}
