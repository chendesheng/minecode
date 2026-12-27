// Port of the portable state machine of
// `src/vs/base/browser/ui/tree/asyncDataTree.ts`.
//
// Terminal adaptation: upstream's `Iterable<T> | Promise<Iterable<T>>` data
// source contract is represented by `Children(T)`: a synchronous borrowed slice
// or an event-completed request (with legacy `Pending(T)` polling retained for
// existing worker adapters). `AsyncDataTree` wraps `ObjectTree(*AsyncNode(T))`
// and `CompressibleAsyncDataTree` wraps `CompressibleObjectTree(*AsyncNode(T))`,
// matching upstream's class hierarchy without paying compression overhead on
// non-compressible trees.
//
// Lazy loading and batching follow upstream:
// - a node starts `stale` and is loaded when expanded, revealed or refreshed;
// - a collapsed node that is refreshed forgets its children and becomes stale
//   again instead of calling the data source;
// - recursive refreshes (`refreshAndRenderNode`) resolve the entire expanded
//   subtree in memory before calling `renderNode` ONCE at the root of the
//   refresh, avoiding O(K * V) cascading re-renders;
// - `renderNode` splices directly via a comptime adapter into the backing
//   `ObjectTreeModel` / `CompressedObjectTreeModel` with zero intermediate
//   arena element trees;
// - errors keep `node.stale = true` so subsequent expand retries.

const std = @import("std");
const ui = @import("ui");
const event_mod = @import("../../../common/event.zig");
const list = @import("../list/list.zig");
const compressed_model = @import("./compressedObjectTreeModel.zig");
const object_tree = @import("./objectTree.zig");
const abstract_tree = @import("./abstractTree.zig");
const tree = @import("./tree.zig");
pub const IDisposable = @import("../../../common/lifecycle.zig").IDisposable;

/// Element passed to `IAsyncDataSource.getChildren`: the tree input for the
/// root, or a plain element for a node.
pub fn DataElement(comptime TInput: type, comptime T: type) type {
    return union(enum) {
        input: TInput,
        item: T,
    };
}

/// One asynchronous `getChildren` request. `poll` returns null while the
/// request is still running. Returned `owned` slices are freed by the tree
/// after it has copied the element pointers; `items` slices stay owned by the
/// data source (the synchronous fast path).
pub fn Pending(comptime T: type) type {
    return struct {
        context: *anyopaque,
        poll: *const fn (context: *anyopaque) ?Result(T),
        cancel: *const fn (context: *anyopaque) void,
    };
}

/// Event-driven equivalent of a Promise. `start` delivers at most one
/// completion on the owning dispatcher, after returning its cancellation
/// handle. `dispose` detaches the callback before the node is destroyed.
pub fn EventPending(comptime T: type) type {
    return struct {
        context: *anyopaque,
        start: *const fn (*anyopaque, Completion(T)) anyerror!IDisposable,
    };
}

pub fn Completion(comptime T: type) type {
    return struct {
        context: *anyopaque,
        complete: *const fn (*anyopaque, Result(T)) void,
    };
}

pub fn Result(comptime T: type) type {
    return union(enum) {
        items: []const T,
        owned: []T,
        err: anyerror,
    };
}

pub fn Children(comptime T: type) type {
    return union(enum) {
        items: []const T,
        pending: Pending(T),
        event_pending: EventPending(T),
    };
}

pub fn IAsyncDataSource(comptime TInput: type, comptime T: type) type {
    return struct {
        context: *anyopaque,
        has_children: *const fn (context: *anyopaque, element: T) bool,
        get_children: *const fn (
            context: *anyopaque,
            element: DataElement(TInput, T),
        ) Children(T),
        get_parent: ?*const fn (context: *anyopaque, element: T) ?T = null,
    };
}

pub fn CompressionDelegate(comptime T: type) type {
    return struct {
        context: *anyopaque,
        is_incompressible: *const fn (context: *anyopaque, element: T) bool,
    };
}

pub fn CollapseByDefault(comptime T: type) type {
    return struct {
        context: *anyopaque,
        callback: *const fn (context: *anyopaque, element: T) bool,
    };
}

/// Terminal tree options. Compression is a property of the concrete tree type
/// (`AsyncDataTree` versus `CompressibleAsyncDataTree`).
pub const Options = struct {
    compression_enabled: bool = true,
    auto_expand_single_children: bool = false,
    auto_expand_compressed_children: bool = false,
    indent: usize = 2,
    render_indent_guides: abstract_tree.RenderIndentGuides = .on_hover,
    enable_sticky_scroll: bool = false,
    sticky_scroll_max_item_count: usize = 7,
    sticky_scroll_max_node_height: ?f64 = null,
    sticky_scroll_node_source_range_provider: ?abstract_tree.StickyScrollNodeSourceRangeProvider = null,
    expand_only_on_twistie_click: bool = false,
    disable_expand_on_spacebar: bool = false,
};

fn AsyncNode(comptime T: type) type {
    return struct {
        const Self = @This();

        element: ?T = null,
        parent: ?*Self = null,
        depth: usize = 0,
        children: std.ArrayList(*Self) = .empty,
        has_children: bool = false,
        stale: bool = true,
        pending: bool = false,
        /// O(1) index into `AsyncTree.pending` when `pending == true`.
        pending_index: ?usize = null,
        request: ?Pending(T) = null,
        event_request: ?IDisposable = null,
        event_owner: ?*anyopaque = null,
        refresh_recursive: bool = false,
        slow: bool = false,
        default_collapsed: bool = true,
        initialized: bool = false,
        force_expanded: bool = false,
        collapsed: bool = true,
        loaded: bool = false,
    };
}

pub fn AsyncDataTree(comptime TInput: type, comptime T: type) type {
    return AsyncTree(TInput, T, false);
}

pub fn CompressibleAsyncDataTree(comptime TInput: type, comptime T: type) type {
    return AsyncTree(TInput, T, true);
}

pub const NavigatorFor = abstract_tree.TreeNavigatorFor;

