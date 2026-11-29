// Port of `src/vs/base/browser/ui/tree/compressedObjectTreeModel.ts`.
//
// Terminal adaptation: compression works on owned slices instead of JS
// iterables. The port keeps an uncompressed raw tree (with the `incompressible`
// flag) as the authoritative source and follows upstream's branch update:
// update the raw subtree, then recompress only the affected compressed group
// and splice either that group's children or the single group slot inside its
// parent.
//
// Allocation optimizations: raw nodes and single-element compressed slices use
// `MemoryPool`s, multi-element slices and raw child arrays are recycled by size
// class, and the compressed `ObjectTreeModel` is updated directly from the raw
// tree via a comptime adapter (`RawCompressedAdapter`) without building
// intermediate decompressed/compressed/model-element trees or retaining stale
// branches.

const std = @import("std");
const object_tree = @import("./objectTreeModel.zig");
const tree = @import("./tree.zig");

pub fn CompressedTreeElement(comptime T: type) type {
    return struct {
        element: T,
        children: []const CompressedTreeElement(T) = &.{},
        collapsible: ?bool = null,
        collapsed: ?bool = null,
        incompressible: bool = false,
    };
}

pub fn CompressedTreeNode(comptime T: type) type {
    return struct {
        elements: []const T,
        incompressible: bool = false,
    };
}

pub fn compress(comptime T: type, allocator: std.mem.Allocator, element: CompressedTreeElement(T)) !CompressedTreeElement(CompressedTreeNode(T)) {
    return compressAt(T, allocator, element);
}

fn compressAt(comptime T: type, allocator: std.mem.Allocator, start: CompressedTreeElement(T)) !CompressedTreeElement(CompressedTreeNode(T)) {
    const Node = CompressedTreeNode(T);
    const Out = CompressedTreeElement(Node);

    var chain_len: usize = 1;
    var tail = start;
    while (tail.children.len == 1 and !tail.children[0].incompressible) {
        tail = tail.children[0];
        chain_len += 1;
    }

    const owned_elements = try allocator.alloc(T, chain_len);
    errdefer allocator.free(owned_elements);
    var cur = start;
    owned_elements[0] = cur.element;
    for (1..chain_len) |i| {
        cur = cur.children[0];
        owned_elements[i] = cur.element;
    }

    const owned_children: []Out = if (tail.children.len == 0)
        &.{}
    else blk: {
        const buf = try allocator.alloc(Out, tail.children.len);
        var built: usize = 0;
        errdefer {
            for (buf[0..built]) |child| freeCompressed(T, allocator, child);
            allocator.free(buf);
        }
        for (tail.children, 0..) |child, i| {
            buf[i] = try compressAt(T, allocator, child);
            built = i + 1;
        }
        break :blk buf;
    };

    return .{
        .element = .{ .elements = owned_elements, .incompressible = start.incompressible },
        .children = owned_children,
        .collapsible = tail.collapsible,
        .collapsed = tail.collapsed,
    };
}

pub fn noCompress(comptime T: type, allocator: std.mem.Allocator, element: CompressedTreeElement(T)) !CompressedTreeElement(CompressedTreeNode(T)) {
    const Node = CompressedTreeNode(T);
    const Out = CompressedTreeElement(Node);

    const owned_elements = try allocator.alloc(T, 1);
    errdefer allocator.free(owned_elements);
    owned_elements[0] = element.element;

    const owned_children: []Out = if (element.children.len == 0)
        &.{}
    else blk: {
        const buf = try allocator.alloc(Out, element.children.len);
        var built: usize = 0;
        errdefer {
            for (buf[0..built]) |child| freeCompressed(T, allocator, child);
            allocator.free(buf);
        }
        for (element.children, 0..) |child, i| {
            buf[i] = try noCompress(T, allocator, child);
            built = i + 1;
        }
        break :blk buf;
    };

    return .{
        .element = .{ .elements = owned_elements, .incompressible = element.incompressible },
        .children = owned_children,
        .collapsible = element.collapsible,
        .collapsed = element.collapsed,
    };
}

