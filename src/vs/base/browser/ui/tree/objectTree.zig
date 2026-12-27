// Port of `src/vs/base/browser/ui/tree/objectTree.ts` (`ObjectTree`,
// `CompressibleObjectTree`, and `CompressibleStickyScrollDelegate`).
//
// Terminal adaptation: `CompressibleRenderer` is folded into the row renderer
// contract (callers receive compressed model nodes and branch on
// `node.element.elements.len`). Selection and activation resolve compressed
// nodes to their final element (upstream's `DefaultElementMapper`). The
// compressed navigation controller (per-segment focus/hover) and `TFilterData`
// generics are not ported. All model mutations drive `AbstractTreeForModel`
// incrementally via `on_did_splice_rendered_nodes` and `on_did_splice_model`.

const std = @import("std");
const ui = @import("ui");
const list = @import("../list/list.zig");
const tree = @import("./tree.zig");
const object_model = @import("./objectTreeModel.zig");
const compressed_model = @import("./compressedObjectTreeModel.zig");
const abstract_tree = @import("./abstractTree.zig");

pub fn ObjectTree(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Model = object_model.ObjectTreeModel(T);
        pub const Node = Model.Node;
        pub const View = abstract_tree.AbstractTree(T);
        pub const ViewType = View;
        pub const Element = object_model.ObjectTreeElement(T);
        pub const ElementType = T;
        pub const Navigator = abstract_tree.TreeNavigatorFor(Self);

        /// Port of upstream `IObjectTreeOptions<T>` for this terminal subset:
        /// the shared tree options plus the element-typed identity provider and
        /// sorter.
        pub const Options = struct {
            indent: usize = 2,
            render_indent_guides: abstract_tree.RenderIndentGuides = .on_hover,
            enable_sticky_scroll: bool = false,
            sticky_scroll_max_item_count: usize = 7,
            sticky_scroll_max_node_height: ?f64 = null,
            sticky_scroll_node_source_range_provider: ?abstract_tree.StickyScrollNodeSourceRangeProvider = null,
            multiple_selection_support: bool = true,
            expand_only_on_twistie_click: bool = false,
            disable_expand_on_spacebar: bool = false,
            allow_non_collapsible_parents: bool = false,
            auto_expand_single_children: bool = false,
            identity_provider: ?tree.IdentityProvider(T) = null,
            sorter: ?tree.TreeSorter(T) = null,

            pub fn viewOptions(self: Options) abstract_tree.Options {
                return .{
                    .indent = self.indent,
                    .render_indent_guides = self.render_indent_guides,
                    .enable_sticky_scroll = self.enable_sticky_scroll,
                    .sticky_scroll_max_item_count = self.sticky_scroll_max_item_count,
                    .sticky_scroll_max_node_height = self.sticky_scroll_max_node_height,
                    .sticky_scroll_node_source_range_provider = self.sticky_scroll_node_source_range_provider,
                    .multiple_selection_support = self.multiple_selection_support,
                    .expand_only_on_twistie_click = self.expand_only_on_twistie_click,
                    .disable_expand_on_spacebar = self.disable_expand_on_spacebar,
                };
            }

            pub fn fromViewOptions(options: abstract_tree.Options) Options {
                return .{
                    .indent = options.indent,
                    .render_indent_guides = options.render_indent_guides,
                    .enable_sticky_scroll = options.enable_sticky_scroll,
                    .sticky_scroll_max_item_count = options.sticky_scroll_max_item_count,
                    .sticky_scroll_max_node_height = options.sticky_scroll_max_node_height,
                    .sticky_scroll_node_source_range_provider = options.sticky_scroll_node_source_range_provider,
                    .multiple_selection_support = options.multiple_selection_support,
                    .expand_only_on_twistie_click = options.expand_only_on_twistie_click,
                    .disable_expand_on_spacebar = options.disable_expand_on_spacebar,
                };
            }
        };

        /// Partial options accepted by `ObjectTree.updateOptions`; the
        /// identity provider is construction-only, like upstream.
        pub const OptionsUpdate = abstract_tree.OptionsUpdate;

        const FilterAdapter = struct {
            tree_filter: tree.TreeFilter(T),

            fn filter(context: *anyopaque, element: ?T, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
                const self: *FilterAdapter = @ptrCast(@alignCast(context));
                const value = element orelse return parent_visibility;
                return self.tree_filter.filter(self.tree_filter.context, value, parent_visibility);
            }
        };

        allocator: std.mem.Allocator,
        model: *Model,
        view: *View,
        filter_adapter: FilterAdapter = undefined,
        identity_provider: ?tree.IdentityProvider(T) = null,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            collapse_by_default: bool,
            options: Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const model = try allocator.create(Model);
            errdefer allocator.destroy(model);
            model.* = try Model.initWithOptions(allocator, user, .{
                .collapse_by_default = collapse_by_default,
                .allow_non_collapsible_parents = options.allow_non_collapsible_parents,
                .auto_expand_single_children = options.auto_expand_single_children,
                .sorter = options.sorter,
                .identity_provider = options.identity_provider,
            });
            errdefer model.deinit();

            self.* = .{
                .allocator = allocator,
                .model = model,
                .view = try View.init(allocator, model, options.viewOptions()),
                .identity_provider = options.identity_provider,
            };
            self.view.identity_provider = options.identity_provider;
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.view.deinit();
            self.model.deinit();
            self.allocator.destroy(self.model);
            self.allocator.destroy(self);
        }

        pub fn setChildren(self: *Self, element: ?T, children: []const Element) !void {
            try self.model.setChildren(element, children);
        }

        pub fn setChildrenWithOptions(
            self: *Self,
            element: ?T,
            children: []const Element,
            options: Model.SetChildrenOptions,
        ) !void {
            try self.model.setChildrenWithOptions(element, children, options);
        }

        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            try self.model.resort(element, recursive);
        }

        pub fn count(self: *const Self) usize {
            return self.view.count();
        }

        /// Port of the model's `getListIndex(start)` support used by
        /// `TreeNavigator`: only rendered (visible and revealed) nodes have a
        /// list index.
        pub fn renderedItem(self: *const Self, index: usize) ?T {
            if (index >= self.view.rendered.items.len) return null;
            return self.view.rendered.items[index].element;
        }

        pub fn renderedNode(self: *const Self, index: usize) ?*Model.Node {
            if (index >= self.view.rendered.items.len) return null;
            return self.view.rendered.items[index];
        }

        /// Port of `AbstractTree.navigate(start)` from `abstractTree.ts`.
        pub fn navigate(self: *Self, start: ?T) Navigator {
            var index: isize = -1;
            if (start) |element| {
                index = if (self.model.getListIndex(element) catch null) |value| @intCast(value) else -1;
            }
            return .{ .tree = self, .index = index };
        }

        pub fn hasElement(self: *const Self, element: T) bool {
            return self.model.has(element);
        }

        pub fn has(self: *const Self, element: ?T) bool {
            return self.model.has(element);
        }

        pub fn getListRenderCount(self: *Self, element: ?T) !usize {
            return self.model.getListRenderCount(element);
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            return self.model.getListIndex(element);
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            return self.model.isCollapsed(element);
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            return self.model.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            return self.model.isCollapsible(element);
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: ?bool) !bool {
            return self.model.setCollapsible(element, collapsible);
        }

        pub fn expandTo(self: *Self, element: ?T) !void {
            try self.model.expandTo(element);
        }

        /// Port of `AbstractTree.updateOptions`: update the view options
        /// while keeping the construction-time identity provider.
        pub fn updateOptions(self: *Self, update: OptionsUpdate) void {
            self.view.updateOptions(update);
        }

        pub fn refilter(self: *Self) !void {
            try self.model.refilter();
        }

        pub fn collapseAll(self: *Self) void {
            self.view.collapseAll();
        }

        pub fn expandAll(self: *Self) void {
            self.view.expandAll();
        }

        pub fn setFocusNode(self: *Self, node: ?*Model.Node) void {
            self.view.setFocusNode(node);
        }

        pub fn focusedNode(self: *Self) ?*Model.Node {
            return self.view.focusedNode();
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            if (filter) |value| {
                self.filter_adapter = .{ .tree_filter = value };
                try self.view.setModelFilter(.{
                    .context = &self.filter_adapter,
                    .filter = FilterAdapter.filter,
                });
            } else {
                try self.view.setModelFilter(null);
            }
        }

        pub fn selection(self: *Self) ?*Model.Node {
            return self.view.selection();
        }

        pub fn selectionNode(self: *Self) ?*Model.Node {
            return self.view.selection();
        }

        pub fn selectionElement(self: *Self) ?T {
            return self.view.selectedElement();
        }

        pub fn getSelection(self: *Self) []const T {
            return self.view.getSelection();
        }

        pub fn setSelection(self: *Self, elements: []const T) void {
            self.view.setSelection(elements);
        }

        pub fn setSelectionElement(self: *Self, element: ?T) void {
            var node: ?*Model.Node = null;
            if (element) |value| node = self.model.getNode(value) catch null;
            self.view.setSelectionNode(node);
        }

        pub fn setSelectionElementNoReveal(self: *Self, element: ?T) void {
            var node: ?*Model.Node = null;
            if (element) |value| node = self.model.getNode(value) catch null;
            self.view.setSelectionNodeNoReveal(node);
        }

        /// Port of `ObjectTree.rerender(element)`: emits a single-row splice
        /// when `element` is given, or re-renders the list view when `null`.
        pub fn rerender(self: *Self, element: ?T) void {
            if (element) |value| {
                self.model.rerender(value) catch return;
            } else {
                self.view.widget.rerender() catch {};
            }
        }

        pub fn updateElementHeight(self: *Self, element: T, height: ?f64) !void {
            const index = (try self.model.getListIndex(element)) orelse return;
            try self.view.widget.updateElementHeight(index, height);
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            self.view.setFocus(focus);
        }

        pub fn stickyScrollNodes(self: *const Self) []const View.StickyNode {
            return self.view.stickyScrollNodes();
        }

        pub fn stickyScrollFocused(self: *const Self) bool {
            return self.view.stickyScrollFocused();
        }

        pub fn stickyScrollFocus(self: *const Self) ?*const Model.Node {
            return self.view.stickyScrollFocus();
        }

        pub fn focusStickyScroll(self: *Self) bool {
            return self.view.focusStickyScroll();
        }

        pub fn clearStickyScrollFocus(self: *Self) void {
            self.view.clearStickyScrollFocus();
        }

        pub fn stickyRowAt(self: *const Self, x: usize, y: usize) ?usize {
            return self.view.stickyRowAt(x, y);
        }

        pub fn hasHoveredRow(self: *const Self) bool {
            return self.view.hasHoveredRow();
        }

        pub fn clearHover(self: *Self) void {
            self.view.clearHover();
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

pub fn ObjectTreeElement(comptime T: type) type {
    return object_model.ObjectTreeElement(T);
}

/// Port of `CompressibleStickyScrollDelegate` from `objectTree.ts`.
///
/// The delegate synthesizes a compressed node for the overflowing ancestor
/// rows. It reuses `synthesized_node` and `synthesized_elements` across frames
/// for zero steady-state allocations.
fn CompressibleStickyScrollDelegate(comptime T: type) type {
    const Model = compressed_model.CompressedObjectTreeModel(T);
    const CompressedNode = compressed_model.CompressedTreeNode(T);
    const Node = Model.Node;
    const StickyNode = abstract_tree.StickyScrollNode(Node);
    const Delegate = abstract_tree.StickyScrollDelegate(Node);

    return struct {
        allocator: std.mem.Allocator,
        model: *Model,
        synthesized_node: Node = undefined,
        synthesized_elements: std.ArrayList(T) = .empty,

        const Self = @This();

        fn init(allocator: std.mem.Allocator, model: *Model) Self {
            return .{
                .allocator = allocator,
                .model = model,
            };
        }

        fn deinit(self: *Self) void {
            self.synthesized_elements.deinit(self.allocator);
        }

        fn interface(self: *Self) Delegate {
            return .{
                .context = @ptrCast(self),
                .constrain = constrain,
                .reset = reset,
            };
        }

        fn reset(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.synthesized_elements.clearRetainingCapacity();
        }

        fn constrain(
            context: *anyopaque,
            allocator: std.mem.Allocator,
            sticky_nodes: []const StickyNode,
            sticky_scroll_max_item_count: usize,
            max_widget_height: f64,
            out: *std.ArrayList(StickyNode),
        ) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (sticky_nodes.len == 0) return;

            const max_item_count = @max(1, sticky_scroll_max_item_count);
            for (sticky_nodes, 0..) |sticky, index| {
                const sticky_node_bottom = sticky.position + sticky.height;
                const following_reaches_max_height =
                    index + 1 < sticky_nodes.len and
                    sticky_node_bottom + sticky_nodes[index + 1].height > max_widget_height;

                if (following_reaches_max_height or
                    (index >= max_item_count - 1 and max_item_count < sticky_nodes.len))
                {
                    try out.appendSlice(allocator, sticky_nodes[0..index]);
                    try out.append(allocator, try self.compressStickyNodes(sticky_nodes[index..]));
                    return;
                }
            }

            try out.appendSlice(allocator, sticky_nodes);
        }

        fn compressStickyNodes(self: *Self, sticky_nodes: []const StickyNode) !StickyNode {
            const first = sticky_nodes[0];
            if (!self.model.isCompressionEnabled()) return first;

            self.synthesized_elements.clearRetainingCapacity();
            for (sticky_nodes, 0..) |sticky, index| {
                const compressed = sticky.node.element orelse continue;
                if (compressed.elements.len == 0) continue;
                if (index != 0 and compressed.incompressible) break;
                try self.synthesized_elements.appendSlice(self.allocator, compressed.elements);
            }

            if (self.synthesized_elements.items.len < 2) {
                self.synthesized_elements.clearRetainingCapacity();
                return first;
            }

            self.synthesized_node = .{
                .element = CompressedNode{ .elements = self.synthesized_elements.items, .incompressible = false },
                .parent = first.node.parent,
                .children = .empty,
                .depth = first.node.depth,
                .collapsible = first.node.collapsible,
                .collapsed = first.node.collapsed,
                .render_node_count = first.node.render_node_count,
                .visibility = first.node.visibility,
                .visible = first.node.visible,
            };

            const last = sticky_nodes[sticky_nodes.len - 1];
            var source_node_partially_visible = false;
            for (sticky_nodes) |sticky| {
                source_node_partially_visible =
                    source_node_partially_visible or sticky.source_node_partially_visible;
            }

            return .{
                .node = &self.synthesized_node,
                .start_index = first.start_index,
                .end_index = last.end_index,
                .height = first.height,
                .position = first.position,
                .source_node_end = first.source_node_end,
                .source_node_partially_visible = source_node_partially_visible,
                .has_explicit_height = first.has_explicit_height,
            };
        }
    };
}