fn AsyncTree(comptime TInput: type, comptime T: type, comptime compressible: bool) type {
    const NodeType = AsyncNode(T);
    const BackingTree = if (compressible)
        object_tree.CompressibleObjectTree(*NodeType)
    else
        object_tree.ObjectTree(*NodeType);
    const CompressedNode = compressed_model.CompressedTreeNode(*NodeType);
    const Element = DataElement(TInput, T);
    const DataSource = IAsyncDataSource(TInput, T);

    return struct {
        const Self = @This();

        pub const Input = TInput;
        pub const ElementType = T;
        pub const Node = NodeType;
        pub const Tree = BackingTree;
        pub const is_compressible = compressible;

        const children_bucket_count = 11;
        const max_pooled_children = 256;

        allocator: std.mem.Allocator,
        user: []const u8,
        data_source: DataSource,
        tree: *BackingTree,
        options: Options,
        compression_delegate: ?CompressionDelegate(T) = null,
        collapse_by_default: ?CollapseByDefault(T) = null,
        identity_provider: ?tree.IdentityProvider(T) = null,
        sorter: ?tree.TreeSorter(T) = null,
        filter: ?tree.TreeFilter(T) = null,
        activation_context: ?*anyopaque = null,
        on_activate: ?*const fn (context: ?*anyopaque, element: T) void = null,
        nodes: std.AutoHashMap(T, *NodeType),
        root: *NodeType,
        input: ?TInput = null,
        pending: std.ArrayList(*NodeType),
        on_change: ?struct { context: *anyopaque, callback: *const fn (*anyopaque) void } = null,
        on_did_change_collapse_state: event_mod.Emitter(*NodeType),
        node_pool: std.heap.MemoryPool(NodeType) = .empty,
        children_pool: [children_bucket_count]std.ArrayList([]*NodeType) = @splat(.empty),
        selection_elements_buf: std.ArrayList(T) = .empty,
        /// Active view state applied during `setInputWithViewState`.
        active_view_state: ?*const abstract_tree.AbstractTreeViewState = null,

        const CollapseResolution = struct {
            collapsible: bool,
            collapsed: ?bool,
        };

        /// Direct adapter for non-compressible `AsyncDataTree` -> `ObjectTreeModel`.
        const AsyncObjectAdapter = struct {
            owner: *Self,

            pub fn getElement(_: AsyncObjectAdapter, item: *NodeType) ?*NodeType {
                return item;
            }

            pub fn getChildren(_: AsyncObjectAdapter, item: *NodeType) []const *NodeType {
                if (!item.stale and item.has_children) return item.children.items;
                return &.{};
            }

            pub fn resolveCollapse(self: AsyncObjectAdapter, item: *NodeType, child_count: usize) CollapseResolution {
                const collapsed: ?bool = self.owner.resolveAsyncNodeCollapsed(item);
                const old: ?*BackingTree.Node = if (collapsed == null)
                    (self.owner.tree.model.getNode(item) catch null)
                else
                    null;
                const final_collapsed: ?bool = collapsed orelse if (old) |n| n.collapsed else null;
                return .{
                    .collapsible = item.has_children or child_count > 0,
                    .collapsed = final_collapsed,
                };
            }
        };

        /// Direct reader for `CompressibleAsyncDataTree` -> `CompressedObjectTreeModel.setChildrenFrom`.
        const AsyncCompressedReader = struct {
            owner: *Self,

            pub fn getElement(_: AsyncCompressedReader, item: *NodeType) *NodeType {
                return item;
            }

            pub fn getChildren(_: AsyncCompressedReader, item: *NodeType) []const *NodeType {
                if (!item.stale and item.has_children) return item.children.items;
                return &.{};
            }

            pub fn isIncompressible(self: AsyncCompressedReader, item: *NodeType) bool {
                return item.element != null and self.owner.isIncompressible(item.element.?);
            }

            pub fn getCollapsible(_: AsyncCompressedReader, item: *NodeType) ?bool {
                return item.has_children;
            }

            pub fn getCollapsed(self: AsyncCompressedReader, item: *NodeType) ?bool {
                return self.owner.resolveAsyncNodeCollapsed(item);
            }
        };

        fn resolveAsyncNodeCollapsed(self: *Self, node: *NodeType) ?bool {
            if (node.stale) {
                node.initialized = true;
                return true;
            }
            if (node.force_expanded) {
                node.force_expanded = false;
                node.initialized = true;
                return false;
            }
            if (!node.initialized) {
                node.initialized = true;
                if (self.active_view_state) |state| {
                    if (self.identity_provider) |id_prov| {
                        if (node.element) |el| {
                            if (state.expanded.get(id_prov.get_id(id_prov.context, el))) |expanded| {
                                return !expanded;
                            }
                        }
                    }
                }
                return node.default_collapsed;
            }
            return null;
        }

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            data_source: DataSource,
            options: Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            var node_pool: std.heap.MemoryPool(NodeType) = .empty;
            errdefer node_pool.deinit(allocator);
            const root = try node_pool.create(allocator);
            root.* = .{
                .has_children = true,
                .stale = false,
                .collapsed = false,
                .loaded = true,
            };

            const view_opts = abstract_tree.Options{
                .indent = options.indent,
                .render_indent_guides = options.render_indent_guides,
                .enable_sticky_scroll = options.enable_sticky_scroll,
                .sticky_scroll_max_item_count = options.sticky_scroll_max_item_count,
                .sticky_scroll_max_node_height = options.sticky_scroll_max_node_height,
                .sticky_scroll_node_source_range_provider = options.sticky_scroll_node_source_range_provider,
                .expand_only_on_twistie_click = options.expand_only_on_twistie_click,
                .disable_expand_on_spacebar = options.disable_expand_on_spacebar,
            };

            const view = if (comptime compressible)
                try BackingTree.init(allocator, user, options.compression_enabled, view_opts)
            else
                try BackingTree.init(allocator, user, false, BackingTree.Options.fromViewOptions(view_opts));
            errdefer view.deinit();

            self.* = .{
                .allocator = allocator,
                .user = user,
                .data_source = data_source,
                .tree = view,
                .options = options,
                .nodes = std.AutoHashMap(T, *NodeType).init(allocator),
                .root = root,
                .pending = .empty,
                .on_did_change_collapse_state = event_mod.Emitter(*NodeType).init(allocator),
                .node_pool = node_pool,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.cancelAllRefreshPromises(true);
            self.on_did_change_collapse_state.deinit();
            self.selection_elements_buf.deinit(self.allocator);
            self.freeLiveChildren(self.root);
            for (&self.children_pool) |*bucket| {
                for (bucket.items) |buf| self.allocator.free(buf);
                bucket.deinit(self.allocator);
            }
            self.nodes.deinit();
            self.pending.deinit(self.allocator);
            self.tree.deinit();
            self.node_pool.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        fn freeLiveChildren(self: *Self, node: *NodeType) void {
            for (node.children.items) |child| self.freeLiveChildren(child);
            node.children.deinit(self.allocator);
        }

        fn bucketForCapacity(cap: usize) ?usize {
            if (cap == 0 or cap > 1024 or !std.math.isPowerOfTwo(cap)) return null;
            return std.math.log2_int(usize, cap);
        }

        fn bucketIndexForRequest(count_needed: usize) ?usize {
            if (count_needed == 0 or count_needed > 1024) return null;
            const pow2 = std.math.ceilPowerOfTwo(usize, count_needed) catch return null;
            return std.math.log2_int(usize, pow2);
        }

        fn allocChildren(self: *Self, count_needed: usize) !std.ArrayList(*NodeType) {
            if (count_needed == 0) return .empty;
            if (bucketIndexForRequest(count_needed)) |b| {
                if (self.children_pool[b].pop()) |buf| {
                    return .initBuffer(buf);
                }
                const cap: usize = @as(usize, 1) << @intCast(b);
                return .initBuffer(try self.allocator.alloc(*NodeType, cap));
            }
            return .initBuffer(try self.allocator.alloc(*NodeType, count_needed));
        }

        fn recycleChildren(self: *Self, children: *std.ArrayList(*NodeType)) void {
            if (children.capacity == 0) return;
            const buf = children.allocatedSlice();
            children.* = .empty;
            if (bucketForCapacity(buf.len)) |b| {
                if (self.children_pool[b].items.len < max_pooled_children) {
                    self.children_pool[b].append(self.allocator, buf) catch {
                        self.allocator.free(buf);
                    };
                    return;
                }
            }
            self.allocator.free(buf);
        }

        pub fn setCompressionDelegate(self: *Self, delegate: ?CompressionDelegate(T)) void {
            self.compression_delegate = delegate;
        }

        pub fn setCollapseByDefault(self: *Self, callback: ?CollapseByDefault(T)) void {
            self.collapse_by_default = callback;
        }

        pub fn setIdentityProvider(self: *Self, provider: ?tree.IdentityProvider(T)) void {
            self.identity_provider = provider;
        }

        pub fn setSorter(self: *Self, sorter: ?tree.TreeSorter(T)) void {
            self.sorter = sorter;
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            self.filter = filter;
            if (filter == null) {
                try self.tree.setFilter(null);
            } else {
                try self.tree.setFilter(.{
                    .context = @ptrCast(self),
                    .filter = filterNode,
                });
            }
        }

        pub fn refilter(self: *Self) !void {
            try self.tree.refilter();
        }

        pub fn rerender(self: *Self, element: ?T) void {
            if (element) |el| {
                const node = self.nodes.get(el) orelse return;
                self.tree.rerender(node);
            } else {
                self.tree.rerender(null);
            }
        }

        pub fn updateOptions(self: *Self, update: abstract_tree.OptionsUpdate) void {
            if (update.indent) |v| self.options.indent = v;
            if (update.render_indent_guides) |v| self.options.render_indent_guides = v;
            if (update.enable_sticky_scroll) |v| self.options.enable_sticky_scroll = v;
            if (update.sticky_scroll_max_item_count) |v| self.options.sticky_scroll_max_item_count = v;
            if (update.sticky_scroll_max_node_height) |v| self.options.sticky_scroll_max_node_height = v;
            if (update.expand_only_on_twistie_click) |v| self.options.expand_only_on_twistie_click = v;
            if (update.disable_expand_on_spacebar) |v| self.options.disable_expand_on_spacebar = v;
            self.tree.updateOptions(update);
        }

        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            const sorter = self.sorter orelse return;
            const node = if (element) |el|
                self.nodes.get(el) orelse return error.TreeNotFound
            else
                self.root;
            sortAsyncChildren(node, sorter, recursive);
            try self.renderNode(node);
        }

        fn sortAsyncChildren(parent: *NodeType, sorter: tree.TreeSorter(T), recursive: bool) void {
            const SortCtx = struct {
                s: tree.TreeSorter(T),
                fn lessThan(ctx: @This(), a: *NodeType, b: *NodeType) bool {
                    const ae = a.element orelse return false;
                    const be = b.element orelse return false;
                    return ctx.s.compare(ctx.s.context, ae, be) < 0;
                }
            };
            if (parent.children.items.len > 1) {
                std.mem.sort(*NodeType, parent.children.items, SortCtx{ .s = sorter }, SortCtx.lessThan);
            }
            if (recursive) {
                for (parent.children.items) |child| sortAsyncChildren(child, sorter, true);
            }
        }

        pub fn getInput(self: *const Self) ?TInput {
            return self.input;
        }

        /// Port of `AsyncDataTree.getViewState`.
        pub fn getViewState(self: *Self) !abstract_tree.AbstractTreeViewState {
            const id_prov = self.identity_provider orelse return error.TreeViewStateRequiresIdentityProvider;
            var state = abstract_tree.AbstractTreeViewState.init(self.allocator);
            errdefer state.deinit();
            const a = state.arena.allocator();
            state.scroll_top = self.scrollTop();
            if (self.selectionElement()) |sel| {
                state.selection = try a.dupe(u8, id_prov.get_id(id_prov.context, sel));
            }
            for (self.getSelection()) |sel| {
                try state.selections.append(a, try a.dupe(u8, id_prov.get_id(id_prov.context, sel)));
            }
            var stack: std.ArrayList(*NodeType) = .empty;
            defer stack.deinit(self.allocator);
            try stack.appendSlice(self.allocator, self.root.children.items);
            while (stack.pop()) |node| {
                if (node.element) |el| {
                    if (node.has_children) {
                        const expanded = !self.nodeCollapsed(node);
                        try state.expanded.put(a, try a.dupe(u8, id_prov.get_id(id_prov.context, el)), expanded);
                    }
                }
                if (node.children.items.len > 0) {
                    try stack.appendSlice(self.allocator, node.children.items);
                }
            }
            return state;
        }

        /// Starts loading `input`. Returns true when a request is still pending
        /// after the call.
        pub fn setInput(self: *Self, input: ?TInput) !bool {
            return self.setInputWithViewState(input, null);
        }

        /// Port of `AsyncDataTree.setInput(input, viewState)`.
        pub fn setInputWithViewState(
            self: *Self,
            input: ?TInput,
            view_state: ?*const abstract_tree.AbstractTreeViewState,
        ) !bool {
            if (view_state != null and self.identity_provider == null) {
                return error.TreeViewStateRequiresIdentityProvider;
            }
            self.cancelAllRefreshPromises(true);
            self.destroyChildren(self.root);
            self.input = input;
            self.root.stale = true;
            self.root.loaded = false;
            self.root.has_children = true;
            if (input == null) {
                try self.tree.setChildren(null, &.{});
                return false;
            }
            self.active_view_state = view_state;
            defer self.active_view_state = null;

            try self.refreshAndRenderNode(self.root, true);
            if (view_state) |state| {
                if (self.identity_provider) |id_prov| {
                    if (state.selection) |sel_id| {
                        var it = self.nodes.valueIterator();
                        while (it.next()) |node_ptr| {
                            if (node_ptr.*.element) |el| {
                                if (std.mem.eql(u8, sel_id, id_prov.get_id(id_prov.context, el))) {
                                    self.tree.setSelectionElementNoReveal(node_ptr.*);
                                    break;
                                }
                            }
                        }
                    }
                    self.tree.view.widget.view.setScrollTop(state.scroll_top);
                }
            }
            return self.hasPending();
        }

        pub fn hasPending(self: *const Self) bool {
            return self.pending.items.len > 0;
        }

        pub fn pendingCount(self: *const Self) usize {
            return self.pending.items.len;
        }

        fn addPending(self: *Self, node: *NodeType) !void {
            if (node.pending_index != null) return;
            try self.pending.append(self.allocator, node);
            node.pending_index = self.pending.items.len - 1;
            node.pending = true;
        }

        fn removePending(self: *Self, node: *NodeType) void {
            const idx = node.pending_index orelse return;
            node.pending_index = null;
            node.pending = false;
            if (idx >= self.pending.items.len or self.pending.items[idx] != node) return;
            _ = self.pending.swapRemove(idx);
            if (idx < self.pending.items.len) {
                self.pending.items[idx].pending_index = idx;
            }
        }

        /// Drains completed requests and applies their children. Returns true
        /// when at least one node produced a render update.
        pub fn poll(self: *Self) bool {
            var changed = false;
            var index: usize = 0;
            while (index < self.pending.items.len) {
                const node = self.pending.items[index];
                const request = node.request orelse {
                    if (node.event_request != null) {
                        index += 1;
                        continue;
                    }
                    self.removePending(node);
                    continue;
                };
                if (request.poll(request.context)) |result| {
                    node.request = null;
                    self.removePending(node);
                    self.applyResult(node, result, node.refresh_recursive);
                    changed = true;
                } else {
                    index += 1;
                }
            }
            return changed;
        }

        fn applyResult(self: *Self, node: *NodeType, result: Result(T), recursive: bool) void {
            switch (result) {
                .items => |items| {
                    self.setNodeChildren(node, items, recursive) catch |err| {
                        std.log.warn("Async tree child update failed: {s}", .{@errorName(err)});
                        return;
                    };
                    self.renderNode(node) catch |err| {
                        std.log.warn("Async tree render failed: {s}", .{@errorName(err)});
                    };
                },
                .owned => |items| {
                    defer self.allocator.free(items);
                    self.setNodeChildren(node, items, recursive) catch |err| {
                        std.log.warn("Async tree child update failed: {s}", .{@errorName(err)});
                        return;
                    };
                    self.renderNode(node) catch |err| {
                        std.log.warn("Async tree render failed: {s}", .{@errorName(err)});
                    };
                },
                .err => {
                    // Upstream keeps `node.stale = true` on error so a later
                    // expand retries loading instead of staying stuck empty.
                    node.pending = false;
                    if (node != self.root) {
                        _ = self.tree.setCollapsed(node, true, false) catch false;
                        node.collapsed = true;
                    }
                    self.setNodeChildren(node, &.{}, false) catch {};
                    node.stale = true;
                    node.loaded = false;
                    self.renderNode(node) catch {};
                },
            }
        }

        pub fn hasNode(self: *const Self, element: T) bool {
            return self.nodes.contains(element);
        }

        pub fn getNode(self: *Self, element: T) !*NodeType {
            return self.nodes.get(element) orelse error.TreeNotFound;
        }

        pub fn inputNode(self: *const Self) *NodeType {
            return self.root;
        }

        pub fn count(self: *const Self) usize {
            return self.tree.count();
        }

        pub fn scrollTop(self: *const Self) f64 {
            return self.tree.view.widget.view.scroll_top;
        }

        pub fn indexAt(self: *const Self, position: f64) i64 {
            return self.tree.view.widget.view.range_map.indexAt(position);
        }

        pub fn renderedItem(self: *const Self, index: usize) ?T {
            const node = self.renderedNode(index) orelse return null;
            return node.element;
        }

        pub fn renderedNode(self: *const Self, index: usize) ?*NodeType {
            const model_node = self.tree.renderedNode(index) orelse return null;
            if (comptime compressible) {
                const compressed_node = model_node.element orelse return null;
                return compressedLast(&compressed_node);
            } else {
                return model_node.element;
            }
        }

        pub const RenderedRow = struct {
            depth: usize,
            collapsed: bool,
            elements: []const *NodeType,
        };

        /// Rendered row projection for a DOM renderer: the depth/collapse
        /// state belongs to the tree node, while `elements` carries the
        /// compressed path (or a 1-element slice for non-compressible trees).
        pub fn renderedRow(self: *const Self, index: usize) ?RenderedRow {
            const model_node = self.tree.renderedNode(index) orelse return null;
            if (comptime compressible) {
                const compressed_node = model_node.element orelse return null;
                return .{
                    .depth = model_node.depth,
                    .collapsed = model_node.collapsed,
                    .elements = compressed_node.elements,
                };
            } else {
                if (model_node.element == null) return null;
                return .{
                    .depth = model_node.depth,
                    .collapsed = model_node.collapsed,
                    .elements = @as(*const [1]*NodeType, &model_node.element.?)[0..1],
                };
            }
        }

        pub fn stickyRenderedRow(self: *const Self, index: usize) ?RenderedRow {
            const sticky = self.stickyScrollNodes();
            if (index >= sticky.len) return null;
            const model_node = sticky[index].node;
            if (comptime compressible) {
                const compressed_node = model_node.element orelse return null;
                return .{
                    .depth = model_node.depth,
                    .collapsed = model_node.collapsed,
                    .elements = compressed_node.elements,
                };
            } else {
                if (model_node.element == null) return null;
                return .{
                    .depth = model_node.depth,
                    .collapsed = model_node.collapsed,
                    .elements = @as(*const [1]*NodeType, &model_node.element.?)[0..1],
                };
            }
        }

        pub fn selectionElement(self: *Self) ?T {
            const node = self.selectionNode() orelse return null;
            return node.element;
        }

        pub fn selectionNode(self: *Self) ?*NodeType {
            const model_node = self.tree.selectionNode() orelse return null;
            if (comptime compressible) {
                const compressed_node = model_node.element orelse return null;
                return compressedLast(&compressed_node);
            } else {
                return model_node.element;
            }
        }

        /// `AbstractTree.focusedNode` projected through the compressible
        /// element mapper, mirroring `selectionNode`.
        pub fn focusedNode(self: *Self) ?*NodeType {
            const model_node = self.tree.focusedNode() orelse return null;
            if (comptime compressible) {
                const compressed_node = model_node.element orelse return null;
                return compressedLast(&compressed_node);
            } else {
                return model_node.element;
            }
        }

        pub fn focusedElement(self: *Self) ?T {
            const node = self.focusedNode() orelse return null;
            return node.element;
        }

        pub fn getSelection(self: *Self) []const T {
            self.selection_elements_buf.clearRetainingCapacity();
            for (self.tree.getSelection()) |node| {
                if (node.element) |el| {
                    self.selection_elements_buf.append(self.allocator, el) catch break;
                }
            }
            return self.selection_elements_buf.items;
        }

        pub fn setSelection(self: *Self, elements: []const T) void {
            var stack_nodes: [32]*NodeType = undefined;
            var stack_len: usize = 0;
            var heap_nodes: std.ArrayList(*NodeType) = .empty;
            defer heap_nodes.deinit(self.allocator);
            for (elements) |el| {
                const node = self.nodes.get(el) orelse continue;
                if (heap_nodes.items.len == 0 and stack_len < stack_nodes.len) {
                    stack_nodes[stack_len] = node;
                    stack_len += 1;
                } else {
                    if (heap_nodes.items.len == 0) {
                        heap_nodes.appendSlice(self.allocator, stack_nodes[0..stack_len]) catch break;
                    }
                    heap_nodes.append(self.allocator, node) catch break;
                }
            }
            const slice = if (heap_nodes.items.len > 0) heap_nodes.items else stack_nodes[0..stack_len];
            self.tree.setSelection(slice);
        }

        pub fn selectionDepth(self: *Self) ?usize {
            const model_node = self.tree.selectionNode() orelse return null;
            return model_node.depth;
        }

        pub fn setSelectionElement(self: *Self, element: ?T) void {
            if (element) |value| {
                if (self.nodes.get(value)) |node| {
                    self.tree.setSelectionElement(node);
                } else {
                    self.tree.setSelectionElement(null);
                }
            } else {
                self.tree.setSelectionElement(null);
            }
        }

        /// `ListWidget.onContextMenu` moves the focus trait without changing
        /// the selection. Resolve the async node back to its backing model
        /// node so focus and rendered selection stay independent.
        pub fn setFocusElement(self: *Self, element: ?T) void {
            var model_node: ?*BackingTree.Node = null;
            if (element) |value| {
                if (self.nodes.get(value)) |node| {
                    model_node = self.tree.model.getNode(node) catch null;
                }
            }
            self.tree.setFocusNode(model_node);
        }

        /// Reveal a loaded element without changing its selection in O(depth).
        pub fn revealElement(self: *Self, element: T) void {
            const node = self.nodes.get(element) orelse return;
            const index = (self.tree.getListIndex(node) catch null) orelse return;
            self.tree.view.widget.view.revealAt(index, 0);
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            self.tree.setFocus(focus);
        }

        pub fn focused(self: *const Self) bool {
            return self.tree.view.focused();
        }

        pub fn setDomRenderer(self: *Self, renderer: ?list.DomRenderer) void {
            self.tree.setDomRenderer(renderer);
        }

        pub fn renderDom(
            self: *Self,
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            try self.tree.renderDom(doc, parent, rect, background);
        }

        pub fn isCollapsible(self: *Self, element: T) bool {
            const node = self.nodes.get(element) orelse return false;
            return node.has_children;
        }

        pub fn isCollapsed(self: *Self, element: T) bool {
            const node = self.nodes.get(element) orelse return false;
            if (self.tree.has(node)) return self.tree.isCollapsed(node);
            return node.collapsed;
        }

        pub fn collapse(self: *Self, element: T, recursive: bool) bool {
            const node = self.nodes.get(element) orelse return false;
            if (!node.has_children) return false;
            const changed = self.tree.setCollapsed(node, true, recursive) catch false;
            node.collapsed = true;
            if (recursive) self.markCollapsed(node.children.items);
            if (changed) self.on_did_change_collapse_state.fire(node) catch {};
            return changed;
        }

        /// Expands `element` and starts loading its children when they are
        /// stale. Returns true when the node transitioned from collapsed to
        /// expanded (matching upstream `AsyncDataTree.expand`).
        pub fn expand(self: *Self, element: T, recursive: bool) bool {
            const node = self.nodes.get(element) orelse return false;
            if (!node.has_children) return false;
            const was_collapsed = self.isCollapsed(element);
            var changed = false;
            if (was_collapsed) {
                changed = self.tree.setCollapsed(node, false, recursive) catch false;
                node.collapsed = false;
            }
            if (node.stale) {
                self.refreshAndRenderNode(node, recursive) catch {};
            } else if (recursive) {
                for (node.children.items) |child| {
                    if (child.element) |child_el| _ = self.expand(child_el, true);
                }
            }
            if (changed) self.on_did_change_collapse_state.fire(node) catch {};
            return changed;
        }

        pub fn expandElement(self: *Self, element: T) bool {
            return self.expand(element, false);
        }

        pub fn toggleCollapsed(self: *Self, element: T, recursive: bool) bool {
            if (self.isCollapsed(element)) return self.expand(element, recursive);
            return self.collapse(element, recursive);
        }

        /// Port of `AsyncDataTree.expandTo`: expands all ancestors of `element`
        /// (without expanding `element` itself).
        pub fn expandTo(self: *Self, element: T) void {
            var stack_buf: [64]*NodeType = undefined;
            var stack_len: usize = 0;
            var heap_chain: std.ArrayList(*NodeType) = .empty;
            defer heap_chain.deinit(self.allocator);

            const target = self.nodes.get(element) orelse return;
            var current = target.parent;
            while (current) |ancestor| : (current = ancestor.parent) {
                if (ancestor == self.root) break;
                if (heap_chain.items.len == 0 and stack_len < stack_buf.len) {
                    stack_buf[stack_len] = ancestor;
                    stack_len += 1;
                } else {
                    if (heap_chain.items.len == 0) {
                        heap_chain.appendSlice(self.allocator, stack_buf[0..stack_len]) catch return;
                    }
                    heap_chain.append(self.allocator, ancestor) catch return;
                }
            }
            const chain = if (heap_chain.items.len > 0) heap_chain.items else stack_buf[0..stack_len];
            var index = chain.len;
            while (index > 0) {
                index -= 1;
                const node = chain[index];
                if (node.element) |value| _ = self.expand(value, false);
            }
        }

        pub fn collapseAll(self: *Self) void {
            _ = self.tree.setCollapsed(null, true, true) catch false;
            self.markCollapsed(self.root.children.items);
        }

        pub fn expandAll(self: *Self) void {
            for (self.root.children.items) |child| {
                if (child.element) |value| _ = self.expand(value, true);
            }
        }

        pub fn updateChildren(self: *Self, element: ?T, recursive: bool, rerender_flag: bool) !bool {
            const node = if (element) |value|
                self.nodes.get(value) orelse return error.TreeNotFound
            else
                self.root;
            try self.refreshAndRenderNode(node, recursive);
            if (rerender_flag and !node.pending) {
                self.tree.rerender(if (node == self.root) null else node);
            }
            return self.hasPending();
        }

        /// Port of upstream `refreshAndRenderNode`: refreshes `node` (and any
        /// expanded descendants when `recursive` is true) first, then renders
        /// `node` ONCE at the top of the refresh.
        fn refreshAndRenderNode(self: *Self, node: *NodeType, recursive: bool) anyerror!void {
            const did_update = try self.refreshNode(node, recursive);
            if (did_update) {
                try self.renderNode(node);
            }
        }

        /// Returns `true` when `node`'s children were updated synchronously and
        /// need a render pass (returns `false` when an async request is pending
        /// and will render upon completion).
        fn refreshNode(self: *Self, node: *NodeType, recursive: bool) anyerror!bool {
            if (node != self.root and !node.force_expanded and self.nodeCollapsed(node)) {
                node.has_children = self.data_source.has_children(self.data_source.context, node.element.?);
                node.stale = true;
                node.loaded = false;
                try self.setNodeChildren(node, &.{}, recursive);
                node.stale = true;
                node.loaded = false;
                return true;
            }
            if (node.pending) return false;

            node.has_children = if (node == self.root)
                true
            else
                self.data_source.has_children(self.data_source.context, node.element.?);

            if (!node.has_children) {
                node.stale = false;
                node.loaded = true;
                try self.setNodeChildren(node, &.{}, recursive);
                return true;
            }

            const source_element: Element = if (node == self.root)
                .{ .input = self.input orelse return false }
            else
                .{ .item = node.element.? };
            const children = self.data_source.get_children(self.data_source.context, source_element);
            node.refresh_recursive = recursive;
            switch (children) {
                .items => |items| {
                    node.pending = false;
                    node.stale = false;
                    node.loaded = true;
                    try self.setNodeChildren(node, items, recursive);
                    return true;
                },
                .pending => |request| {
                    try self.addPending(node);
                    node.request = request;
                    return false;
                },
                .event_pending => |request| {
                    try self.addPending(node);
                    node.event_owner = self;
                    errdefer {
                        node.event_owner = null;
                        self.removePending(node);
                    }
                    const handle = try request.start(request.context, .{ .context = node, .complete = completeEvent });
                    // Guard synchronous re-entrant completion inside `start`.
                    if (node.pending and node.event_owner != null) {
                        node.event_request = handle;
                    } else {
                        handle.dispose();
                    }
                    return false;
                },
            }
        }

        fn completeEvent(context: *anyopaque, result: Result(T)) void {
            const node: *NodeType = @ptrCast(@alignCast(context));
            const self: *Self = @ptrCast(@alignCast(node.event_owner orelse return));
            node.event_request = null;
            node.event_owner = null;
            self.removePending(node);
            self.applyResult(node, result, node.refresh_recursive);
            if (self.on_change) |listener| listener.callback(listener.context);
        }

        fn appendRefresh(
            self: *Self,
            stack_buf: *[32]*NodeType,
            stack_len: *usize,
            heap: *std.ArrayList(*NodeType),
            child: *NodeType,
        ) !void {
            if (heap.items.len == 0 and stack_len.* < stack_buf.len) {
                stack_buf[stack_len.*] = child;
                stack_len.* += 1;
            } else {
                if (heap.items.len == 0) {
                    try heap.appendSlice(self.allocator, stack_buf[0..stack_len.*]);
                }
                try heap.append(self.allocator, child);
            }
        }

        fn setNodeChildren(self: *Self, node: *NodeType, raw_items: []const T, recursive: bool) anyerror!void {
            self.cancelNodePending(node);

            var sorted_stack: [64]T = undefined;
            var sorted_heap: ?[]T = null;
            defer if (sorted_heap) |buf| self.allocator.free(buf);
            const items: []const T = if (self.sorter != null and raw_items.len > 1) blk: {
                const buf: []T = if (raw_items.len <= sorted_stack.len)
                    sorted_stack[0..raw_items.len]
                else inner: {
                    const h = try self.allocator.alloc(T, raw_items.len);
                    sorted_heap = h;
                    break :inner h;
                };
                @memcpy(buf, raw_items);
                const SortCtx = struct {
                    s: tree.TreeSorter(T),
                    fn lessThan(ctx: @This(), a: T, b: T) bool {
                        return ctx.s.compare(ctx.s.context, a, b) < 0;
                    }
                };
                std.mem.sort(T, buf, SortCtx{ .s = self.sorter.? }, SortCtx.lessThan);
                break :blk buf;
            } else raw_items;

            var refresh_stack: [32]*NodeType = undefined;
            var refresh_stack_len: usize = 0;
            var refresh_heap: std.ArrayList(*NodeType) = .empty;
            defer refresh_heap.deinit(self.allocator);

            const same_in_place = blk: {
                if (node.children.items.len != items.len) break :blk false;
                for (node.children.items, items) |child, element| {
                    if (child.element != element) break :blk false;
                }
                break :blk true;
            };

            if (items.len == 0) {
                for (node.children.items) |child| self.destroyNodeTree(child);
                self.recycleChildren(&node.children);
            } else if (same_in_place) {
                for (node.children.items, items) |child, element| {
                    child.parent = node;
                    child.depth = node.depth + 1;
                    child.has_children = self.data_source.has_children(self.data_source.context, element);
                    if (recursive and self.nodeCollapsed(child)) {
                        self.destroyChildren(child);
                        child.stale = true;
                        child.loaded = false;
                    } else if (recursive and child.has_children and !child.stale) {
                        try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                    }
                }
            } else if (node.children.items.len == 0) {
                if (node.children.capacity < items.len) {
                    self.recycleChildren(&node.children);
                    node.children = try self.allocChildren(items.len);
                }
                try self.nodes.ensureUnusedCapacity(@intCast(items.len));
                for (items) |element| {
                    const child = try self.createAsyncNode(node, element);
                    if (child.has_children and !child.default_collapsed) {
                        child.force_expanded = true;
                        try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                    } else if (child.has_children) {
                        if (self.active_view_state) |state| {
                            if (self.identity_provider) |id_prov| {
                                if (state.expanded.get(id_prov.get_id(id_prov.context, element)) orelse false) {
                                    child.force_expanded = true;
                                    try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                                }
                            }
                        }
                    }
                    node.children.appendAssumeCapacity(child);
                    self.nodes.putAssumeCapacity(element, child);
                }
            } else if (self.identity_provider) |id_prov| {
                // Identity-based reconciliation (upstream `asyncDataTree.ts:1225-1295`):
                // preserves nodes and collapse states when new `T` instances share an ID.
                var candidates = std.StringHashMap(*NodeType).init(self.allocator);
                defer candidates.deinit();
                try candidates.ensureTotalCapacity(@intCast(node.children.items.len));
                for (node.children.items) |child| {
                    if (child.element) |value| {
                        candidates.putAssumeCapacity(id_prov.get_id(id_prov.context, value), child);
                    }
                }

                var next = try self.allocChildren(items.len);
                var next_owned = true;
                errdefer if (next_owned) self.recycleChildren(&next);
                try self.nodes.ensureUnusedCapacity(@intCast(items.len));

                for (items) |element| {
                    const id = id_prov.get_id(id_prov.context, element);
                    if (candidates.fetchRemove(id)) |found| {
                        const child = found.value;
                        if (child.element) |old_el| {
                            if (old_el != element) {
                                if (self.nodes.get(old_el) == child) _ = self.nodes.remove(old_el);
                                child.element = element;
                                self.nodes.putAssumeCapacity(element, child);
                            }
                        }
                        child.parent = node;
                        child.depth = node.depth + 1;
                        child.has_children = self.data_source.has_children(self.data_source.context, element);
                        if (recursive and self.nodeCollapsed(child)) {
                            self.destroyChildren(child);
                            child.stale = true;
                            child.loaded = false;
                        } else if (recursive and child.has_children and !child.stale) {
                            try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                        }
                        next.appendAssumeCapacity(child);
                    } else {
                        const child = try self.createAsyncNode(node, element);
                        if (child.has_children and !child.default_collapsed) {
                            child.force_expanded = true;
                            try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                        }
                        self.nodes.putAssumeCapacity(element, child);
                        next.appendAssumeCapacity(child);
                    }
                }

                var iterator = candidates.valueIterator();
                while (iterator.next()) |child| self.destroyNodeTree(child.*);

                self.recycleChildren(&node.children);
                node.children = next;
                next_owned = false;
            } else {
                var candidates = std.AutoHashMap(T, *NodeType).init(self.allocator);
                defer candidates.deinit();
                try candidates.ensureTotalCapacity(@intCast(node.children.items.len));
                for (node.children.items) |child| {
                    if (child.element) |value| candidates.putAssumeCapacity(value, child);
                }

                var next = try self.allocChildren(items.len);
                var next_owned = true;
                errdefer if (next_owned) self.recycleChildren(&next);
                try self.nodes.ensureUnusedCapacity(@intCast(items.len));

                for (items) |element| {
                    if (candidates.fetchRemove(element)) |found| {
                        const child = found.value;
                        child.parent = node;
                        child.depth = node.depth + 1;
                        child.has_children = self.data_source.has_children(self.data_source.context, element);
                        if (recursive and self.nodeCollapsed(child)) {
                            self.destroyChildren(child);
                            child.stale = true;
                            child.loaded = false;
                        } else if (recursive and child.has_children and !child.stale) {
                            try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                        }
                        next.appendAssumeCapacity(child);
                    } else {
                        const child = try self.createAsyncNode(node, element);
                        if (child.has_children and !child.default_collapsed) {
                            child.force_expanded = true;
                            try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, child);
                        }
                        self.nodes.putAssumeCapacity(element, child);
                        next.appendAssumeCapacity(child);
                    }
                }

                var iterator = candidates.valueIterator();
                while (iterator.next()) |child| self.destroyNodeTree(child.*);

                self.recycleChildren(&node.children);
                node.children = next;
                next_owned = false;
            }

            node.stale = false;
            node.loaded = true;
            node.pending = false;

            const refresh_count = if (refresh_heap.items.len > 0) refresh_heap.items.len else refresh_stack_len;
            if (node != self.root and node.children.items.len == 1 and refresh_count == 0) {
                const only = node.children.items[0];
                if (self.shouldAutoExpandSingleChild(only)) {
                    only.force_expanded = true;
                    try self.appendRefresh(&refresh_stack, &refresh_stack_len, &refresh_heap, only);
                }
            }

            // Recurse into expanded/auto-expanded children BEFORE the top-level
            // `refreshAndRenderNode` / `applyResult` calls `renderNode(node)`
            // ONCE, eliminating the O(K * V) intermediate render cascade.
            const refresh_items = if (refresh_heap.items.len > 0) refresh_heap.items else refresh_stack[0..refresh_stack_len];
            for (refresh_items) |child| {
                _ = try self.refreshNode(child, recursive);
            }
        }

        fn createAsyncNode(self: *Self, parent: *NodeType, element: T) !*NodeType {
            const child = try self.node_pool.create(self.allocator);
            child.* = .{
                .element = element,
                .parent = parent,
                .depth = parent.depth + 1,
                .has_children = self.data_source.has_children(self.data_source.context, element),
                .stale = true,
                .default_collapsed = self.defaultCollapsed(element),
                .collapsed = true,
                .loaded = false,
            };
            return child;
        }

        fn shouldAutoExpandSingleChild(self: *const Self, node: *NodeType) bool {
            if (comptime compressible) {
                if (self.options.auto_expand_compressed_children and
                    self.tree.isCompressionEnabled() and
                    !self.isIncompressible(node.element.?))
                {
                    return true;
                }
            }
            return self.options.auto_expand_single_children;
        }

        fn defaultCollapsed(self: *const Self, element: T) bool {
            const callback = self.collapse_by_default orelse return true;
            return callback.callback(callback.context, element);
        }

        fn isIncompressible(self: *const Self, element: T) bool {
            const delegate = self.compression_delegate orelse return !self.data_source.has_children(self.data_source.context, element);
            return delegate.is_incompressible(delegate.context, element);
        }

        fn nodeCollapsed(self: *Self, node: *NodeType) bool {
            if (node == self.root) return false;
            if (node.force_expanded) return false;
            if (self.tree.has(node)) return self.tree.isCollapsed(node);
            return node.collapsed;
        }

        fn markCollapsed(self: *Self, children: []const *NodeType) void {
            for (children) |child| {
                child.collapsed = true;
                self.markCollapsed(child.children.items);
            }
        }

        /// Projects `node`'s loaded subtree into the backing tree in ONE pass
        /// via comptime adapter (zero intermediate arena element allocations),
        /// updates `collapsible` (preventing stale twisties), and preserves
        /// selection without scrolling the viewport.
        fn renderNode(self: *Self, node: *NodeType) !void {
            if (node != self.root and !self.tree.has(node)) return;
            const selected = self.selectionNode();

            if (node != self.root) {
                _ = self.tree.setCollapsible(node, node.has_children) catch false;
                if (node.force_expanded) {
                    node.force_expanded = false;
                    _ = self.tree.setCollapsed(node, false, false) catch false;
                }
            }

            if (comptime compressible) {
                const reader = AsyncCompressedReader{ .owner = self };
                const target: ?*NodeType = if (node == self.root) null else node;
                try self.tree.setChildrenFrom(target, node.children.items, reader, .{});
            } else {
                const adapter = AsyncObjectAdapter{ .owner = self };
                const parent_model = if (node == self.root)
                    self.tree.model.model.root
                else
                    try self.tree.model.getNode(node);
                try self.tree.model.spliceNodeFrom(
                    parent_model,
                    0,
                    std.math.maxInt(usize),
                    node.children.items,
                    adapter,
                    .{},
                    true,
                );
            }

            // Preserve selected async wrapper without scrolling the viewport
            // (matches upstream non-scrolling splice contract).
            if (selected) |value| {
                if (self.selectionNode() != value and self.tree.has(value) and value.element != null) {
                    self.tree.setSelectionElementNoReveal(value);
                }
            }
        }

        fn compressedLast(compressed: *const CompressedNode) ?*NodeType {
            if (compressed.elements.len == 0) return null;
            return compressed.elements[compressed.elements.len - 1];
        }

        fn filterNode(context: *anyopaque, node: *NodeType, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = node.element orelse return parent_visibility;
            const filter = self.filter orelse return parent_visibility;
            return filter.filter(filter.context, value, parent_visibility);
        }

        fn destroyChildren(self: *Self, node: *NodeType) void {
            self.cancelNodePending(node);
            for (node.children.items) |child| self.destroyNodeTree(child);
            self.recycleChildren(&node.children);
            node.stale = true;
            node.loaded = false;
            node.pending = false;
            node.request = null;
        }

        fn destroyNodeTree(self: *Self, node: *NodeType) void {
            self.cancelNodePending(node);
            for (node.children.items) |child| self.destroyNodeTree(child);
            if (node.element) |value| {
                if (self.nodes.get(value)) |candidate| {
                    if (candidate == node) _ = self.nodes.remove(value);
                }
            }
            self.recycleChildren(&node.children);
            self.node_pool.destroy(node);
        }

        fn cancelNodePending(self: *Self, node: *NodeType) void {
            if (!node.pending and node.pending_index == null) return;
            self.removePending(node);
            cancelDetachedRequest(node);
        }

        fn cancelDetachedRequest(node: *NodeType) void {
            const pending = node.request;
            const event = node.event_request;
            node.event_request = null;
            node.event_owner = null;
            node.request = null;
            node.pending = false;
            node.pending_index = null;
            if (event) |request| request.dispose();
            if (pending) |request| request.cancel(request.context);
        }

        pub fn cancelAllRefreshPromises(self: *Self, include_subtrees: bool) void {
            _ = include_subtrees;
            while (self.pending.pop()) |node| cancelDetachedRequest(node);
        }

        pub fn handleKey(self: *Self, event: *const ui.KeyEvent) bool {
            if (!self.focused()) return false;
            // Delegate to sticky scroll first so `.left`/`.right` navigate or
            // collapse sticky headers rather than intercepting them here.
            if (self.stickyScrollFocused()) return self.tree.handleKey(event);
            const selected = self.selectionNode() orelse return self.tree.handleKey(event);
            switch (event.key) {
                .left => {
                    if (selected.element) |element| {
                        if (selected.has_children and !self.isCollapsed(element)) {
                            _ = self.collapse(element, event.mods.alt);
                            return true;
                        }
                    }
                    if (selected.parent) |parent| {
                        if (parent.element) |value| {
                            self.setSelectionElement(value);
                            return true;
                        }
                    }
                    return true;
                },
                .right => {
                    if (selected.element) |element| {
                        if (selected.has_children and self.isCollapsed(element)) {
                            _ = self.expand(element, event.mods.alt);
                            return true;
                        }
                        if (self.tree.view.widget.selection()) |sel_idx| {
                            if (sel_idx + 1 < self.tree.view.rendered.items.len) {
                                const next_node = self.renderedNode(sel_idx + 1);
                                if (next_node) |child| {
                                    if (child.parent == selected) {
                                        if (child.element) |value| self.setSelectionElement(value);
                                        return true;
                                    }
                                }
                            }
                        }
                    }
                    return true;
                },
                else => return self.tree.handleKey(event),
            }
        }

        pub fn handleMouse(self: *Self, event: *const ui.MouseEvent) bool {
            return self.tree.handleMouse(event);
        }

        pub fn clearHover(self: *Self) void {
            self.tree.clearHover();
        }

        pub fn hasHoveredRow(self: *const Self) bool {
            return self.tree.view.hasHoveredRow();
        }

        pub fn stickyScrollNodes(self: *const Self) []const BackingTree.ViewType.StickyNode {
            return self.tree.stickyScrollNodes();
        }

        pub fn stickyScrollHeight(self: *const Self) f64 {
            return self.tree.view.stickyScrollHeight();
        }

        pub fn stickyScrollFocused(self: *const Self) bool {
            return self.tree.view.stickyScrollFocused();
        }

        pub fn stickyScrollHovered(self: *const Self) ?usize {
            return self.tree.view.stickyScrollHovered();
        }

        pub fn stickyRowAt(self: *const Self, x: usize, y: usize) ?usize {
            return self.tree.view.stickyRowAt(x, y);
        }

        pub fn focusStickyScroll(self: *Self) bool {
            return self.tree.view.focusStickyScroll();
        }

        pub fn clearStickyScrollFocus(self: *Self) void {
            self.tree.view.clearStickyScrollFocus();
        }

        pub fn setActivateHandler(
            self: *Self,
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.activation_context = context;
            self.on_activate = handler;
            self.tree.setActivateHandler(self, activateCallback);
        }

        fn activateCallback(context: ?*anyopaque, node: *NodeType) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            const callback = self.on_activate orelse return;
            if (node.element) |value| callback(self.activation_context, value);
        }

        pub fn nav(self: *Self, start: ?T) NavigatorFor(Self) {
            var index: isize = -1;
            if (start) |element| {
                if (self.nodes.get(element)) |node| {
                    if (self.tree.getListIndex(node) catch null) |idx| {
                        index = @intCast(idx);
                    }
                }
            }
            return .{ .tree = self, .index = index };
        }
    };
}