pub fn decompress(comptime T: type, allocator: std.mem.Allocator, element: CompressedTreeElement(CompressedTreeNode(T))) !CompressedTreeElement(T) {
    return decompressAt(T, allocator, element, 0);
}

fn decompressAt(
    comptime T: type,
    allocator: std.mem.Allocator,
    element: CompressedTreeElement(CompressedTreeNode(T)),
    index: usize,
) !CompressedTreeElement(T) {
    const Out = CompressedTreeElement(T);
    if (index >= element.element.elements.len) return error.InvalidCompressedNode;

    const owned_children: []Out = if (index < element.element.elements.len - 1) blk: {
        const buf = try allocator.alloc(Out, 1);
        errdefer allocator.free(buf);
        buf[0] = try decompressAt(T, allocator, element, index + 1);
        break :blk buf;
    } else if (element.children.len == 0)
        &.{}
    else blk: {
        const buf = try allocator.alloc(Out, element.children.len);
        var built: usize = 0;
        errdefer {
            for (buf[0..built]) |child| freeDecompressed(T, allocator, child);
            allocator.free(buf);
        }
        for (element.children, 0..) |child, i| {
            buf[i] = try decompressAt(T, allocator, child, 0);
            built = i + 1;
        }
        break :blk buf;
    };

    const incompressible = index == 0 and element.element.incompressible;
    return .{
        .element = element.element.elements[index],
        .children = owned_children,
        .collapsible = element.collapsible,
        .collapsed = element.collapsed,
        .incompressible = incompressible,
    };
}

pub fn freeCompressed(comptime T: type, allocator: std.mem.Allocator, element: CompressedTreeElement(CompressedTreeNode(T))) void {
    for (element.children) |child| freeCompressed(T, allocator, child);
    allocator.free(element.children);
    allocator.free(element.element.elements);
}

pub fn freeDecompressed(comptime T: type, allocator: std.mem.Allocator, element: CompressedTreeElement(T)) void {
    for (element.children) |child| freeDecompressed(T, allocator, child);
    allocator.free(element.children);
}