/// Port of `CompressibleObjectTree` from `objectTree.ts`.
pub fn CompressibleObjectTree(comptime T: type) type {
    const Model = compressed_model.CompressedObjectTreeModel(T);
    const CompressedNode = compressed_model.CompressedTreeNode(T);
    const View = abstract_tree.AbstractTreeForModel(CompressedNode, Model);
    const StickyCompression = CompressibleStickyScrollDelegate(T);

    return struct {
        const Self = @This();

        pub const Element = compressed_model.CompressedTreeElement(T);
        pub const ElementType = T;
        pub const Node = Model.Node;
        pub const ViewType = View;
        pub const Navigator = abstract_tree.TreeNavigatorFor(Self);

        allocator: std.mem.Allocator,
        model: *Model,
        view: *View,
        /// Always installed so dynamically enabling sticky scroll via
        /// `updateOptions` immediately compresses overflowing sticky rows
        /// (matching upstream `objectTree.ts:297-300`).
        sticky_compression: *StickyCompression,
        activation_context: ?*anyopaque = null,
        on_activate: ?*const fn (context: ?*anyopaque, element: T) void = null,
        selection_elements_buf: std.ArrayList(T) = .empty,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            compression_enabled: bool,
            options: abstract_tree.Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const model = try allocator.create(Model);
            errdefer allocator.destroy(model);
            model.* = try Model.init(allocator, user, compression_enabled);
            errdefer model.deinit();

            const view = try View.init(allocator, model, options);
            errdefer view.deinit();

            const compression = try allocator.create(StickyCompression);
            errdefer allocator.destroy(compression);
            compression.* = StickyCompression.init(allocator, model);
            view.setStickyScrollDelegate(compression.interface());

            self.* = .{
                .allocator = allocator,
                .model = model,
                .view = view,
                .sticky_compression = compression,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.selection_elements_buf.deinit(self.allocator);
            self.view.deinit();
            self.sticky_compression.deinit();
            self.allocator.destroy(self.sticky_compression);
            self.model.deinit();
            self.allocator.destroy(self.model);
            self.allocator.destroy(self);
        }

        /// Upstream `DefaultElementMapper`: a compressed node resolves to its
        /// last element, so callers keep seeing plain `T` values.
        pub fn elementOfNode(node: *const Node) ?T {
            const compressed = node.element orelse return null;
            if (compressed.elements.len == 0) return null;
            return compressed.elements[compressed.elements.len - 1];
        }

        pub fn setChildren(self: *Self, element: ?T, children: []const Element) !void {
            try self.model.setChildren(element, children);
        }

        pub fn setChildrenWithOptions(
            self: *Self,
            element: ?T,
            children: []const Element,
            options: Model.SetChildrenOptions,
        ) !void {
            try self.model.setChildrenWithOptions(element, children, options);
        }

        pub fn setChildrenFrom(
            self: *Self,
            element: ?T,
            children: anytype,
            reader: anytype,
            options: Model.SetChildrenOptions,
        ) !void {
            try self.model.setChildrenFrom(element, children, reader, options);
        }

        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            try self.model.resort(element, recursive);
        }

        pub fn setFilter(self: *Self, filter: ?tree.TreeFilter(T)) !void {
            self.model.filter = filter;
            if (filter == null) {
                try self.view.setModelFilter(null);
            } else {
                try self.view.setModelFilter(.{
                    .context = @ptrCast(self.model),
                    .filter = Model.filterNode,
                });
            }
        }

        pub fn refilter(self: *Self) !void {
            try self.model.refilter();
        }

        pub fn collapseAll(self: *Self) void {
            self.view.collapseAll();
        }

        pub fn expandAll(self: *Self) void {
            self.view.expandAll();
        }

        pub fn setFocusNode(self: *Self, node: ?*Model.Node) void {
            self.view.setFocusNode(node);
        }

        pub fn focusedNode(self: *Self) ?*Model.Node {
            return self.view.focusedNode();
        }

        pub fn rerender(self: *Self, element: ?T) void {
            if (element) |value| {
                self.model.rerender(value) catch return;
            } else {
                self.view.widget.rerender() catch {};
            }
        }

        pub fn updateOptions(self: *Self, update: abstract_tree.OptionsUpdate) void {
            self.view.updateOptions(update);
        }

        pub fn has(self: *const Self, element: ?T) bool {
            return self.model.has(element);
        }

        pub fn hasElement(self: *const Self, element: T) bool {
            return self.model.has(element);
        }

        pub fn getCompressedTreeNode(self: *Self, element: ?T) !*Node {
            return self.model.getCompressedTreeNode(element);
        }

        pub fn getListIndex(self: *Self, element: ?T) !?usize {
            return self.model.getListIndex(element);
        }

        pub fn count(self: *const Self) usize {
            return self.view.count();
        }

        pub fn isCompressionEnabled(self: *const Self) bool {
            return self.model.isCompressionEnabled();
        }

        pub fn setCompressionEnabled(self: *Self, enabled: bool) !void {
            try self.model.setCompressionEnabled(enabled);
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            return self.model.isCollapsed(element);
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            return self.model.setCollapsed(element, collapsed, recursive);
        }

        pub fn isCollapsible(self: *Self, element: ?T) bool {
            return self.model.isCollapsible(element);
        }

        pub fn setCollapsible(self: *Self, element: ?T, collapsible: ?bool) !bool {
            return self.model.setCollapsible(element, collapsible);
        }

        pub fn expandTo(self: *Self, element: ?T) !void {
            try self.model.expandTo(element);
        }

        pub fn selectionNode(self: *Self) ?*Node {
            return self.view.selection();
        }

        pub fn selectionElement(self: *Self) ?T {
            const node = self.view.selection() orelse return null;
            return elementOfNode(node);
        }

        pub fn getSelection(self: *Self) []const T {
            self.selection_elements_buf.clearRetainingCapacity();
            for (self.view.getSelection()) |compressed| {
                if (compressed.elements.len == 0) continue;
                self.selection_elements_buf.append(self.allocator, compressed.elements[compressed.elements.len - 1]) catch break;
            }
            return self.selection_elements_buf.items;
        }

        pub fn setSelection(self: *Self, elements: []const T) void {
            var stack_idx: [32]usize = undefined;
            var stack_len: usize = 0;
            var heap_idx: std.ArrayList(usize) = .empty;
            defer heap_idx.deinit(self.allocator);
            for (elements) |el| {
                const idx = (self.model.getListIndex(el) catch null) orelse continue;
                if (heap_idx.items.len == 0 and stack_len < stack_idx.len) {
                    stack_idx[stack_len] = idx;
                    stack_len += 1;
                } else {
                    if (heap_idx.items.len == 0) {
                        heap_idx.appendSlice(self.allocator, stack_idx[0..stack_len]) catch break;
                    }
                    heap_idx.append(self.allocator, idx) catch break;
                }
            }
            const indices = if (heap_idx.items.len > 0) heap_idx.items else stack_idx[0..stack_len];
            self.view.setSelectionIndices(indices);
        }

        pub fn setSelectionNode(self: *Self, node: ?*Node) void {
            self.view.setSelectionNode(node);
        }

        pub fn setSelectionElement(self: *Self, element: ?T) void {
            var node: ?*Node = null;
            if (element) |value| node = self.model.getNode(value) catch null;
            self.view.setSelectionNode(node);
        }

        /// Restores the selection after a child update without scrolling.
        pub fn setSelectionElementNoReveal(self: *Self, element: ?T) void {
            var node: ?*Node = null;
            if (element) |value| node = self.model.getNode(value) catch null;
            self.view.setSelectionNodeNoReveal(node);
        }

        pub fn renderedNode(self: *const Self, index: usize) ?*Node {
            if (index >= self.view.rendered.items.len) return null;
            return self.view.rendered.items[index];
        }

        pub fn renderedItem(self: *const Self, index: usize) ?T {
            const node = self.renderedNode(index) orelse return null;
            return elementOfNode(node);
        }

        pub fn navigate(self: *Self, start: ?T) Navigator {
            var index: isize = -1;
            if (start) |element| {
                index = if (self.model.getListIndex(element) catch null) |value| @intCast(value) else -1;
            }
            return .{ .tree = self, .index = index };
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            self.view.setFocus(focus);
        }

        pub fn stickyScrollNodes(self: *const Self) []const View.StickyNode {
            return self.view.stickyScrollNodes();
        }

        pub fn stickyScrollFocused(self: *const Self) bool {
            return self.view.stickyScrollFocused();
        }

        pub fn stickyScrollFocus(self: *const Self) ?*const Node {
            return self.view.stickyScrollFocus();
        }

        pub fn focusStickyScroll(self: *Self) bool {
            return self.view.focusStickyScroll();
        }

        pub fn clearStickyScrollFocus(self: *Self) void {
            self.view.clearStickyScrollFocus();
        }

        pub fn stickyRowAt(self: *const Self, x: usize, y: usize) ?usize {
            return self.view.stickyRowAt(x, y);
        }

        pub fn hasHoveredRow(self: *const Self) bool {
            return self.view.hasHoveredRow();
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

        pub fn clearHover(self: *Self) void {
            self.view.clearHover();
        }

        pub fn setActivateHandler(
            self: *Self,
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.activation_context = context;
            self.on_activate = handler;
            self.view.setActivateHandler(self, activateCallback);
        }

        fn activateCallback(context: ?*anyopaque, compressed: CompressedNode) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            const handler = self.on_activate orelse return;
            if (compressed.elements.len == 0) return;
            handler(self.activation_context, compressed.elements[compressed.elements.len - 1]);
        }
    };
}
