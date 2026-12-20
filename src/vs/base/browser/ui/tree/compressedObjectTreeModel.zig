// Port of `src/vs/base/browser/ui/tree/compressedObjectTreeModel.ts`.
//
// Terminal adaptation: compression works on slices/comptime adapters instead of
// JS iterables, and `TFilterData` generics are omitted. Like upstream, this
// model stores only the compressed `ObjectTreeModel` plus a direct element map
// (`T -> *Model.Node`) with no duplicate uncompressed mirror tree: branch
// updates inspect only the single affected compressed group and splice either
// its children (when group membership is unchanged) or that single group slot
// in its parent.
//
// Allocation optimizations: single-element compressed slices use a
// `MemoryPool(T)`, multi-element slices (2..9) are recycled by exact length,
// `nodes` maps `T -> *Model.Node` directly (one HashMap lookup instead of two),
// `setChildrenFrom` compresses directly from caller data (including
// `CompressibleAsyncDataTree`) without intermediate element trees, and
// `setCompressionEnabled` uses smart diffing to reuse unchanged nodes.

const std = @import("std");
const event = @import("../../../common/event.zig");
const object_tree = @import("./objectTreeModel.zig");
const tree = @import("./tree.zig");

pub fn CompressedTreeElement(comptime T: type) type {
    return struct {
        element: T,
        children: []const CompressedTreeElement(T) = &.{},
        collapsible: ?bool = null,
        collapsed: ?bool = null,
        collapse_state: ?tree.ObjectTreeElementCollapseState = null,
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
        .collapse_state = tail.collapse_state,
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
        .collapse_state = element.collapse_state,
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
        .collapse_state = element.collapse_state,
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

    return struct {
        const Self = @This();

        pub const Node = Model.Node;
        pub const ModelNode = Model.Node;
        pub const Element = CompressedTreeElement(T);

        pub const Options = struct {
            compression_enabled: bool = true,
            collapse_by_default: bool = false,
            allow_non_collapsible_parents: bool = false,
            auto_expand_single_children: bool = false,
            sorter: ?tree.TreeSorter(T) = null,
        };

        pub const SetChildrenOptions = struct {
            diff_identity_provider: ?tree.IdentityProvider(T) = null,
            diff_depth: usize = std.math.maxInt(usize),
            use_smart_adapter: bool = false,
            on_did_create_node: ?Model.Index.NodeCallback = null,
            on_did_delete_node: ?Model.Index.NodeCallback = null,
            callback_context: ?*anyopaque = null,
        };

        const multi_element_buckets = 8; // exact lengths 2..9
        const max_pooled_elements = 128;

        allocator: std.mem.Allocator,
        user: []const u8,
        enabled: bool,
        model: Model,
        /// Direct map from every uncompressed element `T` to its compressed
        /// `*Model.Node` (single HashMap lookup for all queries).
        nodes: std.AutoHashMap(T, *Model.Node),
        filter: ?tree.TreeFilter(T) = null,
        sorter: ?tree.TreeSorter(T) = null,
        single_element_pool: std.heap.MemoryPool(T) = .empty,
        elements_pool: [multi_element_buckets]std.ArrayList([]T) = @splat(.empty),
        /// Deferred recycle queue so deleted nodes' `elements` slices stay valid
        /// while `on_did_splice_model` listeners inspect `deleted_nodes`.
        pending_recycle: std.ArrayList([]const T) = .empty,

        const NodeMapCallbacks = struct {
            model: *Self,
            user_create: ?Model.Index.NodeCallback = null,
            user_delete: ?Model.Index.NodeCallback = null,
            user_context: ?*anyopaque = null,

            fn create(context: *anyopaque, node: *Model.Node) void {
                const self: *NodeMapCallbacks = @ptrCast(@alignCast(context));
                if (node.element) |compressed| {
                    for (compressed.elements) |element| {
                        self.model.nodes.putAssumeCapacity(element, node);
                    }
                }
                if (self.user_create) |cb| cb(self.user_context orelse context, node);
            }

            fn delete(context: *anyopaque, node: *Model.Node) void {
                const self: *NodeMapCallbacks = @ptrCast(@alignCast(context));
                if (node.element) |compressed| {
                    for (compressed.elements) |element| {
                        if (self.model.nodes.get(element)) |current| {
                            if (current == node) _ = self.model.nodes.remove(element);
                        }
                    }
                    self.model.pending_recycle.append(self.model.allocator, compressed.elements) catch {
                        self.model.recycleElements(compressed.elements);
                    };
                }
                if (self.user_delete) |cb| cb(self.user_context orelse context, node);
            }
        };

        const DirectElementReader = struct {
            pub fn getElement(_: DirectElementReader, item: Element) T {
                return item.element;
            }
            pub fn getChildren(_: DirectElementReader, item: Element) []const Element {
                return item.children;
            }
            pub fn isIncompressible(_: DirectElementReader, item: Element) bool {
                return item.incompressible;
            }
            pub fn getCollapsible(_: DirectElementReader, item: Element) ?bool {
                return item.collapsible;
            }
            pub fn getCollapsed(_: DirectElementReader, item: Element) ?bool {
                return item.collapsed;
            }
            pub fn getCollapseState(_: DirectElementReader, item: Element) ?tree.ObjectTreeElementCollapseState {
                return item.collapse_state;
            }
        };

        const CollapseResolution = struct {
            collapsible: bool,
            collapsed: ?bool,
        };

        /// Comptime adapter that compresses directly from an external element
        /// tree (either `CompressedTreeElement(T)` or `AsyncNode`) into
        /// `IndexTreeModel.spliceNodeFrom`, avoiding intermediate compressed
        /// trees and duplicate `RawNode` mirrors.
        fn CompressInputAdapter(comptime Reader: type, comptime Item: type) type {
            return struct {
                const Adapter = @This();
                owner: *Self,
                reader: Reader,
                enabled: bool,
                identity_provider: ?tree.IdentityProvider(T) = null,

                const ChainTail = struct {
                    tail: Item,
                    len: usize,
                };

                fn walkChain(self: Adapter, start: Item) ChainTail {
                    var cur = start;
                    var len: usize = 1;
                    if (self.enabled) {
                        while (true) {
                            const ch = self.reader.getChildren(cur);
                            if (ch.len != 1 or self.reader.isIncompressible(ch[0])) break;
                            cur = ch[0];
                            len += 1;
                        }
                    }
                    return .{ .tail = cur, .len = len };
                }

                pub fn getChildren(self: Adapter, item: Item) []const Item {
                    return self.reader.getChildren(self.walkChain(item).tail);
                }

                pub fn resolveCollapse(self: Adapter, item: Item, child_count: usize) CollapseResolution {
                    const tail = self.walkChain(item).tail;
                    const old: ?*Model.Node = self.owner.nodes.get(self.reader.getElement(tail));

                    const collapse_state = if (@hasDecl(Reader, "getCollapseState"))
                        self.reader.getCollapseState(tail)
                    else
                        null;

                    const resolved_collapsed: ?bool = if (collapse_state) |state| switch (state) {
                        .expanded => false,
                        .collapsed => true,
                        .preserve_or_expanded => if (old) |n| n.collapsed else false,
                        .preserve_or_collapsed => if (old) |n| n.collapsed else true,
                    } else if (self.reader.getCollapsed(tail)) |value|
                        value
                    else if (old) |n|
                        n.collapsed
                    else
                        null;

                    const collapsible_opt: ?bool = if (self.reader.getCollapsible(tail)) |value|
                        value
                    else if (old) |n|
                        n.collapsible
                    else
                        null;

                    var collapsible = collapsible_opt orelse (resolved_collapsed != null);
                    if (!self.owner.model.model.options.allow_non_collapsible_parents) {
                        collapsible = collapsible or child_count > 0;
                    }
                    return .{
                        .collapsible = collapsible,
                        .collapsed = resolved_collapsed,
                    };
                }

                pub fn matchesNode(self: Adapter, node: *Model.Node, item: Item) bool {
                    const existing = node.element orelse return false;
                    if (existing.incompressible != self.reader.isIncompressible(item)) return false;
                    var cur = item;
                    var idx: usize = 0;
                    while (true) {
                        if (idx >= existing.elements.len) return false;
                        const cur_el = self.reader.getElement(cur);
                        if (self.identity_provider) |id_prov| {
                            const a = id_prov.get_id(id_prov.context, existing.elements[idx]);
                            const b = id_prov.get_id(id_prov.context, cur_el);
                            if (!std.mem.eql(u8, a, b)) return false;
                        } else {
                            if (existing.elements[idx] != cur_el) return false;
                        }
                        idx += 1;
                        if (!self.enabled) break;
                        const ch = self.reader.getChildren(cur);
                        if (ch.len != 1 or self.reader.isIncompressible(ch[0])) break;
                        cur = ch[0];
                    }
                    return idx == existing.elements.len;
                }

                pub fn nodeHash(self: Adapter, node: *Model.Node) u64 {
                    const existing = node.element orelse return 0;
                    var hasher = std.hash.Wyhash.init(0);
                    hasher.update(std.mem.asBytes(&existing.incompressible));
                    for (existing.elements) |el| {
                        if (self.identity_provider) |id_prov| {
                            hasher.update(id_prov.get_id(id_prov.context, el));
                            hasher.update("\x00");
                        } else {
                            std.hash.autoHash(&hasher, el);
                        }
                    }
                    return hasher.final();
                }

                pub fn itemHash(self: Adapter, item: Item) u64 {
                    var hasher = std.hash.Wyhash.init(0);
                    const inc = self.reader.isIncompressible(item);
                    hasher.update(std.mem.asBytes(&inc));
                    var cur = item;
                    while (true) {
                        const cur_el = self.reader.getElement(cur);
                        if (self.identity_provider) |id_prov| {
                            hasher.update(id_prov.get_id(id_prov.context, cur_el));
                            hasher.update("\x00");
                        } else {
                            std.hash.autoHash(&hasher, cur_el);
                        }
                        if (!self.enabled) break;
                        const ch = self.reader.getChildren(cur);
                        if (ch.len != 1 or self.reader.isIncompressible(ch[0])) break;
                        cur = ch[0];
                    }
                    return hasher.final();
                }

                pub fn createElement(self: Adapter, item: Item) !?CompressedNode {
                    const info = self.walkChain(item);
                    const elements = try self.owner.allocElements(info.len);
                    var cur = item;
                    elements[0] = self.reader.getElement(cur);
                    for (1..info.len) |i| {
                        cur = self.reader.getChildren(cur)[0];
                        elements[i] = self.reader.getElement(cur);
                    }
                    return CompressedNode{
                        .elements = elements,
                        .incompressible = self.reader.isIncompressible(item),
                    };
                }
            };
        }

        pub fn init(allocator: std.mem.Allocator, user: []const u8, compression_enabled: bool) !Self {
            return initWithOptions(allocator, user, .{ .compression_enabled = compression_enabled });
        }

        pub fn initWithOptions(allocator: std.mem.Allocator, user: []const u8, options: Options) !Self {
            return .{
                .allocator = allocator,
                .user = user,
                .enabled = options.compression_enabled,
                .model = try Model.initWithOptions(allocator, user, .{
                    .collapse_by_default = options.collapse_by_default,
                    .allow_non_collapsible_parents = options.allow_non_collapsible_parents,
                    .auto_expand_single_children = options.auto_expand_single_children,
                }),
                .nodes = std.AutoHashMap(T, *Model.Node).init(allocator),
                .sorter = options.sorter,
            };
        }

        pub fn deinit(self: *Self) void {
            self.flushRecycle();
            self.pending_recycle.deinit(self.allocator);
            self.freeLiveModelElements(self.model.model.root);
            for (&self.elements_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.single_element_pool.deinit(self.allocator);
            self.nodes.deinit();
            self.model.deinit();
        }

        pub fn onDidSpliceModel(self: *Self) *event.Emitter(Model.Index.ModelSpliceEvent) {
            return self.model.onDidSpliceModel();
        }

        pub fn onDidSpliceRenderedNodes(self: *Self) *event.Emitter(Model.Index.ListSpliceData) {
            return self.model.onDidSpliceRenderedNodes();
        }

        pub fn onDidChangeCollapseState(self: *Self) *event.Emitter(Model.Index.CollapseStateEvent) {
            return self.model.onDidChangeCollapseState();
        }

        pub fn onDidChangeRenderNodeCount(self: *Self) *event.Emitter(*Model.Node) {
            return self.model.onDidChangeRenderNodeCount();
        }

        fn flushRecycle(self: *Self) void {
            for (self.pending_recycle.items) |slice| self.recycleElements(slice);
            self.pending_recycle.clearRetainingCapacity();
        }

        fn freeLiveModelElements(self: *Self, node: *Model.Node) void {
            for (node.children.items) |child| self.freeLiveModelElements(child);
            if (node.element) |compressed| {
                if (compressed.elements.len > 1) {
                    self.allocator.free(compressed.elements);
                }
            }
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

        pub fn size(self: *const Self) usize {
            return self.nodes.count();
        }

        fn countReaderElements(comptime Reader: type, items: anytype, reader: Reader) usize {
            var total: usize = items.len;
            for (items) |item| {
                const sub = reader.getChildren(item);
                if (sub.len > 0) total += countReaderElements(Reader, sub, reader);
            }
            return total;
        }

        fn sortElementsRecursive(
            allocator: std.mem.Allocator,
            items: []const Element,
            sorter: tree.TreeSorter(T),
        ) ![]Element {
            if (items.len == 0) return &.{};
            const copy = try allocator.alloc(Element, items.len);
            for (items, 0..) |item, i| {
                copy[i] = item;
                if (item.children.len > 0) {
                    copy[i].children = try sortElementsRecursive(allocator, item.children, sorter);
                }
            }
            const SortCtx = struct {
                s: tree.TreeSorter(T),
                fn lessThan(ctx: @This(), a: Element, b: Element) bool {
                    return ctx.s.compare(ctx.s.context, a.element, b.element) < 0;
                }
            };
            std.mem.sort(Element, copy, SortCtx{ .s = sorter }, SortCtx.lessThan);
            return copy;
        }

        /// Replaces children of `element` (or root when `null`) and recompresses
        /// only the affected compressed group, matching upstream
        /// `CompressedObjectTreeModel.setChildren`.
        pub fn setChildren(
            self: *Self,
            element: ?T,
            children: []const Element,
        ) !void {
            return self.setChildrenWithOptions(element, children, .{});
        }

        pub fn setChildrenWithOptions(
            self: *Self,
            element: ?T,
            children: []const Element,
            options: SetChildrenOptions,
        ) !void {
            var sort_arena: ?std.heap.ArenaAllocator = null;
            defer if (sort_arena) |*arena| arena.deinit();
            const effective_children: []const Element = if (self.sorter) |sorter| blk: {
                sort_arena = std.heap.ArenaAllocator.init(self.allocator);
                break :blk try sortElementsRecursive(sort_arena.?.allocator(), children, sorter);
            } else children;
            try self.setChildrenFrom(element, effective_children, DirectElementReader{}, options);
        }

        /// Direct comptime-adapter `setChildren` used by both `setChildren` and
        /// `CompressibleAsyncDataTree` without allocating intermediate element
        /// trees.
        pub fn setChildrenFrom(
            self: *Self,
            element: ?T,
            children: anytype,
            reader: anytype,
            options: SetChildrenOptions,
        ) !void {
            defer self.flushRecycle();
            const Reader = @TypeOf(reader);
            const Item = std.meta.Elem(@TypeOf(children));
            const Adapter = CompressInputAdapter(Reader, Item);

            const adapter = Adapter{
                .owner = self,
                .reader = reader,
                .enabled = self.enabled,
                .identity_provider = options.diff_identity_provider,
            };
            var callbacks = NodeMapCallbacks{
                .model = self,
                .user_create = options.on_did_create_node,
                .user_delete = options.on_did_delete_node,
                .user_context = options.callback_context,
            };
            const incoming = countReaderElements(Reader, children, reader);

            const use_smart = options.diff_identity_provider != null or options.use_smart_adapter;

            if (element == null) {
                if (incoming > 0) try self.nodes.ensureUnusedCapacity(@intCast(incoming));
                try self.model.spliceNodeFrom(
                    self.model.model.root,
                    0,
                    std.math.maxInt(usize),
                    children,
                    adapter,
                    .{
                        .diff_depth = options.diff_depth,
                        .use_smart_adapter = use_smart,
                        .on_did_create_node = NodeMapCallbacks.create,
                        .on_did_delete_node = NodeMapCallbacks.delete,
                        .callback_context = &callbacks,
                    },
                    true,
                );
                return;
            }

            const model_node = self.nodes.get(element.?) orelse return error.TreeNotFound;
            const compressed = model_node.element orelse return error.TreeNotFound;
            const pos = std.mem.indexOfScalar(T, compressed.elements, element.?) orelse return error.TreeNotFound;
            const is_tail = pos + 1 == compressed.elements.len;
            const absorbs_single_child = self.enabled and children.len == 1 and !reader.isIncompressible(children[0]);

            // Fast path (Case 1): compressed group membership is unchanged!
            // Splice `children` directly under `model_node` without touching its parent.
            if (is_tail and !absorbs_single_child) {
                if (incoming > 0) try self.nodes.ensureUnusedCapacity(@intCast(incoming));
                if (!self.model.model.options.allow_non_collapsible_parents and children.len > 0) {
                    model_node.collapsible = true;
                }
                try self.model.spliceNodeFrom(
                    model_node,
                    0,
                    std.math.maxInt(usize),
                    children,
                    adapter,
                    .{
                        .diff_depth = if (options.diff_identity_provider != null) options.diff_depth else 1,
                        .use_smart_adapter = use_smart,
                        .on_did_create_node = NodeMapCallbacks.create,
                        .on_did_delete_node = NodeMapCallbacks.delete,
                        .callback_context = &callbacks,
                    },
                    true,
                );
                return;
            }

            // Case 2 (group grew by absorbing single-child chain) or
            // Case 3 (group shrank at `pos < len - 1`):
            // Replace the single `model_node` slot inside `model_node.parent`.
            const parent_model = model_node.parent orelse return error.TreeNotFound;
            const child_index = model_node.index_in_parent;
            const prefix_len = pos + 1;

            // Copy prefix elements into stack/heap buffer because `model_node`
            // will be replaced during the 1-slot splice.
            var prefix_stack: [32]T = undefined;
            var prefix_heap: ?[]T = null;
            defer if (prefix_heap) |buf| self.allocator.free(buf);
            const prefix_copy: []const T = if (prefix_len <= prefix_stack.len) blk: {
                @memcpy(prefix_stack[0..prefix_len], compressed.elements[0..prefix_len]);
                break :blk prefix_stack[0..prefix_len];
            } else blk: {
                const buf = try self.allocator.dupe(T, compressed.elements[0..prefix_len]);
                prefix_heap = buf;
                break :blk buf;
            };

            try self.nodes.ensureUnusedCapacity(@intCast(prefix_len + incoming));

            const NoSmart = struct {
                inner: Adapter,
                pub fn getChildren(ns: @This(), item: Item) []const Item {
                    return ns.inner.getChildren(item);
                }
                pub fn resolveCollapse(ns: @This(), item: Item, child_count: usize) CollapseResolution {
                    return ns.inner.resolveCollapse(item, child_count);
                }
                pub fn createElement(ns: @This(), item: Item) !?CompressedNode {
                    return ns.inner.createElement(item);
                }
            };

            // Materialize the single regrouped chain `[e_0 -> ... -> e_{pos}]`
            // pointing to `children` and splice that 1 slot inside `parent_model`.
            if (comptime Item == Element) {
                var chain_stack: [32]Element = undefined;
                var chain_heap: ?[]Element = null;
                defer if (chain_heap) |buf| self.allocator.free(buf);
                const chain: []Element = if (prefix_len <= chain_stack.len)
                    chain_stack[0..prefix_len]
                else blk: {
                    const buf = try self.allocator.alloc(Element, prefix_len);
                    chain_heap = buf;
                    break :blk buf;
                };
                var idx: usize = prefix_len;
                while (idx > 0) {
                    idx -= 1;
                    chain[idx] = .{
                        .element = prefix_copy[idx],
                        .children = if (idx + 1 == prefix_len) children else chain[idx + 1 .. idx + 2],
                        .collapsible = model_node.collapsible,
                        .collapsed = model_node.collapsed,
                        .incompressible = idx == 0 and compressed.incompressible,
                    };
                }
                const single = chain[0..1];
                try self.model.spliceNodeFrom(
                    parent_model,
                    child_index,
                    1,
                    single,
                    NoSmart{ .inner = adapter },
                    .{
                        .on_did_create_node = NodeMapCallbacks.create,
                        .on_did_delete_node = NodeMapCallbacks.delete,
                        .callback_context = &callbacks,
                    },
                    true,
                );
            } else {
                // Generic `Item` (e.g. `AsyncNode` from `CompressibleAsyncDataTree`):
                // Convert `children` + prefix into a scratch-arena `Element` chain
                // (only runs when a compressed group's membership actually changes).
                var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch_arena.deinit();
                const sa = scratch_arena.allocator();
                const converted_children = try convertToElements(Reader, sa, children, reader);
                const chain = try sa.alloc(Element, prefix_len);
                var idx: usize = prefix_len;
                while (idx > 0) {
                    idx -= 1;
                    chain[idx] = .{
                        .element = prefix_copy[idx],
                        .children = if (idx + 1 == prefix_len) converted_children else chain[idx + 1 .. idx + 2],
                        .collapsible = model_node.collapsible,
                        .collapsed = model_node.collapsed,
                        .incompressible = idx == 0 and compressed.incompressible,
                    };
                }
                const DirectAdapter = CompressInputAdapter(DirectElementReader, Element);
                const NoSmartDirect = struct {
                    inner: DirectAdapter,
                    pub fn getChildren(ns: @This(), item: Element) []const Element {
                        return ns.inner.getChildren(item);
                    }
                    pub fn resolveCollapse(ns: @This(), item: Element, child_count: usize) CollapseResolution {
                        return ns.inner.resolveCollapse(item, child_count);
                    }
                    pub fn createElement(ns: @This(), item: Element) !?CompressedNode {
                        return ns.inner.createElement(item);
                    }
                };
                const direct_adapter = DirectAdapter{
                    .owner = self,
                    .reader = DirectElementReader{},
                    .enabled = self.enabled,
                    .identity_provider = options.diff_identity_provider,
                };
                try self.model.spliceNodeFrom(
                    parent_model,
                    child_index,
                    1,
                    chain[0..1],
                    NoSmartDirect{ .inner = direct_adapter },
                    .{
                        .on_did_create_node = NodeMapCallbacks.create,
                        .on_did_delete_node = NodeMapCallbacks.delete,
                        .callback_context = &callbacks,
                    },
                    true,
                );
            }
        }

        fn convertToElements(
            comptime Reader: type,
            allocator: std.mem.Allocator,
            items: anytype,
            reader: Reader,
        ) ![]Element {
            if (items.len == 0) return &.{};
            const out = try allocator.alloc(Element, items.len);
            for (items, 0..) |item, i| {
                const sub = reader.getChildren(item);
                out[i] = .{
                    .element = reader.getElement(item),
                    .children = try convertToElements(Reader, allocator, sub, reader),
                    .collapsible = reader.getCollapsible(item),
                    .collapsed = reader.getCollapsed(item),
                    .collapse_state = if (@hasDecl(Reader, "getCollapseState")) reader.getCollapseState(item) else null,
                    .incompressible = reader.isIncompressible(item),
                };
            }
            return out;
        }

        fn decompressModelChildren(allocator: std.mem.Allocator, nodes: []const *Model.Node) ![]Element {
            if (nodes.len == 0) return &.{};
            const out = try allocator.alloc(Element, nodes.len);
            for (nodes, 0..) |node, i| {
                const compressed = node.element orelse continue;
                const decompressed_children = try decompressModelChildren(allocator, node.children.items);
                const len = compressed.elements.len;
                if (len == 1) {
                    out[i] = .{
                        .element = compressed.elements[0],
                        .children = decompressed_children,
                        .collapsible = node.collapsible,
                        .collapsed = node.collapsed,
                        .incompressible = compressed.incompressible,
                    };
                } else {
                    const chain = try allocator.alloc(Element, len - 1);
                    var idx: usize = len - 1;
                    while (idx > 0) {
                        idx -= 1;
                        chain[idx] = .{
                            .element = compressed.elements[idx + 1],
                            .children = if (idx + 1 == len - 1) decompressed_children else chain[idx + 1 .. idx + 2],
                            .collapsible = node.collapsible,
                            .collapsed = node.collapsed,
                            .incompressible = false,
                        };
                    }
                    out[i] = .{
                        .element = compressed.elements[0],
                        .children = chain[0..1],
                        .collapsible = node.collapsible,
                        .collapsed = node.collapsed,
                        .incompressible = compressed.incompressible,
                    };
                }
            }
            return out;
        }

        pub fn filterNode(context: *anyopaque, node: ?CompressedNode, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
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

        /// Installs a filter on the compressed model. Caller must keep `self`
        /// at a stable address while a non-null filter is active.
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

        /// Port of `CompressedObjectTreeModel.has`: returns false for `null`.
        pub fn has(self: *const Self, element: ?T) bool {
            const value = element orelse return false;
            return self.nodes.contains(value);
        }

        pub fn getNode(self: *Self, element: ?T) !*Model.Node {
            if (element == null) return self.model.model.root;
            return self.nodes.get(element.?) orelse error.TreeNotFound;
        }

        /// Alias matching upstream `getCompressedTreeNode`.
        pub fn getCompressedTreeNode(self: *Self, element: ?T) !*Model.Node {
            return self.getNode(element);
        }

        pub fn getCompressedNode(self: *Self, element: ?T) !?CompressedNode {
            if (element == null) return null;
            const node = self.nodes.get(element.?) orelse return error.TreeNotFound;
            return node.element;
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            const node = try self.getNode(element);
            return self.model.getListIndexNode(node);
        }

        pub fn getListIndexNode(self: *const Self, node: *const Model.Node) ?usize {
            return self.model.getListIndexNode(node);
        }

        pub fn getListRenderCount(self: *Self, element: ?T) !usize {
            const node = try self.getNode(element);
            return node.render_node_count;
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            const node = self.getNode(element) catch return false;
            return node.collapsed;
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            const node = try self.getNode(element);
            return self.model.model.setCollapsedNode(node, collapsed, recursive);
        }

        pub fn setCollapsedNode(self: *Self, node: *Model.Node, collapsed: ?bool, recursive: bool) !bool {
            return self.model.model.setCollapsedNode(node, collapsed, recursive);
        }

        /// Model-agnostic collapse entry point used by `AbstractTreeForModel`.
        /// The element here is the compressed node's element, not a raw `T`.
        pub fn setCollapsedElement(self: *Self, element: ?CompressedNode, collapsed: ?bool, recursive: bool) !bool {
            return self.model.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            const node = self.getNode(element) catch return false;
            return node.collapsible;
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: ?bool) !bool {
            const node = try self.getNode(element);
            return self.model.model.setCollapsibleNode(node, collapsible);
        }

        pub fn expandTo(self: *Self, element: ?T) !void {
            const node = try self.getNode(element);
            try self.model.model.expandToNode(node);
        }

        pub fn rerender(self: *Self, element: ?T) !void {
            const node = try self.getNode(element);
            try self.model.model.rerender(node);
        }

        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            const sorter = self.sorter orelse return;
            const node = try self.getNode(element);
            sortCompressedChildren(node, sorter, recursive);
            try self.model.model.notifyChildrenReordered(node, recursive);
        }

        fn sortCompressedChildren(parent: *Model.Node, sorter: tree.TreeSorter(T), recursive: bool) void {
            const SortCtx = struct {
                s: tree.TreeSorter(T),
                fn lessThan(ctx: @This(), a: *Model.Node, b: *Model.Node) bool {
                    const ac = a.element orelse return false;
                    const bc = b.element orelse return false;
                    if (ac.elements.len == 0 or bc.elements.len == 0) return false;
                    return ctx.s.compare(ctx.s.context, ac.elements[0], bc.elements[0]) < 0;
                }
            };
            if (parent.children.items.len > 1) {
                std.mem.sort(*Model.Node, parent.children.items, SortCtx{ .s = sorter }, SortCtx.lessThan);
            }
            if (recursive) {
                for (parent.children.items) |child| sortCompressedChildren(child, sorter, true);
            }
        }

        pub fn collectRendered(self: *const Self, allocator: std.mem.Allocator, out: *std.ArrayList(*Model.Node)) !void {
            try self.model.collectRendered(allocator, out);
        }

        pub fn isCompressionEnabled(self: *const Self) bool {
            return self.enabled;
        }

        /// Port of `CompressedObjectTreeModel.setCompressionEnabled`:
        /// decompresses current root children and recompresses with smart
        /// diffing so unchanged leaves/single-element nodes are reused in place.
        pub fn setCompressionEnabled(self: *Self, enabled: bool) !void {
            if (self.enabled == enabled) return;
            self.enabled = enabled;
            if (self.model.model.root.children.items.len == 0) return;

            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const decompressed = try decompressModelChildren(arena.allocator(), self.model.model.root.children.items);
            try self.setChildrenFrom(null, decompressed, DirectElementReader{}, .{
                .diff_depth = std.math.maxInt(usize),
                .use_smart_adapter = self.filter == null,
            });
        }
    };
}