pub fn CompressedObjectTreeModel(comptime T: type) type {
    const CompressedNode = CompressedTreeNode(T);
    const NodeContext = struct {
        pub fn hash(_: @This(), key: CompressedNode) u64 {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(std.mem.asBytes(&key.elements.len));
            hasher.update(std.mem.asBytes(&key.elements.ptr));
            return hasher.final();
        }
        pub fn eql(_: @This(), a: CompressedNode, b: CompressedNode) bool {
            return a.elements.len == b.elements.len and a.elements.ptr == b.elements.ptr;
        }
    };
    const Model = object_tree.ObjectTreeModelWithHash(CompressedNode, NodeContext);

    // Uncompressed source node. Unlike `ObjectTreeElement`, it keeps
    // `incompressible`, which compression needs across rebuilds, and its
    // per-element collapse state, which lets an expanded compressed group
    // survive a child update.
    const RawNode = struct {
        element: T,
        parent: ?*@This(),
        children: std.ArrayList(*@This()) = .empty,
        collapsible: ?bool = null,
        collapsed: ?bool = null,
        incompressible: bool = false,
    };

    return struct {
        const Self = @This();

        pub const Node = Model.Node;
        pub const ModelNode = Model.Node;
        pub const Element = CompressedTreeElement(T);

        const raw_children_bucket_count = 11;
        const max_pooled_raw_children = 256;
        const multi_element_buckets = 8; // exact lengths 2..9
        const max_pooled_elements = 128;

        allocator: std.mem.Allocator,
        user: []const u8,
        enabled: bool,
        model: Model,
        root_children: std.ArrayList(*RawNode) = .empty,
        raw_nodes: std.AutoHashMap(T, *RawNode),
        nodes: std.AutoHashMap(T, CompressedNode),
        filter: ?tree.TreeFilter(T) = null,
        raw_pool: std.heap.MemoryPool(RawNode) = .empty,
        raw_children_pool: [raw_children_bucket_count]std.ArrayList([]*RawNode) = @splat(.empty),
        raw_scratch: std.ArrayList(*RawNode) = .empty,
        single_element_pool: std.heap.MemoryPool(T) = .empty,
        elements_pool: [multi_element_buckets]std.ArrayList([]T) = @splat(.empty),

        const NodeMapCallbacks = struct {
            model: *Self,

            fn create(context: *anyopaque, node: *Model.Node) void {
                const self: *NodeMapCallbacks = @ptrCast(@alignCast(context));
                const compressed = node.element orelse return;
                for (compressed.elements) |element| {
                    self.model.nodes.put(element, compressed) catch {};
                }
            }

            fn delete(context: *anyopaque, node: *Model.Node) void {
                const self: *NodeMapCallbacks = @ptrCast(@alignCast(context));
                const compressed = node.element orelse return;
                for (compressed.elements) |element| {
                    if (self.model.nodes.get(element)) |current| {
                        if (current.elements.ptr == compressed.elements.ptr and
                            current.elements.len == compressed.elements.len)
                        {
                            _ = self.model.nodes.remove(element);
                        }
                    }
                }
                self.model.recycleElements(compressed.elements);
            }
        };

        /// Comptime adapter that reads compressed groups directly from `RawNode`
        /// chains for `IndexTreeModel.spliceNodeFrom`, avoiding intermediate
        /// compressed/decompressed/model-element trees and string ID formatting.
        const RawCompressedAdapter = struct {
            owner: *Self,
            enabled: bool,

            fn groupTail(self: RawCompressedAdapter, start: *RawNode) *RawNode {
                var cur = start;
                if (self.enabled) {
                    while (cur.children.items.len == 1 and !cur.children.items[0].incompressible) {
                        cur = cur.children.items[0];
                    }
                }
                return cur;
            }

            pub fn getChildren(self: RawCompressedAdapter, raw: *RawNode) []const *RawNode {
                return self.groupTail(raw).children.items;
            }

            pub fn isCollapsible(self: RawCompressedAdapter, raw: *RawNode, child_count: usize) bool {
                const tail = self.groupTail(raw);
                return (tail.collapsible orelse false) or child_count > 0;
            }

            pub fn isCollapsed(self: RawCompressedAdapter, raw: *RawNode) ?bool {
                return self.groupTail(raw).collapsed;
            }

            pub fn matchesNode(self: RawCompressedAdapter, node: *Model.Node, raw: *RawNode) bool {
                const existing = node.element orelse return false;
                if (existing.incompressible != raw.incompressible) return false;
                var cur = raw;
                var idx: usize = 0;
                while (true) {
                    if (idx >= existing.elements.len or existing.elements[idx] != cur.element) return false;
                    idx += 1;
                    if (!self.enabled or cur.children.items.len != 1 or cur.children.items[0].incompressible) break;
                    cur = cur.children.items[0];
                }
                return idx == existing.elements.len;
            }

            pub fn nodeHash(_: RawCompressedAdapter, node: *Model.Node) u64 {
                const existing = node.element orelse return 0;
                var hasher = std.hash.Wyhash.init(0);
                for (existing.elements) |element| std.hash.autoHash(&hasher, element);
                return hasher.final();
            }

            pub fn itemHash(self: RawCompressedAdapter, raw: *RawNode) u64 {
                var hasher = std.hash.Wyhash.init(0);
                var cur = raw;
                while (true) {
                    std.hash.autoHash(&hasher, cur.element);
                    if (!self.enabled or cur.children.items.len != 1 or cur.children.items[0].incompressible) break;
                    cur = cur.children.items[0];
                }
                return hasher.final();
            }

            pub fn createElement(self: RawCompressedAdapter, raw: *RawNode) !?CompressedNode {
                var chain_len: usize = 1;
                if (self.enabled) {
                    var tail = raw;
                    while (tail.children.items.len == 1 and !tail.children.items[0].incompressible) {
                        tail = tail.children.items[0];
                        chain_len += 1;
                    }
                }
                const elements = try self.owner.allocElements(chain_len);
                var cur = raw;
                elements[0] = cur.element;
                for (1..chain_len) |i| {
                    cur = cur.children.items[0];
                    elements[i] = cur.element;
                }
                return CompressedNode{
                    .elements = elements,
                    .incompressible = raw.incompressible,
                };
            }
        };

        /// Non-smart variant used for full rebuilds (`setCompressionEnabled`).
        const RawCompressedDirectAdapter = struct {
            inner: RawCompressedAdapter,

            pub fn getChildren(self: RawCompressedDirectAdapter, raw: *RawNode) []const *RawNode {
                return self.inner.getChildren(raw);
            }

            pub fn isCollapsible(self: RawCompressedDirectAdapter, raw: *RawNode, child_count: usize) bool {
                return self.inner.isCollapsible(raw, child_count);
            }

            pub fn isCollapsed(self: RawCompressedDirectAdapter, raw: *RawNode) ?bool {
                return self.inner.isCollapsed(raw);
            }

            pub fn createElement(self: RawCompressedDirectAdapter, raw: *RawNode) !?CompressedNode {
                return self.inner.createElement(raw);
            }
        };

        pub fn init(allocator: std.mem.Allocator, user: []const u8, compression_enabled: bool) !Self {
            return .{
                .allocator = allocator,
                .user = user,
                .enabled = compression_enabled,
                .model = try Model.init(allocator, user, false),
                .raw_nodes = std.AutoHashMap(T, *RawNode).init(allocator),
                .nodes = std.AutoHashMap(T, CompressedNode).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.freeLiveModelElements(self.model.model.root);
            for (&self.elements_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.single_element_pool.deinit(self.allocator);

            for (self.root_children.items) |child| self.freeLiveRawChildren(child);
            self.root_children.deinit(self.allocator);
            for (&self.raw_children_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.raw_scratch.deinit(self.allocator);
            self.raw_pool.deinit(self.allocator);

            self.raw_nodes.deinit();
            self.nodes.deinit();
            self.model.deinit();
        }

        fn freeLiveModelElements(self: *Self, node: *Model.Node) void {
            for (node.children.items) |child| self.freeLiveModelElements(child);
            if (node.element) |compressed| {
                if (compressed.elements.len > 1) {
                    self.allocator.free(compressed.elements);
                }
            }
        }

        fn freeLiveRawChildren(self: *Self, node: *RawNode) void {
            for (node.children.items) |child| self.freeLiveRawChildren(child);
            node.children.deinit(self.allocator);
        }

        fn allocElements(self: *Self, len: usize) ![]T {
            if (len == 1) {
                const ptr = try self.single_element_pool.create(self.allocator);
                return @as(*[1]T, ptr)[0..1];
            }
            if (len >= 2 and len < 2 + multi_element_buckets) {
                const b = len - 2;
                if (self.elements_pool[b].pop()) |buf| return buf;
            }
            return try self.allocator.alloc(T, len);
        }

        fn recycleElements(self: *Self, slice: []const T) void {
            if (slice.len == 0) return;
            if (slice.len == 1) {
                self.single_element_pool.destroy(@alignCast(@constCast(&slice[0])));
                return;
            }
            const mutable = @constCast(slice);
            if (slice.len >= 2 and slice.len < 2 + multi_element_buckets) {
                const b = slice.len - 2;
                if (self.elements_pool[b].items.len < max_pooled_elements) {
                    self.elements_pool[b].append(self.allocator, mutable) catch {
                        self.allocator.free(mutable);
                    };
                    return;
                }
            }
            self.allocator.free(mutable);
        }

        fn rawBucketIndex(len: usize) usize {
            if (len == 0) return 0;
            return @min(std.math.log2_int(usize, len), raw_children_bucket_count - 1);
        }

        fn allocRawChildren(self: *Self, count: usize) !std.ArrayList(*RawNode) {
            if (count == 0) return .empty;
            const b = rawBucketIndex(count);
            if (self.raw_children_pool[b].items.len > 0) {
                const last = self.raw_children_pool[b].items[self.raw_children_pool[b].items.len - 1];
                if (last.len >= count) {
                    _ = self.raw_children_pool[b].pop();
                    return .initBuffer(last);
                }
            }
            if (b + 1 < raw_children_bucket_count and self.raw_children_pool[b + 1].items.len > 0) {
                return .initBuffer(self.raw_children_pool[b + 1].pop().?);
            }
            return .initBuffer(try self.allocator.alloc(*RawNode, count));
        }

        fn recycleRawChildren(self: *Self, children: *std.ArrayList(*RawNode)) void {
            if (children.capacity == 0) return;
            const buf = children.allocatedSlice();
            children.* = .empty;
            if (buf.len <= 1024) {
                const b = rawBucketIndex(buf.len);
                if (self.raw_children_pool[b].items.len < max_pooled_raw_children) {
                    self.raw_children_pool[b].append(self.allocator, buf) catch {
                        self.allocator.free(buf);
                    };
                    return;
                }
            }
            self.allocator.free(buf);
        }

        pub fn size(self: *const Self) usize {
            return self.nodes.count();
        }

        fn buildRaw(self: *Self, element: CompressedTreeElement(T), parent: ?*RawNode, preserve: bool) !*RawNode {
            const node = try self.raw_pool.create(self.allocator);
            errdefer self.raw_pool.destroy(node);

            var collapsed = element.collapsed;
            var collapsible = element.collapsible;
            if (preserve) {
                if (self.raw_nodes.get(element.element)) |old| {
                    if (collapsed == null) collapsed = old.collapsed;
                    if (collapsible == null) collapsible = old.collapsible;
                }
            }

            var node_children = try self.allocRawChildren(element.children.len);
            errdefer {
                for (node_children.items) |child| self.destroyRawSubtree(child);
                self.recycleRawChildren(&node_children);
            }

            node.* = .{
                .element = element.element,
                .parent = parent,
                .children = .empty,
                .collapsible = collapsible,
                .collapsed = collapsed,
                .incompressible = element.incompressible,
            };

            for (element.children) |child| {
                const raw_child = try self.buildRaw(child, node, preserve);
                node_children.appendAssumeCapacity(raw_child);
            }
            node.children = node_children;
            return node;
        }

        fn registerRaw(self: *Self, node: *RawNode) !void {
            try self.raw_nodes.put(node.element, node);
            for (node.children.items) |child| try self.registerRaw(child);
        }

        fn destroyRawSubtree(self: *Self, node: *RawNode) void {
            for (node.children.items) |child| self.destroyRawSubtree(child);
            self.recycleRawChildren(&node.children);
            if (self.raw_nodes.get(node.element)) |candidate| {
                if (candidate == node) _ = self.raw_nodes.remove(node.element);
            }
            self.raw_pool.destroy(node);
        }

        /// Copies the compressed model's collapse state back into the raw
        /// tree. A compressed group's state belongs to every element in it,
        /// matching `decompress()`, so regrouping keeps the same expansion.
        fn captureCollapseState(self: *Self) void {
            self.captureNodeCollapse(self.model.model.root);
        }

        fn captureNodeCollapse(self: *Self, node: *Model.Node) void {
            if (node.element) |compressed_node| {
                for (compressed_node.elements) |element| {
                    if (self.raw_nodes.get(element)) |raw| raw.collapsed = node.collapsed;
                }
            }
            for (node.children.items) |child| self.captureNodeCollapse(child);
        }

        /// Replaces children of `element` in the uncompressed source tree, then
        /// recompresses only the compressed branch that contains `element`.
        /// Matches upstream `CompressedObjectTreeModel.setChildren`: update the
        /// affected group, and replace either that group's children or the
        /// group itself inside its parent when group membership changed.
        pub fn setChildren(
            self: *Self,
            element: ?T,
            children: []const CompressedTreeElement(T),
        ) !void {
            if (element == null) {
                self.captureCollapseState();
                try self.replaceRawChildren(null, children);
                try self.spliceRawSmart(
                    self.model.model.root,
                    0,
                    std.math.maxInt(usize),
                    self.root_children.items,
                    std.math.maxInt(usize),
                );
                return;
            }

            const parent_raw = self.raw_nodes.get(element.?) orelse return error.TreeNotFound;
            const compressed_node = self.nodes.get(element.?) orelse return error.TreeNotFound;
            const model_node = try self.model.getNode(compressed_node);
            const group_head_raw = self.raw_nodes.get(compressed_node.elements[0]) orelse return error.TreeNotFound;

            self.captureNodeCollapse(model_node);
            try self.replaceRawChildren(parent_raw, children);

            const adapter = RawCompressedAdapter{ .owner = self, .enabled = self.enabled };
            if (adapter.matchesNode(model_node, group_head_raw)) {
                const tail = adapter.groupTail(group_head_raw);
                model_node.collapsible = adapter.isCollapsible(group_head_raw, tail.children.items.len);
                try self.spliceRawSmart(model_node, 0, std.math.maxInt(usize), tail.children.items, 1);
                return;
            }

            const parent_model = model_node.parent orelse return error.TreeNotFound;
            const child_index = for (parent_model.children.items, 0..) |candidate, idx| {
                if (candidate == model_node) break idx;
            } else return error.TreeNotFound;

            const single = [_]*RawNode{group_head_raw};
            const depth = if (model_node.depth > parent_model.depth) model_node.depth - parent_model.depth else 1;
            try self.spliceRawSmart(parent_model, child_index, 1, &single, depth);
        }

        fn spliceRawSmart(
            self: *Self,
            parent: *Model.Node,
            index: usize,
            delete_count: usize,
            raw_children: []const *RawNode,
            diff_depth: usize,
        ) !void {
            var callbacks = NodeMapCallbacks{ .model = self };
            const adapter = RawCompressedAdapter{ .owner = self, .enabled = self.enabled };
            try self.model.spliceNodeFrom(
                parent,
                index,
                delete_count,
                raw_children,
                adapter,
                .{
                    .diff_depth = diff_depth,
                    .on_did_create_node = NodeMapCallbacks.create,
                    .on_did_delete_node = NodeMapCallbacks.delete,
                    .callback_context = &callbacks,
                },
                false,
            );
        }

        fn replaceRawChildren(
            self: *Self,
            parent: ?*RawNode,
            children: []const CompressedTreeElement(T),
        ) !void {
            const target = if (parent) |value| &value.children else &self.root_children;

            // Fast path when replacing with no children: just destroy old ones.
            if (children.len == 0) {
                for (target.items) |old| self.destroyRawSubtree(old);
                target.clearRetainingCapacity();
                return;
            }

            // Build new raw nodes before destroying old ones so collapse and
            // collapsible state can be preserved from `self.raw_nodes`.
            self.raw_scratch.clearRetainingCapacity();
            try self.raw_scratch.ensureTotalCapacity(self.allocator, children.len);
            errdefer {
                for (self.raw_scratch.items) |child| self.destroyRawSubtree(child);
                self.raw_scratch.clearRetainingCapacity();
            }

            for (children) |child| {
                const raw = try self.buildRaw(child, parent, true);
                try self.registerRaw(raw);
                self.raw_scratch.appendAssumeCapacity(raw);
            }

            for (target.items) |old| self.destroyRawSubtree(old);

            if (target.capacity < self.raw_scratch.items.len) {
                self.recycleRawChildren(target);
                target.* = try self.allocRawChildren(self.raw_scratch.items.len);
            } else {
                target.clearRetainingCapacity();
            }
            target.appendSliceAssumeCapacity(self.raw_scratch.items);
            self.raw_scratch.clearRetainingCapacity();
        }

        fn rebuild(self: *Self) !void {
            var callbacks = NodeMapCallbacks{ .model = self };
            const direct = RawCompressedDirectAdapter{
                .inner = .{ .owner = self, .enabled = self.enabled },
            };
            // Replace all root children directly: old model nodes, child arrays,
            // and element slices are recycled through their pools before the new
            // tree is populated.
            try self.model.spliceNodeFrom(
                self.model.model.root,
                0,
                std.math.maxInt(usize),
                self.root_children.items,
                direct,
                .{
                    .on_did_create_node = NodeMapCallbacks.create,
                    .on_did_delete_node = NodeMapCallbacks.delete,
                    .callback_context = &callbacks,
                },
                false,
            );
        }

        fn filterNode(context: *anyopaque, node: ?CompressedNode, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = node orelse return .visible;
            const filter = self.filter orelse return .visible;
            if (value.elements.len == 0) return .visible;

            // Upstream mapOptions(): run the user filter along the compressed
            // path, threading the accumulated visibility into the next element.
            var visibility = parent_visibility;
            var index: usize = 0;
            while (index + 1 < value.elements.len) : (index += 1) {
                visibility = filter.filter(filter.context, value.elements[index], visibility);
            }
            return filter.filter(filter.context, value.elements[value.elements.len - 1], visibility);
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            self.filter = filter;
            if (filter == null) {
                try self.model.setFilter(null);
            } else {
                try self.model.setFilter(.{
                    .context = @ptrCast(self),
                    .filter = filterNode,
                });
            }
        }

        pub fn refilter(self: *Self) !void {
            try self.model.refilter();
        }

        pub fn has(self: *Self, element: ?T) bool {
            if (element == null) return true;
            return self.nodes.contains(element.?);
        }

        fn compressedNode(self: *Self, element: ?T) !CompressedNode {
            if (element == null) return error.TreeNotFound;
            return self.nodes.get(element.?) orelse error.TreeNotFound;
        }

        pub fn getNode(self: *Self, element: ?T) !*Model.Node {
            if (element == null) return self.model.model.root;
            return self.model.getNode(try self.compressedNode(element));
        }

        /// Alias matching upstream `getCompressedTreeNode`.
        pub fn getCompressedTreeNode(self: *Self, element: ?T) !*Model.Node {
            return self.getNode(element);
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            return self.model.getListIndex(try self.compressedNode(element));
        }

        pub fn getListRenderCount(self: *Self, element: ?T) !usize {
            return self.model.getListRenderCount(try self.compressedNode(element));
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            const compressed_node = self.compressedNode(element) catch return false;
            return self.model.isCollapsed(compressed_node);
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: bool, recursive: bool) !bool {
            return self.model.setCollapsed(try self.compressedNode(element), collapsed, recursive);
        }

        /// Model-agnostic collapse entry point used by `AbstractTreeForModel`.
        /// The element here is the compressed node's element, not a raw `T`.
        pub fn setCollapsedElement(self: *Self, element: ?CompressedNode, collapsed: bool, recursive: bool) !bool {
            return self.model.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            const compressed_node = self.compressedNode(element) catch return false;
            return self.model.isCollapsible(compressed_node);
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: bool) !bool {
            return self.model.setCollapsible(try self.compressedNode(element), collapsible);
        }

        pub fn collectRendered(self: *Self, out: *std.array_list.Managed(*Model.Node)) !void {
            try self.model.collectRendered(out);
        }

        pub fn isCompressionEnabled(self: *const Self) bool {
            return self.enabled;
        }

        pub fn setCompressionEnabled(self: *Self, enabled: bool) !void {
            if (self.enabled == enabled) return;
            self.captureCollapseState();
            self.enabled = enabled;
            try self.rebuild();
        }
    };
}
