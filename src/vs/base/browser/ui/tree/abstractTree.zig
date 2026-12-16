// Port of the core view behavior of `src/vs/base/browser/ui/tree/abstractTree.ts`.
//
// Terminal adaptation: rows are mounted as retained DOM rows through
// `ListWidget.renderDom`. `AbstractTreeForModel` keeps the view model-agnostic
// so `CompressibleObjectTree` can drive it with `CompressedObjectTreeModel`,
// the same composition as upstream's `CompressibleObjectTree extends
// ObjectTree`. Filtering lives in the tree models; async nodes are wrapped by
// `asyncDataTree.zig`. Drag/drop, context menus and the browser accessibility
// layer are not ported.
//
// Sticky scroll is ported from `StickyScrollController`/`StickyScrollWidget`/
// `StickyScrollFocus`. The terminal has no retained DOM overlay for sticky
// nodes, so the controller recomputes the pinned ancestor rows before every
// paint and projects them into the row host's sticky overlay. Rows are whole
// cells, so a pinned row that upstream would clip in pixels at the viewport
// edge is either painted whole or hidden (see `docs/terminal-ui.md`).

const std = @import("std");
const ui = @import("ui");
const list = @import("../list/list.zig");
const list_widget = @import("../list/listWidget.zig");
const object_tree = @import("./objectTreeModel.zig");
const tree_mod = @import("./tree.zig");

pub fn AbstractTree(comptime T: type) type {
    return AbstractTreeForModel(T, object_tree.ObjectTreeModel(T));
}

/// Port of `TreeNavigator` from `abstractTree.ts`. Navigation works over the
/// rendered-row projection, so collapsed and filtered nodes are skipped just
/// like the list view's `element(index)` accessor upstream.
pub fn TreeNavigatorFor(comptime Tree: type) type {
    return struct {
        tree: *Tree,
        index: isize,

        pub fn current(self: *const @This()) ?Tree.ElementType {
            const count: isize = @intCast(self.tree.count());
            if (self.index < 0 or self.index >= count) return null;
            return self.tree.renderedItem(@intCast(self.index));
        }

        pub fn previous(self: *@This()) ?Tree.ElementType {
            self.index -= 1;
            return self.current();
        }

        pub fn next(self: *@This()) ?Tree.ElementType {
            self.index += 1;
            return self.current();
        }

        pub fn first(self: *@This()) ?Tree.ElementType {
            self.index = 0;
            return self.current();
        }

        pub fn last(self: *@This()) ?Tree.ElementType {
            const count: isize = @intCast(self.tree.count());
            self.index = count - 1;
            return self.current();
        }
    };
}

/// Port of IAbstractTreeViewState. The terminal ListWidget has one selected
/// row and one focused row; the upstream focus and selection sets are
/// adapted to a single identity each.
pub const AbstractTreeViewState = struct {
    arena: std.heap.ArenaAllocator,
    focus: ?[]const u8 = null,
    selection: ?[]const u8 = null,
    expanded: std.StringHashMapUnmanaged(bool) = .empty,
    scroll_top: f64 = 0,

    pub fn init(allocator: std.mem.Allocator) AbstractTreeViewState {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *AbstractTreeViewState) void {
        self.arena.deinit();
    }
};

/// Port of upstream `RenderIndentGuides` from `abstractTree.ts`.
pub const RenderIndentGuides = enum {
    none,
    on_hover,
    always,

    pub fn fromString(value: []const u8) RenderIndentGuides {
        if (std.mem.eql(u8, value, "always")) return .always;
        if (std.mem.eql(u8, value, "none")) return .none;
        return .on_hover;
    }
};

/// Port of `TreeFindMode` and `TreeFindMatchType` from `abstractTree.ts`.
pub const TreeFindMode = enum { highlight, filter };
pub const TreeFindMatchType = enum { fuzzy, contiguous };

/// Type-erased controller surface registered by every AbstractTree-backed
/// workbench owner with ListService.
pub const TreeFindAccess = struct {
    on_did_change_find_open_state: *@import("../../../common/event.zig").Emitter(bool),
    on_did_change_find_pattern: *@import("../../../common/event.zig").Emitter([]const u8),
    on_did_render_find: *@import("../../../common/event.zig").Emitter(void),
    context: *anyopaque,
    is_open: *const fn (context: *anyopaque) bool,
    open: *const fn (context: *anyopaque) void,
    close: *const fn (context: *anyopaque) void,
    toggle_mode: *const fn (context: *anyopaque) void,
    toggle_match_type: *const fn (context: *anyopaque) void,
    set_mode: *const fn (context: *anyopaque, mode: TreeFindMode) void,
    set_match_type: *const fn (context: *anyopaque, match_type: TreeFindMatchType) void,
    get_mode: *const fn (context: *anyopaque) TreeFindMode,
    get_match_type: *const fn (context: *anyopaque) TreeFindMatchType,
    get_pattern: *const fn (context: *anyopaque) []const u8,
    set_pattern: *const fn (context: *anyopaque, pattern: []const u8) anyerror!void,
    find_next: *const fn (context: *anyopaque, reverse: bool) bool,
    get_match_count: *const fn (context: *anyopaque) usize,
    get_total_count: *const fn (context: *anyopaque) usize,
    get_current_match: *const fn (context: *anyopaque) usize,
};

/// Port of `IStickyScrollNodeSourceRange`. Positions are rows in the terminal.
pub const StickyScrollNodeSourceRange = struct {
    start: f64 = 0,
    end: f64 = 0,
    sticky_node_height: ?f64 = null,
    estimated: bool = false,
};

/// Port of `stickyScrollNodeSourceRangeProvider`. The element is type-erased
/// because `Options` is shared by every tree instance; the provider casts it
/// back to its tree element type.
pub const StickyScrollNodeSourceRangeProvider = struct {
    context: *anyopaque,
    get: *const fn (
        context: *anyopaque,
        element: *const anyopaque,
        default_range: StickyScrollNodeSourceRange,
    ) ?StickyScrollNodeSourceRange,
};

/// Terminal tree options. `indent` is in cells (upstream uses pixels) and
/// `render_indent_guides` follows `workbench.tree.renderIndentGuides`.
///
/// Sticky scroll mirrors upstream's `enableStickyScroll` /
/// `stickyScrollMaxItemCount` / `stickyScrollMaxNodeHeight` options. The
/// low-level tree defaults it off, like upstream's `AbstractTree`; the
/// Explorer enables it from `workbench.tree.enableStickyScroll` (default
/// true).
pub const Options = struct {
    indent: usize = 2,
    render_indent_guides: RenderIndentGuides = .on_hover,
    enable_sticky_scroll: bool = false,
    sticky_scroll_max_item_count: usize = 7,
    sticky_scroll_max_node_height: ?f64 = null,
    sticky_scroll_node_source_range_provider: ?StickyScrollNodeSourceRangeProvider = null,
    multiple_selection_support: bool = true,
    expand_only_on_twistie_click: bool = false,
};

/// Partial options accepted by `AbstractTree.updateOptions`. Zig has no
/// `undefined` spread, so unset fields mean "keep the current value".
pub const OptionsUpdate = struct {
    indent: ?usize = null,
    render_indent_guides: ?RenderIndentGuides = null,
    enable_sticky_scroll: ?bool = null,
    sticky_scroll_max_item_count: ?usize = null,
    sticky_scroll_max_node_height: ?f64 = null,
    multiple_selection_support: ?bool = null,
    expand_only_on_twistie_click: ?bool = null,
};

/// Port of `StickyScrollNode` from `abstractTree.ts`. Heights and positions are
/// terminal rows rather than pixels.
pub fn StickyScrollNode(comptime Node: type) type {
    return struct {
        node: *const Node,
        start_index: usize,
        end_index: usize,
        height: f64,
        position: f64,
        source_node_end: f64,
        source_node_partially_visible: bool,
        has_explicit_height: bool,
    };
}

/// Port of `IStickyScrollDelegate`. The delegate may synthesize nodes (the
/// compressible tree replaces an overflowing ancestor chain with one compressed
/// row), so it owns those allocations and releases them in `reset`.
pub fn StickyScrollDelegate(comptime Node: type) type {
    const StickyNode = StickyScrollNode(Node);
    return struct {
        context: *anyopaque,
        constrain: *const fn (
            context: *anyopaque,
            allocator: std.mem.Allocator,
            sticky_nodes: []const StickyNode,
            sticky_scroll_max_item_count: usize,
            max_widget_height: f64,
            out: *std.ArrayList(StickyNode),
        ) anyerror!void,
        reset: *const fn (context: *anyopaque) void,
    };
}

/// View over any model exposing `Node`, `collectRendered` and
/// `setCollapsedElement`. This mirrors upstream `AbstractTree`'s use of the
/// `ITreeModel` contract instead of a concrete object model.
pub fn AbstractTreeForModel(comptime T: type, comptime Model: type) type {
    const Node = Model.Node;

    return struct {
        pub const StickyNode = StickyScrollNode(Node);
        pub const StickyDelegate = StickyScrollDelegate(Node);

        /// Window of rendered-row indexes covered by a node
        /// (`getNodeRange` upstream).
        pub const NodeRange = struct {
            start_index: usize,
            end_index: usize,
        };

        allocator: std.mem.Allocator,
        model: *Model,
        widget: list_widget.ListWidget,
        /// Browser-shaped row templates.
        dom_renderer: ?list.DomRenderer = null,
        options: Options = .{},
        rendered: std.array_list.Managed(*Node),
        selection_context: ?*anyopaque = null,
        on_activate: ?*const fn (context: ?*anyopaque, element: T) void = null,
        /// Single-row counterpart of the list view's focus indexes. Selection
        /// changes move focus with them unless `setFocusNode` explicitly
        /// points it at another rendered row.
        focus_index: ?usize = null,
        /// Upstream AbstractTree's focus/selection `Trait` identity provider,
        /// supplied by `ObjectTree` from its typed options.
        identity_provider: ?tree_mod.IdentityProvider(T) = null,
        /// Elements of the selection and focus traits from the last
        /// projection. Upstream traits keep node references; the model
        /// destroys old nodes during a splice before `refresh` rebuilds the
        /// projection, so the terminal model keeps the element values.
        selection_traits: std.array_list.Managed(T),
        focus_trait: ?T = null,
        /// Scratch projection returned by `getSelection`.
        selection_buffer: std.array_list.Managed(T),

        /// Current sticky-scroll projection, top row first. Upstream keeps the
        /// same state in `StickyScrollController`; the terminal recomputes it
        /// before each paint because there is no retained DOM tree.
        sticky_nodes: std.ArrayList(StickyNode),
        sticky_constrained: std.ArrayList(StickyNode),
        sticky_height: f64 = 0,
        sticky_delegate: ?StickyDelegate = null,
        sticky_focused: bool = false,
        on_did_change_sticky_scroll_focused: @import("../../../common/event.zig").Emitter(bool),
        sticky_focused_index: ?usize = null,
        sticky_hovered_index: ?usize = null,
        /// List rectangle used by the last sticky paint; hit testing and
        /// painting must agree on the clipped row geometry.
        sticky_rect: ui.Rect = .{},
        /// Portable tree find state. The terminal has no find widget/input
        /// row, so the controller state and commands live on the tree while
        /// callers drive `find_pattern` directly.
        find_open: bool = false,
        find_pattern: std.array_list.Managed(u8),
        find_previous_pattern: std.array_list.Managed(u8),
        find_mode: TreeFindMode = .highlight,
        find_match_type: TreeFindMatchType = .fuzzy,
        find_match_count: usize = 0,
        find_total_count: usize = 0,
        /// Matching rows after the current find projection; consumed by the
        /// terminal row decoration and next/previous navigation.
        find_match_rows: std.ArrayList(usize),
        find_label_context: ?*anyopaque = null,
        find_label_provider: ?*const fn (context: *anyopaque, element: *const anyopaque) []const u8 = null,
        on_did_change_find_open_state: @import("../../../common/event.zig").Emitter(bool),
        on_did_change_find_pattern: @import("../../../common/event.zig").Emitter([]const u8),
        on_did_render_find: @import("../../../common/event.zig").Emitter(void),

        pub fn init(
            allocator: std.mem.Allocator,
            model: *Model,
            options: Options,
        ) !*AbstractTreeForModel(T, Model) {
            const self = try allocator.create(AbstractTreeForModel(T, Model));
            errdefer allocator.destroy(self);
            // Port of `validateStickySettings`: the sticky item count is at
            // least one.
            var validated_options = options;
            validated_options.sticky_scroll_max_item_count =
                @max(1, validated_options.sticky_scroll_max_item_count);
            self.* = .{
                .allocator = allocator,
                .model = model,
                .widget = list_widget.ListWidget.init(allocator, .{
                    .context = undefined,
                    .get_height = getHeight,
                    .get_template_id = getTemplateId,
                }),
                .options = validated_options,
                .rendered = std.array_list.Managed(*Node).init(allocator),
                .selection_traits = std.array_list.Managed(T).init(allocator),
                .selection_buffer = std.array_list.Managed(T).init(allocator),
                .sticky_nodes = .empty,
                .on_did_change_sticky_scroll_focused = .init(allocator),
                .sticky_constrained = .empty,
                .find_pattern = std.array_list.Managed(u8).init(allocator),
                .find_previous_pattern = std.array_list.Managed(u8).init(allocator),
                .find_match_rows = .empty,
                .on_did_change_find_open_state = .init(allocator),
                .on_did_change_find_pattern = .init(allocator),
                .on_did_render_find = .init(allocator),
            };
            self.widget.view.delegate.context = @ptrCast(self);
            self.widget.multiple_selection_support = validated_options.multiple_selection_support;
            try self.refresh();
            return self;
        }

        pub fn deinit(self: *AbstractTreeForModel(T, Model)) void {
            self.invalidateStickyScroll();
            self.sticky_constrained.deinit(self.allocator);
            // Let list disposal detach the active find view before its
            // subscriptions and the tree traits are released.
            self.widget.deinit();
            self.on_did_change_sticky_scroll_focused.deinit();
            self.on_did_change_find_open_state.deinit();
            self.on_did_change_find_pattern.deinit();
            self.on_did_render_find.deinit();
            self.sticky_nodes.deinit(self.allocator);
            self.rendered.deinit();
            self.selection_traits.deinit();
            self.selection_buffer.deinit();
            self.find_pattern.deinit();
            self.find_previous_pattern.deinit();
            self.find_match_rows.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        /// Port of `AbstractTree.updateOptions`: apply the supplied options
        /// and invalidate the sticky projection so the next paint reflects
        /// the new enablement and maximum.
        pub fn updateOptions(self: *AbstractTreeForModel(T, Model), update: OptionsUpdate) void {
            if (update.indent) |value| self.options.indent = value;
            if (update.render_indent_guides) |value| self.options.render_indent_guides = value;
            if (update.enable_sticky_scroll) |value| self.options.enable_sticky_scroll = value;
            if (update.sticky_scroll_max_item_count) |value| self.options.sticky_scroll_max_item_count = @max(1, value);
            if (update.sticky_scroll_max_node_height) |value| self.options.sticky_scroll_max_node_height = value;
            if (update.multiple_selection_support) |value| {
                self.options.multiple_selection_support = value;
                self.widget.multiple_selection_support = value;
            }
            if (update.expand_only_on_twistie_click) |value| {
                self.options.expand_only_on_twistie_click = value;
            }
            self.invalidateStickyScroll();
        }

        fn getHeight(context: *anyopaque, _: list.Element) f64 {
            _ = context;
            return 1;
        }

        fn getTemplateId(context: *anyopaque, _: list.Element) usize {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return if (self.dom_renderer) |renderer| renderer.template_id else 0;
        }

        /// Installs the sticky-scroll delegate. `CompressibleObjectTree` sets
        /// the compressible delegate after construction because `Options` is
        /// not generic over the node type.
        pub fn setStickyScrollDelegate(self: *AbstractTreeForModel(T, Model), delegate: ?StickyDelegate) void {
            self.sticky_delegate = delegate;
            self.invalidateStickyScroll();
        }

        pub fn stickyScrollNodes(self: *const AbstractTreeForModel(T, Model)) []const StickyNode {
            return self.sticky_nodes.items;
        }

        pub fn stickyScrollHeight(self: *const AbstractTreeForModel(T, Model)) f64 {
            return self.sticky_height;
        }

        pub fn stickyScrollFocused(self: *const AbstractTreeForModel(T, Model)) bool {
            return self.sticky_focused;
        }

        /// Port of `StickyScrollFocus.getFocus`.
        pub fn stickyScrollFocus(self: *const AbstractTreeForModel(T, Model)) ?*const Node {
            if (!self.sticky_focused) return null;
            const index = self.sticky_focused_index orelse return null;
            if (index >= self.sticky_nodes.items.len) return null;
            return self.sticky_nodes.items[index].node;
        }

        pub fn stickyScrollHovered(self: *const AbstractTreeForModel(T, Model)) ?usize {
            return self.sticky_hovered_index;
        }

        /// Port of `AbstractTree.handleStickyScrollMouseEvent`: a click on a
        /// pinned row reveals and selects the original node in the tree, so
        /// the row jumps back into the list under the remaining sticky rows.
        fn activateStickyNode(self: *AbstractTreeForModel(T, Model), sticky_index: usize) void {
            if (sticky_index >= self.sticky_nodes.items.len) return;
            const sticky = self.sticky_nodes.items[sticky_index];
            const node_index = self.getNodeIndex(sticky.node) orelse return;

            const element_scroll_top = self.widget.view.range_map.positionAt(@intCast(node_index));
            const element_target_view_top = self.nodePositionTopBelowWidget(sticky.node);
            self.widget.view.setScrollTop(element_scroll_top - element_target_view_top);
            self.clearStickyScrollFocus();
            self.widget.setFocus(true);
            self.widget.setSelection(node_index);
            self.focus_index = node_index;
            self.syncTraitsFromRendered();
        }

        /// Port of `StickyScrollFocus.domFocus`. The terminal has no DOM focus,
        /// so this only moves the tree's focus marker to the sticky widget.
        pub fn focusStickyScroll(self: *AbstractTreeForModel(T, Model)) bool {
            if (self.sticky_nodes.items.len == 0) return false;
            if (!self.sticky_focused) {
                self.sticky_focused_index = @min(self.sticky_focused_index orelse 0, self.sticky_nodes.items.len - 1);
                self.setStickyScrollFocused(true);
            }
            self.widget.setFocus(true);
            return true;
        }

        /// StickyScrollFocus.onDidChangeHasFocus. Terminal listeners also
        /// query the focused row synchronously, so publish the marker first.
        fn setStickyScrollFocused(self: *AbstractTreeForModel(T, Model), has_focus: bool) void {
            if (self.sticky_focused == has_focus) return;
            self.sticky_focused = has_focus;
            self.on_did_change_sticky_scroll_focused.fire(has_focus) catch {};
        }

        /// Leaves the sticky widget and returns the focus marker to the list.
        /// Upstream does this from `view.onDidFocus` and `onBlur`; it keeps the
        /// passive sticky index so Tab returns to the same pinned row.
        pub fn clearStickyScrollFocus(self: *AbstractTreeForModel(T, Model)) void {
            self.setStickyScrollFocused(false);
        }

        /// True while the pointer is over a list row (including the sticky
        /// widget's pinned rows). Used for the clickable-row pointer shape.
        pub fn hasHoveredRow(self: *const AbstractTreeForModel(T, Model)) bool {
            return self.sticky_hovered_index != null or self.widget.hasHoveredRow();
        }

        /// Row of the sticky widget under viewport cell `(x, y)`, if any.
        pub fn stickyRowAt(self: *const AbstractTreeForModel(T, Model), x: usize, y: usize) ?usize {
            if (self.sticky_nodes.items.len == 0) return null;
            const left = self.sticky_rect.x.snap();
            const top = self.sticky_rect.y.snap();
            const width = self.sticky_rect.w.snap();
            const height = self.sticky_rect.h.snap();
            if (x < left or x >= left + width or y < top or y >= top + height) return null;
            const row: f64 = @floatFromInt(y - top);
            for (self.sticky_nodes.items, 0..) |sticky, index| {
                const visible_top = @ceil(sticky.position);
                if (row >= visible_top and row < @floor(sticky.position + sticky.height)) return index;
            }
            return null;
        }

        /// Port of `StickyScrollController.update`. Returns nothing and keeps
        /// the previous (empty) state on allocation failure, like a paint-time
        /// widget that simply does not appear.
        fn updateStickyScroll(self: *AbstractTreeForModel(T, Model)) void {
            if (!self.options.enable_sticky_scroll) {
                self.invalidateStickyScroll();
                return;
            }

            self.resetStickyState();
            if (self.widget.view.viewport_height <= 0 or self.widget.view.scroll_top <= 0) {
                self.clampStickyScrollFocus();
                return;
            }

            const first_visible = self.getNodeAtHeight(0) orelse {
                self.clampStickyScrollFocus();
                return;
            };

            self.findStickyState(first_visible) catch {
                self.resetStickyState();
            };
            self.clampStickyScrollFocus();
        }

        fn resetStickyState(self: *AbstractTreeForModel(T, Model)) void {
            if (self.sticky_delegate) |delegate| delegate.reset(delegate.context);
            self.sticky_nodes.clearRetainingCapacity();
            self.sticky_constrained.clearRetainingCapacity();
            self.sticky_height = 0;
        }

        fn invalidateStickyScroll(self: *AbstractTreeForModel(T, Model)) void {
            self.resetStickyState();
            self.setStickyScrollFocused(false);
            self.sticky_focused_index = null;
            self.sticky_hovered_index = null;
        }

        fn clampStickyScrollFocus(self: *AbstractTreeForModel(T, Model)) void {
            if (self.sticky_nodes.items.len == 0) {
                self.setStickyScrollFocused(false);
                self.sticky_focused_index = null;
                self.sticky_hovered_index = null;
                return;
            }
            if (self.sticky_focused_index) |index| {
                self.sticky_focused_index = @min(index, self.sticky_nodes.items.len - 1);
            } else if (self.sticky_focused) {
                self.sticky_focused_index = 0;
            }
            if (self.sticky_hovered_index) |hovered| {
                if (hovered >= self.sticky_nodes.items.len) self.sticky_hovered_index = null;
            }
        }

        fn getNodeAtHeight(self: *AbstractTreeForModel(T, Model), height: f64) ?*Node {
            const position = if (height == 0)
                self.widget.view.scroll_top
            else
                height + self.widget.view.scroll_top;
            const index = self.widget.view.range_map.indexAt(position);
            if (index < 0) return null;
            const value: usize = @intCast(index);
            if (value >= self.rendered.items.len) return null;
            return self.rendered.items[value];
        }

        fn findStickyState(self: *AbstractTreeForModel(T, Model), first_visible: *Node) !void {
            var first_under: *Node = first_visible;
            var sticky_nodes_height: f64 = 0;
            var previous: ?*const Node = null;

            var next = self.getNextStickyNode(first_under, previous, sticky_nodes_height);
            while (next) |sticky| {
                try self.sticky_nodes.append(self.allocator, sticky);
                sticky_nodes_height += sticky.height;

                if (self.sticky_nodes.items.len <= self.options.sticky_scroll_max_item_count) {
                    first_under = self.getNextVisibleNode(sticky) orelse break;
                }

                previous = sticky.node;
                next = self.getNextStickyNode(first_under, previous, sticky_nodes_height);
            }

            try self.constrainStickyNodes();
            if (self.sticky_nodes.items.len > 0) {
                const last = self.sticky_nodes.items[self.sticky_nodes.items.len - 1];
                self.sticky_height = @max(0, last.position + last.height);
            }
        }

        fn getNextVisibleNode(self: *AbstractTreeForModel(T, Model), previous: StickyNode) ?*Node {
            return self.getNodeAtHeight(previous.position + previous.height);
        }

        fn getNextStickyNode(
            self: *AbstractTreeForModel(T, Model),
            first_visible_under: *Node,
            previous: ?*const Node,
            sticky_nodes_height: f64,
        ) ?StickyNode {
            const next_node = self.getAncestorUnderPrevious(first_visible_under, previous) orelse return null;

            if (next_node == first_visible_under and !self.nodeIsUncollapsedParent(first_visible_under)) {
                return null;
            }

            const source_range = self.getStickyScrollNodeSourceRange(next_node) orelse return null;
            if (!std.math.isFinite(source_range.start) or
                !std.math.isFinite(source_range.end) or
                source_range.end <= source_range.start)
            {
                return null;
            }

            const index = self.getNodeIndex(next_node) orelse return null;
            const source_node_top = self.widget.view.range_map.positionAt(@intCast(index));
            const sticky_viewport_bottom = self.widget.view.scroll_top + sticky_nodes_height;
            if (sticky_viewport_bottom <= source_node_top + source_range.start) return null;

            const height = self.getStickyScrollNodeHeight(source_range, sticky_nodes_height);
            const source_node_partially_visible =
                sticky_viewport_bottom + height < source_node_top + source_range.end;

            const render_count = next_node.render_node_count;
            if (render_count == 0) return null;
            const range = NodeRange{
                .start_index = index,
                .end_index = index + render_count - 1,
            };
            return self.createStickyScrollNode(
                next_node,
                range,
                sticky_nodes_height,
                height,
                source_range.end,
                source_node_partially_visible,
                source_range.sticky_node_height != null,
            );
        }

        fn getStickyScrollNodeSourceRange(
            self: *AbstractTreeForModel(T, Model),
            node: *const Node,
        ) ?StickyScrollNodeSourceRange {
            const default_range = StickyScrollNodeSourceRange{
                .start = 0,
                .end = self.getNodeHeight(node),
            };
            const provider = self.options.sticky_scroll_node_source_range_provider orelse return default_range;
            const element = node.element orelse return default_range;
            var value = element;
            return provider.get(provider.context, @ptrCast(&value), default_range);
        }

        fn getStickyScrollNodeHeight(
            self: *AbstractTreeForModel(T, Model),
            source_range: StickyScrollNodeSourceRange,
            current_sticky_nodes_height: f64,
        ) f64 {
            const height = self.clampNodeHeight(
                source_range.sticky_node_height orelse (source_range.end - source_range.start),
            );
            if (!source_range.estimated) return height;

            const available = @max(
                1,
                self.widget.view.viewport_height * 0.4 - current_sticky_nodes_height,
            );
            return @min(height, available);
        }

        fn getNodeHeight(self: *AbstractTreeForModel(T, Model), node: *const Node) f64 {
            return self.widget.view.delegate.height(@ptrCast(node));
        }

        fn clampNodeHeight(self: *AbstractTreeForModel(T, Model), height: f64) f64 {
            const max = self.options.sticky_scroll_max_node_height orelse return height;
            return @min(height, max);
        }

        fn createStickyScrollNode(
            self: *AbstractTreeForModel(T, Model),
            node: *Node,
            range: NodeRange,
            current_sticky_nodes_height: f64,
            height: f64,
            source_node_end: f64,
            source_node_partially_visible: bool,
            has_explicit_height: bool,
        ) StickyNode {
            return .{
                .node = node,
                .position = self.calculateStickyNodePosition(range.end_index, current_sticky_nodes_height, height),
                .height = height,
                .start_index = range.start_index,
                .end_index = range.end_index,
                .source_node_end = source_node_end,
                .source_node_partially_visible = source_node_partially_visible,
                .has_explicit_height = has_explicit_height,
            };
        }

        fn getNodeIndex(self: *const AbstractTreeForModel(T, Model), node: *const Node) ?usize {
            for (self.rendered.items, 0..) |candidate, index| {
                if (candidate == node) return index;
            }
            return null;
        }

        fn getNodeRange(self: *const AbstractTreeForModel(T, Model), node: *const Node) ?NodeRange {
            const start_index = self.getNodeIndex(node) orelse return null;
            const render_count = node.render_node_count;
            if (render_count == 0) return null;
            return .{
                .start_index = start_index,
                .end_index = start_index + render_count - 1,
            };
        }

        fn getAncestorUnderPrevious(
            self: *const AbstractTreeForModel(T, Model),
            node: *const Node,
            previous: ?*const Node,
        ) ?*Node {
            var current: *Node = @constCast(node);
            var parent = self.getParentNode(current);
            while (parent) |value| {
                if (previous) |expected| {
                    if (expected == value) return current;
                }
                current = value;
                parent = self.getParentNode(current);
            }
            if (previous == null) return current;
            return null;
        }

        fn getParentNode(self: *const AbstractTreeForModel(T, Model), node: *Node) ?*Node {
            _ = self;
            const parent = node.parent orelse return null;
            // The virtual model root has no element and is never a sticky row.
            // Upstream's object model exposes it as the null element.
            if (parent.parent == null) return null;
            return parent;
        }

        fn nodeIsUncollapsedParent(self: *const AbstractTreeForModel(T, Model), node: *const Node) bool {
            _ = self;
            return node.render_node_count > 1;
        }

        fn calculateStickyNodePosition(
            self: *AbstractTreeForModel(T, Model),
            last_descendant_index: usize,
            sticky_row_position_top: f64,
            sticky_node_height: f64,
        ) f64 {
            const last_child_height = self.widget.view.delegate.height(@ptrCast(self.rendered.items[last_descendant_index]));
            const bottom_of_last_child =
                self.widget.view.range_map.positionAt(@intCast(last_descendant_index)) +
                last_child_height - self.widget.view.scroll_top;

            if (sticky_row_position_top + sticky_node_height > bottom_of_last_child and
                sticky_row_position_top <= bottom_of_last_child)
            {
                return bottom_of_last_child - sticky_node_height;
            }

            return sticky_row_position_top;
        }

        fn constrainStickyNodes(self: *AbstractTreeForModel(T, Model)) !void {
            if (self.sticky_nodes.items.len == 0) return;

            const maximum_sticky_widget_height = self.widget.view.viewport_height * 0.4;
            const last = self.sticky_nodes.items[self.sticky_nodes.items.len - 1];
            if (self.sticky_nodes.items.len <= self.options.sticky_scroll_max_item_count and
                last.position + last.height <= maximum_sticky_widget_height)
            {
                return;
            }

            if (self.sticky_delegate) |delegate| {
                self.sticky_constrained.clearRetainingCapacity();
                try delegate.constrain(
                    delegate.context,
                    self.allocator,
                    self.sticky_nodes.items,
                    self.options.sticky_scroll_max_item_count,
                    maximum_sticky_widget_height,
                    &self.sticky_constrained,
                );
                self.sticky_nodes.clearRetainingCapacity();
                try self.sticky_nodes.appendSlice(self.allocator, self.sticky_constrained.items);
            } else {
                // Port of `DefaultStickyScrollDelegate`.
                var keep: usize = self.sticky_nodes.items.len;
                for (self.sticky_nodes.items, 0..) |sticky, index| {
                    const bottom = sticky.position + sticky.height;
                    if (bottom > maximum_sticky_widget_height or
                        index >= self.options.sticky_scroll_max_item_count)
                    {
                        keep = index;
                        break;
                    }
                }
                self.sticky_nodes.shrinkRetainingCapacity(keep);
            }

            if (self.sticky_nodes.items.len == 0) return;
            const constrained_last = self.sticky_nodes.items[self.sticky_nodes.items.len - 1];
            if (self.sticky_nodes.items.len > self.options.sticky_scroll_max_item_count or
                constrained_last.position + constrained_last.height > maximum_sticky_widget_height)
            {
                // Upstream throws when a delegate violates the sticky
                // constraints; keep the failure typed and hide the widget.
                return error.StickyScrollDelegateViolation;
            }
        }

        /// Port of `StickyScrollController.nodePositionTopBelowWidget`: the
        /// number of rows hidden by the sticky widget above `node`.
        pub fn nodePositionTopBelowWidget(self: *AbstractTreeForModel(T, Model), node: *const Node) f64 {
            var widget_height: f64 = 0;
            var ancestor_count: usize = 0;
            var current = self.getParentNode(@constCast(node));
            while (current) |ancestor| {
                if (ancestor_count >= self.options.sticky_scroll_max_item_count) break;
                if (self.getStickyScrollNodeSourceRange(ancestor)) |source_range| {
                    widget_height += self.getStickyScrollNodeHeight(source_range, widget_height);
                }
                ancestor_count += 1;
                current = self.getParentNode(ancestor);
            }
            return widget_height;
        }

        fn lastStickyNodePartiallyVisible(self: *const AbstractTreeForModel(T, Model)) bool {
            const sticky_count = self.sticky_nodes.items.len;
            if (sticky_count == 0) return false;
            const last = self.sticky_nodes.items[sticky_count - 1];
            if (sticky_count == 1) return last.position != 0;
            const second_last = self.sticky_nodes.items[sticky_count - 2];
            return second_last.position + second_last.height != last.position;
        }

        fn setStickyFocusedElement(self: *AbstractTreeForModel(T, Model), sticky_index: usize) void {
            if (sticky_index >= self.sticky_nodes.items.len) return;
            self.sticky_focused_index = sticky_index;
            self.setStickyScrollFocused(true);

            if (sticky_index + 1 == self.sticky_nodes.items.len and self.lastStickyNodePartiallyVisible()) {
                const last = self.sticky_nodes.items[sticky_index];
                self.scrollNodeUnderWidget(last.end_index + 1);
            }
        }

        fn scrollNodeUnderWidget(self: *AbstractTreeForModel(T, Model), node_index: usize) void {
            const sticky_count = self.sticky_nodes.items.len;
            if (sticky_count == 0) return;
            if (node_index >= self.rendered.items.len) return;
            const last = self.sticky_nodes.items[sticky_count - 1];
            const second_last: ?StickyNode = if (sticky_count > 1) self.sticky_nodes.items[sticky_count - 2] else null;

            const element_scroll_top = self.widget.view.range_map.positionAt(@intCast(node_index));
            const element_target_view_top = if (second_last) |value|
                value.position + value.height + last.height
            else
                last.height;
            self.widget.view.setScrollTop(element_scroll_top - element_target_view_top);
        }

        fn moveStickyFocusIntoTree(self: *AbstractTreeForModel(T, Model)) void {
            const sticky_count = self.sticky_nodes.items.len;
            if (sticky_count == 0) return;
            const last = self.sticky_nodes.items[sticky_count - 1];
            // Upstream `onKeyDown`: move into the first child of the last
            // sticky node (startIndex + 1), not past its whole subtree.
            const node_index = last.start_index + 1;
            if (node_index >= self.rendered.items.len) return;
            self.clearStickyScrollFocus();
            self.widget.setSelection(node_index);
            self.focus_index = node_index;
            self.syncTraitsFromRendered();
            self.scrollNodeUnderWidget(node_index);
        }

        /// Port of `revealFocusedStickyScroll`: focus/select the sticky node in
        /// the tree, optionally collapsing it (`list.stickyScroll.collapse`).
        fn revealFocusedSticky(self: *AbstractTreeForModel(T, Model), collapse: bool) void {
            const node = self.stickyScrollFocus() orelse return;
            self.setSelectionNode(@constCast(node));
            self.widget.setFocus(true);
            self.clearStickyScrollFocus();
            if (!collapse) return;

            const element = node.element orelse return;
            _ = self.model.setCollapsedElement(element, true, false) catch return;
            self.refresh() catch {};
        }

        const StickyScrollAction = enum { focus, collapse, select };

        fn revealFocusedStickyScroll(self: *AbstractTreeForModel(T, Model), action: StickyScrollAction) void {
            const node = self.stickyScrollFocus() orelse return;
            const index = self.getNodeIndex(node) orelse return;
            self.focus_index = index;
            self.widget.setFocus(true);
            self.clearStickyScrollFocus();
            self.syncTraitsFromRendered();
            switch (action) {
                .focus => {},
                .select => self.setSelectionIndices(&.{index}),
                .collapse => {
                    const element = node.element orelse return;
                    _ = self.model.setCollapsedElement(element, true, false) catch return;
                    self.refresh() catch {};
                },
            }
        }

        pub fn stickyScrollCollapseFocused(self: *AbstractTreeForModel(T, Model)) void {
            self.revealFocusedStickyScroll(.collapse);
        }

        pub fn stickyScrollSelectFocused(self: *AbstractTreeForModel(T, Model)) void {
            self.revealFocusedStickyScroll(.select);
        }

        pub fn stickyScrollToggleExpandFocused(self: *AbstractTreeForModel(T, Model)) void {
            self.revealFocusedStickyScroll(.focus);
        }

        fn onStickyScrollKey(self: *AbstractTreeForModel(T, Model), event: *const ui.KeyEvent) bool {
            self.updateStickyScroll();
            if (self.sticky_nodes.items.len == 0) {
                self.clearStickyScrollFocus();
                return false;
            }

            const sticky_count = self.sticky_nodes.items.len;
            const current = self.sticky_focused_index orelse 0;
            switch (event.key) {
                .up => {
                    self.setStickyFocusedElement(current -| 1);
                    return true;
                },
                .down, .right => {
                    if (current >= sticky_count - 1) {
                        self.moveStickyFocusIntoTree();
                    } else {
                        self.setStickyFocusedElement(current + 1);
                    }
                    return true;
                },
                // `list.stickyScroll.collapse` (higher priority than
                // list.collapse while the sticky widget is focused).
                .left => {
                    self.revealFocusedSticky(true);
                    return true;
                },
                // `list.stickyScrollselect` / `list.stickyScrolltoggleExpand`:
                // reveal the sticky node in the tree.
                .enter => {
                    self.revealFocusedSticky(false);
                    return true;
                },
                .char => |ch| {
                    if (ch == ' ') {
                        self.revealFocusedSticky(false);
                        return true;
                    }
                },
                // Terminal adaptation: upstream leaves the widget with Tab.
                .tab, .backtab, .escape => {
                    self.clearStickyScrollFocus();
                    return true;
                },
                else => {},
            }
            return false;
        }

        pub fn setFocus(self: *AbstractTreeForModel(T, Model), focus: bool) void {
            if (!focus) self.clearStickyScrollFocus();
            self.widget.setFocus(focus);
        }

        pub fn focused(self: *const AbstractTreeForModel(T, Model)) bool {
            return self.widget.focused;
        }

        pub fn count(self: *const AbstractTreeForModel(T, Model)) usize {
            return self.widget.count();
        }

        pub fn selection(self: *AbstractTreeForModel(T, Model)) ?*Node {
            const index = self.widget.selection() orelse return null;
            if (index >= self.rendered.items.len) return null;
            return self.rendered.items[index];
        }

        /// Port of `AbstractTree.getSelection`: the selected elements in
        /// trait order. The slice is owned by the view and replaced by the
        /// next call.
        pub fn getSelection(self: *AbstractTreeForModel(T, Model)) []const T {
            self.selection_buffer.clearRetainingCapacity();
            for (self.widget.getSelection()) |index| {
                if (index >= self.rendered.items.len) continue;
                const element = self.rendered.items[index].element orelse continue;
                self.selection_buffer.append(element) catch break;
            }
            return self.selection_buffer.items;
        }

        /// Terminal focus/selection snapshot for listSelectionNavigation's
        /// `updateFocus`. The port tracks a single focus row.
        pub fn focusIndex(self: *const AbstractTreeForModel(T, Model)) ?usize {
            return self.focus_index;
        }

        /// Upstream `updateFocus` copies the new focus indices into selection.
        /// Tree owners use the same index-based path as WorkbenchList.
        pub fn setSelectionIndices(self: *AbstractTreeForModel(T, Model), indexes: []const usize) void {
            self.widget.selectOnlyArray(indexes);
            self.syncTraitsFromRendered();
        }

        /// Port of the tree branch of upstream `list.selectAll`: select the
        /// visible subtree of the focused/selected scope, then include the
        /// scope itself when the old selection already covered exactly that
        /// subtree.
        pub fn selectAll(self: *AbstractTreeForModel(T, Model)) void {
            const selected = self.widget.getSelection();
            const selection_len = selected.len;
            var start_node: ?*Node = null;
            if (self.focus_index) |focus_index| {
                if (focus_index < self.rendered.items.len and
                    (selection_len == 0 or std.mem.indexOfScalar(usize, selected, focus_index) == null))
                {
                    start_node = self.rendered.items[focus_index];
                }
            }
            if (start_node == null and selection_len > 0 and selected[0] < self.rendered.items.len) {
                start_node = self.rendered.items[selected[0]];
            }

            var scope: ?*Node = null;
            var traversal_root: ?*Node = null;
            if (start_node) |node| {
                if (node.parent) |parent| {
                    traversal_root = parent;
                    if (parent.parent != null) scope = parent;
                }
            }
            const root = traversal_root orelse self.model.getNode(null) catch return;
            var next: std.array_list.Managed(usize) = .init(self.allocator);
            defer next.deinit();
            self.appendSelectAllNodes(root, &next);
            if (scope) |parent| {
                if (selection_len == next.items.len) {
                    if (self.getNodeIndex(parent)) |index| {
                        next.insert(0, index) catch {};
                    }
                }
            }
            self.setSelectionIndices(next.items);
        }

        fn appendSelectAllNodes(
            self: *AbstractTreeForModel(T, Model),
            node: *Node,
            out: *std.array_list.Managed(usize),
        ) void {
            for (node.children.items) |child| {
                if (!child.visible) continue;
                const index = self.getNodeIndex(child) orelse continue;
                out.append(index) catch continue;
                if (!child.collapsed) self.appendSelectAllNodes(child, out);
            }
        }

        /// Port of `list.focusParent`: move the single focus trait to the
        /// current row's parent without changing selection.
        pub fn focusParent(self: *AbstractTreeForModel(T, Model)) void {
            const node = self.focusedNode() orelse return;
            const parent = node.parent orelse return;
            if (parent.parent == null) return;
            const index = self.getNodeIndex(parent) orelse return;
            self.focus_index = index;
            self.syncTraitsFromRendered();
        }

        pub fn collapseAll(self: *AbstractTreeForModel(T, Model)) void {
            const root = self.model.getNode(null) catch return;
            for (root.children.items) |child| {
                const element = child.element orelse continue;
                if (@hasDecl(Model, "setCollapsedElement")) {
                    _ = self.model.setCollapsedElement(element, true, true) catch {};
                } else {
                    _ = self.model.setCollapsed(element, true, true) catch {};
                }
            }
            self.refresh() catch {};
        }

        pub fn collapseAllToFocus(self: *AbstractTreeForModel(T, Model)) void {
            const focus_index = self.focus_index orelse return;
            if (focus_index >= self.rendered.items.len) return;
            const node = self.rendered.items[focus_index];
            if (node.element) |element| {
                if (@hasDecl(Model, "setCollapsedElement")) {
                    _ = self.model.setCollapsedElement(element, true, true) catch {};
                } else {
                    _ = self.model.setCollapsed(element, true, true) catch {};
                }
                self.refresh() catch {};
            }
            const index = self.getNodeIndex(node) orelse return;
            self.focus_index = index;
            self.setSelectionIndices(&.{index});
            self.widget.anchor = index;
        }

        /// Port of `AbstractTree.setSelection(elements)`. Elements that are
        /// not in the rendered projection are ignored instead of throwing a
        /// model error, matching the terminal tree's forgiving lookups.
        pub fn setSelection(self: *AbstractTreeForModel(T, Model), elements: []const T) void {
            var indexes: std.array_list.Managed(usize) = .init(self.allocator);
            defer indexes.deinit();
            indexes.ensureTotalCapacity(elements.len) catch return;
            for (elements) |element| {
                for (self.rendered.items, 0..) |node, index| {
                    if (node.element) |candidate| {
                        if (std.meta.eql(candidate, element)) {
                            indexes.appendAssumeCapacity(index);
                            break;
                        }
                    }
                }
            }
            self.widget.selectOnlyArray(indexes.items);
            self.syncTraitsFromRendered();
        }

        /// Port of the `list.clear` selection/focus behavior for the tree
        /// widget's separate selection and focus rows.
        pub fn clearSelection(self: *AbstractTreeForModel(T, Model), use_selection_navigation: bool) void {
            const had_multiple = self.widget.getSelection().len > 1;
            self.widget.clearSelectionWithFocus(use_selection_navigation, self.focus_index);
            if (!had_multiple) self.focus_index = null;
            self.syncTraitsFromRendered();
        }

        /// Records the elements currently carrying the selection and focus
        /// traits, the terminal counterpart of the node references kept by
        /// upstream's `Trait`.
        fn syncTraitsFromRendered(self: *AbstractTreeForModel(T, Model)) void {
            self.selection_traits.clearRetainingCapacity();
            for (self.widget.getSelection()) |index| {
                if (index >= self.rendered.items.len) continue;
                const element = self.rendered.items[index].element orelse continue;
                self.selection_traits.append(element) catch break;
            }
            if (self.focus_index) |index| {
                self.focus_trait = if (index < self.rendered.items.len) self.rendered.items[index].element else null;
                self.widget.setFocusIndices(&.{index});
            } else {
                self.focus_trait = null;
                self.widget.setFocusIndices(&.{});
            }
            self.syncFindDecorations();
        }

        /// Port of the identity lookup used by upstream `Trait.onDidModelSplice`.
        fn traitRenderedIndex(
            self: *const AbstractTreeForModel(T, Model),
            identity: tree_mod.IdentityProvider(T),
            element: T,
        ) ?usize {
            const id = identity.get_id(identity.context, element);
            for (self.rendered.items, 0..) |node, index| {
                const candidate = node.element orelse continue;
                if (std.mem.eql(u8, id, identity.get_id(identity.context, candidate))) return index;
            }
            return null;
        }

        pub fn setSelectionNode(self: *AbstractTreeForModel(T, Model), node: ?*Node) void {
            if (node) |value| {
                for (self.rendered.items, 0..) |candidate, index| {
                    if (candidate == value) {
                        self.focus_index = index;
                        self.widget.setSelectionWithPadding(index, self.selectionPadding(value));
                        self.syncTraitsFromRendered();
                        return;
                    }
                }
            }
            self.focus_index = null;
            self.widget.setSelection(null);
            self.syncTraitsFromRendered();
        }

        /// Restores a selection without revealing it, used by model splices
        /// (`refresh`) and Explorer child updates. Upstream splices preserve
        /// the viewport; only explicit reveal/selection calls scroll.
        pub fn setSelectionNodeNoReveal(self: *AbstractTreeForModel(T, Model), node: ?*Node) void {
            if (node) |value| {
                for (self.rendered.items, 0..) |candidate, index| {
                    if (candidate == value) {
                        self.focus_index = index;
                        self.widget.selectOnly(index);
                        self.syncTraitsFromRendered();
                        return;
                    }
                }
            }
            self.focus_index = null;
            self.widget.selectOnly(null);
            self.syncTraitsFromRendered();
        }

        pub fn focusedNode(self: *AbstractTreeForModel(T, Model)) ?*Node {
            const index = self.focus_index orelse return null;
            if (index >= self.rendered.items.len) return null;
            return self.rendered.items[index];
        }

        pub fn focusedElement(self: *AbstractTreeForModel(T, Model)) ?T {
            const node = self.focusedNode() orelse return null;
            return node.element;
        }

        /// Port of the single-element case of upstream `setFocus(elements)`.
        /// Selection and focus are separate single rows; this does not modify
        /// the selection.
        pub fn setFocusNode(self: *AbstractTreeForModel(T, Model), node: ?*Node) void {
            if (node) |value| {
                for (self.rendered.items, 0..) |candidate, index| {
                    if (candidate == value) {
                        self.focus_index = index;
                        self.syncTraitsFromRendered();
                        return;
                    }
                }
            }
            self.focus_index = null;
            self.syncTraitsFromRendered();
        }

        pub fn getViewState(self: *AbstractTreeForModel(T, Model), identity: @import("tree.zig").IdentityProvider(T)) !AbstractTreeViewState {
            var state = AbstractTreeViewState.init(self.allocator);
            errdefer state.deinit();
            const a = state.arena.allocator();
            state.scroll_top = self.widget.view.scroll_top;
            if (self.selectedElement()) |selected| {
                state.selection = try a.dupe(u8, identity.get_id(identity.context, selected));
            }
            if (self.focusedElement()) |focused_element| {
                state.focus = try a.dupe(u8, identity.get_id(identity.context, focused_element));
            }
            const root = try self.model.getNode(null);
            for (root.children.items) |child| {
                try collectViewStateNode(child, identity, a, &state);
            }
            return state;
        }

        fn collectViewStateNode(
            node: *Node,
            identity: @import("tree.zig").IdentityProvider(T),
            a: std.mem.Allocator,
            state: *AbstractTreeViewState,
        ) !void {
            if (node.collapsible) if (node.element) |element| {
                try state.expanded.put(a, try a.dupe(u8, identity.get_id(identity.context, element)), !node.collapsed);
            };
            for (node.children.items) |child| {
                try collectViewStateNode(child, identity, a, state);
            }
        }

        /// Restore a state after replacing the tree input. The identity map
        /// refers to elements rather than stale list indexes/node addresses.
        pub fn restoreViewState(self: *AbstractTreeForModel(T, Model), identity: @import("tree.zig").IdentityProvider(T), state: *const AbstractTreeViewState) !void {
            const root = try self.model.getNode(null);
            for (root.children.items) |child| {
                try self.restoreViewStateNode(child, identity, state);
            }
            try self.refresh();
            self.setSelectionNodeNoReveal(self.findRenderedById(identity, state.selection));
            self.setFocusNode(self.findRenderedById(identity, state.focus));
            self.widget.view.setScrollTop(state.scroll_top);
        }

        fn findRenderedById(
            self: *AbstractTreeForModel(T, Model),
            identity: @import("tree.zig").IdentityProvider(T),
            id: ?[]const u8,
        ) ?*Node {
            const wanted = id orelse return null;
            for (self.rendered.items) |node| {
                if (node.element) |element| {
                    if (std.mem.eql(u8, wanted, identity.get_id(identity.context, element))) return node;
                }
            }
            return null;
        }

        fn restoreViewStateNode(
            self: *AbstractTreeForModel(T, Model),
            node: *Node,
            identity: @import("tree.zig").IdentityProvider(T),
            state: *const AbstractTreeViewState,
        ) !void {
            if (node.collapsible) if (node.element) |element| {
                if (state.expanded.get(identity.get_id(identity.context, element))) |expanded| {
                    if (node.collapsed == expanded) _ = try self.model.setCollapsedElement(element, !expanded, false);
                }
            };
            for (node.children.items) |child| {
                try self.restoreViewStateNode(child, identity, state);
            }
        }

        /// Rows hidden by the sticky widget above `node`, applied when
        /// revealing a selection so the revealed row is not pinned underneath
        /// the sticky headers (upstream `view.reveal(index, top, paddingTop)`).
        fn selectionPadding(self: *AbstractTreeForModel(T, Model), node: *const Node) f64 {
            if (!self.options.enable_sticky_scroll) return 0;
            return self.nodePositionTopBelowWidget(node);
        }

        pub fn setFindLabelProvider(
            self: *AbstractTreeForModel(T, Model),
            context: *anyopaque,
            provider: *const fn (context: *anyopaque, element: *const anyopaque) []const u8,
        ) void {
            self.find_label_context = context;
            self.find_label_provider = provider;
            self.refresh() catch {};
        }

        pub fn findWidgetEnabled(self: *const AbstractTreeForModel(T, Model)) bool {
            return self.find_label_provider != null;
        }

        pub fn isFindOpen(self: *const AbstractTreeForModel(T, Model)) bool {
            return self.find_open;
        }

        fn findLabelMatches(self: *const AbstractTreeForModel(T, Model), label: []const u8) bool {
            const pattern = self.find_pattern.items;
            if (pattern.len == 0) return true;
            if (pattern.len > label.len) return false;
            if (self.find_match_type == .contiguous) {
                var index: usize = 0;
                while (index + pattern.len <= label.len) : (index += 1) {
                    var matched = true;
                    for (pattern, 0..) |ch, offset| {
                        if (std.ascii.toLower(label[index + offset]) != std.ascii.toLower(ch)) {
                            matched = false;
                            break;
                        }
                    }
                    if (matched) return true;
                }
                return false;
            }
            var pattern_index: usize = 0;
            for (label) |ch| {
                if (pattern_index < pattern.len and std.ascii.toLower(ch) == std.ascii.toLower(pattern[pattern_index])) {
                    pattern_index += 1;
                }
            }
            return pattern_index == pattern.len;
        }

        fn findNodeMatches(self: *const AbstractTreeForModel(T, Model), node: *const Node) bool {
            const element = node.element orelse return false;
            return self.findElementMatches(element);
        }

        fn findElementMatches(self: *const AbstractTreeForModel(T, Model), value: anytype) bool {
            switch (@typeInfo(@TypeOf(value))) {
                .optional => {
                    if (value) |inner| return self.findElementMatches(inner);
                    return false;
                },
                .pointer => |pointer| {
                    const Child = pointer.child;
                    if (@hasField(Child, "elements")) {
                        for (value.elements) |segment| {
                            if (self.findElementMatches(segment)) return true;
                        }
                        return false;
                    }
                    if (@hasField(Child, "element") and @hasField(Child, "has_children")) {
                        if (value.element) |inner| return self.findElementMatches(inner);
                        return false;
                    }
                    const provider = self.find_label_provider orelse return false;
                    return self.findLabelMatches(provider(self.find_label_context.?, @ptrCast(value)));
                },
                .@"struct" => {
                    if (@hasField(@TypeOf(value), "elements")) {
                        for (value.elements) |segment| {
                            if (self.findElementMatches(segment)) return true;
                        }
                    }
                    return false;
                },
                else => return false,
            }
        }

        fn applyFindProjection(self: *AbstractTreeForModel(T, Model)) !void {
            self.find_match_rows.clearRetainingCapacity();
            self.find_match_count = 0;
            self.find_total_count = self.rendered.items.len;
            if (self.find_label_provider == null) return;
            if (self.find_pattern.items.len == 0) {
                self.find_match_count = self.find_total_count;
                return;
            }

            var matches: std.ArrayList(usize) = .empty;
            defer matches.deinit(self.allocator);
            for (self.rendered.items, 0..) |node, index| {
                if (self.findNodeMatches(node)) try matches.append(self.allocator, index);
            }
            self.find_match_count = matches.items.len;
            if (self.find_mode != .filter) {
                for (matches.items) |index| try self.find_match_rows.append(self.allocator, index);
                return;
            }

            var keep = std.AutoHashMap(*const Node, void).init(self.allocator);
            defer keep.deinit();
            for (matches.items) |index| {
                var current: *const Node = self.rendered.items[index];
                while (true) {
                    try keep.put(current, {});
                    current = current.parent orelse break;
                }
            }
            var write: usize = 0;
            for (self.rendered.items) |node| {
                if (!keep.contains(node)) continue;
                self.rendered.items[write] = node;
                write += 1;
            }
            self.rendered.items.len = write;
            self.find_match_rows.clearRetainingCapacity();
            for (self.rendered.items, 0..) |node, index| {
                if (self.findNodeMatches(node)) try self.find_match_rows.append(self.allocator, index);
            }
        }

        fn syncFindDecorations(self: *AbstractTreeForModel(T, Model)) void {
            const highlight = self.find_mode == .highlight and self.find_pattern.items.len > 0;
            self.widget.view.find_matches = if (highlight) self.find_match_rows.items else &.{};
            self.widget.view.find_current = if (highlight) self.focus_index else null;
            // FindController.render follows projection and focus changes.
            // The terminal also shows the focused match ordinal.
            if (self.find_open) self.on_did_render_find.fire({}) catch {};
        }

        fn focusFirstFindMatch(self: *AbstractTreeForModel(T, Model)) void {
            if (self.find_pattern.items.len == 0) return;
            for (self.rendered.items) |node| {
                if (!self.findNodeMatches(node)) continue;
                self.setSelectionNode(node);
                return;
            }
        }

        /// Moves the focus to the next (or previous) match in the current
        /// find projection, wrapping once. Mirrors `FindController` calling
        /// the tree's focusNext with a filter-data predicate.
        pub fn findNext(self: *AbstractTreeForModel(T, Model), reverse: bool) bool {
            if (self.find_pattern.items.len == 0 or self.find_match_rows.items.len == 0) return false;
            const rows = self.find_match_rows.items;
            var target = rows[0];
            if (self.focus_index) |focus| {
                if (reverse) {
                    target = rows[rows.len - 1];
                    for (rows) |row| {
                        if (row >= focus) break;
                        target = row;
                    }
                } else {
                    target = rows[0];
                    for (rows) |row| {
                        if (row > focus) {
                            target = row;
                            break;
                        }
                    }
                }
            } else if (reverse) {
                target = rows[rows.len - 1];
            }
            if (target >= self.rendered.items.len) return false;
            self.setSelectionNode(self.rendered.items[target]);
            return true;
        }

        /// 1-based position of the focused match, or zero when focus is not
        /// on a match. Used by the terminal find input status.
        pub fn currentFindMatch(self: *const AbstractTreeForModel(T, Model)) usize {
            const focus = self.focus_index orelse return 0;
            for (self.find_match_rows.items, 0..) |row, index| {
                if (row == focus) return index + 1;
            }
            return 0;
        }

        pub fn setFindPattern(self: *AbstractTreeForModel(T, Model), pattern: []const u8) !void {
            self.find_pattern.clearRetainingCapacity();
            try self.find_pattern.appendSlice(pattern);
            // AbstractFindController.onDidChangeValue publishes the new
            // value before the filter is applied and focus moves.
            try self.on_did_change_find_pattern.fire(self.find_pattern.items);
            try self.refresh();
            self.focusFirstFindMatch();
        }

        pub fn setFindMode(self: *AbstractTreeForModel(T, Model), mode: TreeFindMode) void {
            if (self.find_mode == mode) return;
            self.find_mode = mode;
            self.refresh() catch {};
        }

        pub fn setFindMatchType(self: *AbstractTreeForModel(T, Model), match_type: TreeFindMatchType) void {
            if (self.find_match_type == match_type) return;
            self.find_match_type = match_type;
            self.refresh() catch {};
        }

        pub fn toggleFindMode(self: *AbstractTreeForModel(T, Model)) void {
            self.setFindMode(if (self.find_mode == .filter) .highlight else .filter);
        }

        pub fn toggleFindMatchType(self: *AbstractTreeForModel(T, Model)) void {
            self.setFindMatchType(if (self.find_match_type == .contiguous) .fuzzy else .contiguous);
        }

        pub fn openFind(self: *AbstractTreeForModel(T, Model)) void {
            if (self.find_open or !self.findWidgetEnabled()) return;
            self.find_open = true;
            if (self.find_previous_pattern.items.len > 0) {
                self.setFindPattern(self.find_previous_pattern.items) catch {};
            }
            self.on_did_change_find_open_state.fire(self.find_open) catch {};
        }

        pub fn closeFind(self: *AbstractTreeForModel(T, Model)) void {
            if (!self.find_open) return;
            self.find_previous_pattern.clearRetainingCapacity();
            self.find_previous_pattern.appendSlice(self.find_pattern.items) catch {};
            self.setFindPattern("") catch {};
            self.find_open = false;
            self.on_did_change_find_open_state.fire(self.find_open) catch {};
        }

        fn findAccessIsOpen(context: *anyopaque) bool {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.isFindOpen();
        }

        fn findAccessOpen(context: *anyopaque) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.openFind();
        }

        fn findAccessClose(context: *anyopaque) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.closeFind();
        }

        fn findAccessToggleMode(context: *anyopaque) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.toggleFindMode();
        }

        fn findAccessToggleMatchType(context: *anyopaque) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.toggleFindMatchType();
        }

        fn findAccessSetMode(context: *anyopaque, mode: TreeFindMode) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.setFindMode(mode);
        }

        fn findAccessSetMatchType(context: *anyopaque, match_type: TreeFindMatchType) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            self.setFindMatchType(match_type);
        }

        fn findAccessGetMode(context: *anyopaque) TreeFindMode {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.find_mode;
        }

        fn findAccessGetMatchType(context: *anyopaque) TreeFindMatchType {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.find_match_type;
        }

        fn findAccessGetPattern(context: *anyopaque) []const u8 {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.find_pattern.items;
        }

        fn findAccessSetPattern(context: *anyopaque, pattern: []const u8) anyerror!void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            try self.setFindPattern(pattern);
        }

        fn findAccessFindNext(context: *anyopaque, reverse: bool) bool {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.findNext(reverse);
        }

        fn findAccessGetMatchCount(context: *anyopaque) usize {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.find_match_count;
        }

        fn findAccessGetTotalCount(context: *anyopaque) usize {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.find_total_count;
        }

        fn findAccessGetCurrentMatch(context: *anyopaque) usize {
            const self: *const AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context));
            return self.currentFindMatch();
        }

        pub fn treeFindAccess(self: *AbstractTreeForModel(T, Model)) TreeFindAccess {
            return .{
                .context = self,
                .is_open = findAccessIsOpen,
                .on_did_change_find_open_state = &self.on_did_change_find_open_state,
                .on_did_change_find_pattern = &self.on_did_change_find_pattern,
                .on_did_render_find = &self.on_did_render_find,
                .open = findAccessOpen,
                .close = findAccessClose,
                .toggle_mode = findAccessToggleMode,
                .toggle_match_type = findAccessToggleMatchType,
                .set_mode = findAccessSetMode,
                .set_match_type = findAccessSetMatchType,
                .get_mode = findAccessGetMode,
                .get_match_type = findAccessGetMatchType,
                .get_pattern = findAccessGetPattern,
                .set_pattern = findAccessSetPattern,
                .find_next = findAccessFindNext,
                .get_match_count = findAccessGetMatchCount,
                .get_total_count = findAccessGetTotalCount,
                .get_current_match = findAccessGetCurrentMatch,
            };
        }

        /// Rebuilds the rendered row projection after a model mutation.
        ///
        /// With an identity provider the focus and selection traits follow
        /// their elements by `getId`, like upstream `Trait.onDidModelSplice`;
        /// otherwise the selected row index is preserved. The compressible
        /// model rebuilds its nodes, so a node pointer captured before the
        /// splice may dangle; upstream lists preserve their selection across a
        /// splice and never scroll because of one.
        pub fn refresh(self: *AbstractTreeForModel(T, Model)) !void {
            self.invalidateStickyScroll();
            var selected_indexes: std.array_list.Managed(usize) = .init(self.allocator);
            defer selected_indexes.deinit();
            try selected_indexes.appendSlice(self.widget.getSelection());
            const focused_index = self.focus_index;
            const previous_focus_trait = self.focus_trait;
            self.rendered.clearRetainingCapacity();
            try self.model.collectRendered(&self.rendered);
            try self.applyFindProjection();

            // `*Node` and `list.Element` (`*const anyopaque`) share pointer size
            // and alignment, so pass the rendered slice directly without copying.
            const elements: []const list.Element = @as([*]const list.Element, @ptrCast(self.rendered.items.ptr))[0..self.rendered.items.len];

            const old_count = self.widget.count();
            if (old_count == elements.len) {
                try self.widget.replaceAll(elements);
            } else {
                try self.widget.splice(0, old_count, elements);
            }

            const new_count = self.widget.count();
            var next_selection: std.array_list.Managed(usize) = .init(self.allocator);
            defer next_selection.deinit();
            if (self.identity_provider) |identity| {
                for (self.selection_traits.items) |element| {
                    if (self.traitRenderedIndex(identity, element)) |index| {
                        if (std.mem.indexOfScalar(usize, next_selection.items, index) == null) {
                            try next_selection.append(index);
                        }
                    }
                }
            }
            if (next_selection.items.len == 0) {
                if (selected_indexes.items.len > 0) {
                    if (new_count > 0) {
                        for (selected_indexes.items) |index| {
                            const mapped = @min(index, new_count - 1);
                            if (std.mem.indexOfScalar(usize, next_selection.items, mapped) == null) {
                                try next_selection.append(mapped);
                            }
                        }
                    }
                } else if (new_count > 0) {
                    try next_selection.append(0);
                }
            }
            self.widget.selectOnlyArray(next_selection.items);

            const new_selection = self.widget.selection();
            var focus_from_trait = false;
            if (self.identity_provider) |identity| {
                if (previous_focus_trait) |element| {
                    if (self.traitRenderedIndex(identity, element)) |index| {
                        self.focus_index = index;
                        focus_from_trait = true;
                    }
                }
            }
            if (!focus_from_trait) {
                if (new_count == 0) {
                    self.focus_index = null;
                } else if (focused_index) |index| {
                    if (std.mem.indexOfScalar(usize, selected_indexes.items, index) != null) {
                        self.focus_index = new_selection;
                    } else {
                        self.focus_index = @min(index, new_count - 1);
                    }
                } else if (selected_indexes.items.len == 0) {
                    self.focus_index = new_selection;
                } else {
                    self.focus_index = null;
                }
            }
            self.syncTraitsFromRendered();
        }

        pub fn setDomRenderer(self: *AbstractTreeForModel(T, Model), renderer: ?list.DomRenderer) void {
            self.dom_renderer = renderer;
        }

        /// Mounts the visible rows as reusable DOM templates through the list
        /// view's row host. The sticky overlay is updated from the same
        /// prepared sticky projection and participates in normal painting.
        pub fn renderDom(
            self: *AbstractTreeForModel(T, Model),
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            self.widget.view.setDomRenderer(self.dom_renderer orelse return error.MissingDomRenderer);
            self.prepareRender(rect);
            self.widget.view.render_indent_guides = switch (self.options.render_indent_guides) {
                .none => false,
                .always => true,
                .on_hover => self.widget.view.mouse_inside,
            };
            try self.widget.renderDom(doc, parent, rect, background);
            try self.renderStickyScrollDom(rect);
        }

        /// Updates viewport geometry and the sticky-scroll projection without
        /// painting rows. DOM-backed hosts call this before building their own
        /// row elements.
        pub fn prepareRender(self: *AbstractTreeForModel(T, Model), rect: ui.Rect) void {
            self.widget.prepareRender(rect);
            self.sticky_rect = rect;
            self.updateStickyScroll();
        }

        fn renderStickyScrollDom(self: *AbstractTreeForModel(T, Model), rect: ui.Rect) !void {
            const host = if (self.widget.view.dom_host) |*mounted| mounted else return;
            const height = rect.h.snap();
            if (height == 0 or self.sticky_nodes.items.len == 0) {
                try host.renderSticky(&.{});
                return;
            }

            var last_painted: ?usize = null;
            for (self.sticky_nodes.items, 0..) |sticky, index| {
                const visible_top = @ceil(sticky.position);
                const visible_bottom = @floor(sticky.position + sticky.height);
                if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
                last_painted = index;
            }
            if (last_painted == null) {
                try host.renderSticky(&.{});
                return;
            }

            var rows: std.ArrayList(ui.StickyRow) = .empty;
            defer rows.deinit(self.allocator);
            const guides = switch (self.options.render_indent_guides) {
                .none => false,
                .always => true,
                .on_hover => self.sticky_hovered_index != null,
            };
            for (self.sticky_nodes.items, 0..) |sticky, index| {
                const visible_top = @ceil(sticky.position);
                const visible_bottom = @floor(sticky.position + sticky.height);
                if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
                const clipped_top = @max(visible_top, 0);
                const clipped_bottom = @min(visible_bottom, @as(f64, @floatFromInt(height)));
                if (clipped_bottom <= clipped_top) continue;
                try rows.append(self.allocator, .{
                    .index = sticky.start_index,
                    .element = @ptrCast(sticky.node),
                    .top = clipped_top,
                    .height = clipped_bottom - clipped_top,
                    .template_id = if (self.dom_renderer) |renderer| renderer.template_id else 0,
                    .focused = self.sticky_focused and self.sticky_focused_index == index,
                    .hovered = self.sticky_hovered_index != null and self.sticky_hovered_index.? == index,
                    .list_hovered = self.sticky_hovered_index != null,
                    .render_indent_guides = guides,
                    .last = last_painted.? == index,
                });
            }
            try host.renderSticky(rows.items);
        }

        pub fn handleKey(self: *AbstractTreeForModel(T, Model), event: *const ui.KeyEvent) bool {
            var previous_selection: std.array_list.Managed(usize) = .init(self.allocator);
            defer previous_selection.deinit();
            previous_selection.appendSlice(self.widget.getSelection()) catch {};
            const handled = self.handleKeyInner(event);
            if (handled) {
                if (!std.mem.eql(usize, previous_selection.items, self.widget.getSelection())) {
                    self.focus_index = self.widget.selection();
                }
                self.syncTraitsFromRendered();
            }
            return handled;
        }

        fn handleKeyInner(self: *AbstractTreeForModel(T, Model), event: *const ui.KeyEvent) bool {
            if (self.sticky_focused) {
                if (self.onStickyScrollKey(event)) return true;
            }
            if (self.options.enable_sticky_scroll and event.key == .page_up) {
                // Upstream `focusPreviousPage` reserves the sticky widget
                // height, so page-up does not land a row underneath it.
                return self.widget.handleKeyWithPadding(event, self.sticky_height);
            }
            if (!self.widget.focused) return false;
            switch (event.key) {
                .left => {
                    const node = self.selection() orelse return true;
                    const element = node.element orelse return true;
                    if (node.collapsible and !node.collapsed) {
                        if (@hasDecl(Model, "setCollapsedElement")) {
                            _ = self.model.setCollapsedElement(element, true, false) catch {};
                        } else {
                            _ = self.model.setCollapsed(element, true, false) catch {};
                        }
                        self.refresh() catch {};
                    } else if (node.parent) |parent| {
                        if (parent.element != null) self.setSelectionNode(parent);
                    }
                    return true;
                },
                .right => {
                    const node = self.selection() orelse return true;
                    const element = node.element orelse return true;
                    if (node.collapsible and node.collapsed) {
                        if (@hasDecl(Model, "setCollapsedElement")) {
                            _ = self.model.setCollapsedElement(element, false, false) catch {};
                        } else {
                            _ = self.model.setCollapsed(element, false, false) catch {};
                        }
                        self.refresh() catch {};
                    } else if (node.children.items.len > 0) {
                        self.setSelectionNode(node.children.items[0]);
                    }
                    return true;
                },
                else => return self.widget.handleKey(event),
            }
        }

        pub fn stickyRowForEvent(self: *const AbstractTreeForModel(T, Model), event: *const ui.MouseEvent) ?usize {
            if (event.target == null) return self.stickyRowAt(event.x, event.y);
            if (self.sticky_nodes.items.len == 0) return null;
            var current = event.target;
            while (current) |node| : (current = node.parent) {
                if (node == event.current_target) break;
                if (!node.isElement()) continue;
                const value = node.getAttribute("data-sticky-index") orelse continue;
                const index = std.fmt.parseUnsigned(usize, value, 10) catch return null;
                return if (index < self.sticky_nodes.items.len) index else null;
            }
            return null;
        }

        pub fn handleMouse(self: *AbstractTreeForModel(T, Model), event: *const ui.MouseEvent) bool {
            var previous_selection: std.array_list.Managed(usize) = .init(self.allocator);
            defer previous_selection.deinit();
            previous_selection.appendSlice(self.widget.getSelection()) catch {};
            const handled = self.handleMouseInner(event);
            if (handled) {
                if (!std.mem.eql(usize, previous_selection.items, self.widget.getSelection())) {
                    if (event.kind == .down and event.button == .left and self.stickyRowForEvent(event) == null) {
                        self.focus_index = self.widget.eventIndex(event) orelse self.widget.selection();
                    } else {
                        self.focus_index = self.widget.selection();
                    }
                }
                self.syncTraitsFromRendered();
            }
            return handled;
        }

        fn handleMouseInner(self: *AbstractTreeForModel(T, Model), event: *const ui.MouseEvent) bool {
            if (self.stickyRowForEvent(event)) |index| {
                switch (event.kind) {
                    .move => {
                        self.sticky_hovered_index = index;
                        return true;
                    },
                    .down => {
                        if (event.button == .left) {
                            self.activateStickyNode(index);
                            return true;
                        }
                    },
                    // The sticky widget overlays the scrollable list; a wheel
                    // event over it still scrolls the tree, like upstream.
                    .wheel => {},
                    else => {},
                }
            } else if (event.kind == .move or event.kind == .down) {
                self.sticky_hovered_index = null;
            }

            if (event.kind == .down) self.clearStickyScrollFocus();
            return self.widget.handleMouse(event);
        }

        pub fn clearHover(self: *AbstractTreeForModel(T, Model)) void {
            self.sticky_hovered_index = null;
            self.widget.clearHover();
        }

        /// Context menu selection uses the list's hit-test contract, as
        /// upstream AbstractTree translates the list context-menu event.
        pub fn selectElementAt(self: *AbstractTreeForModel(T, Model), event: *const ui.MouseEvent) ?T {
            if (self.stickyRowForEvent(event)) |index| {
                self.activateStickyNode(index);
                return self.selectedElement();
            }
            const index = self.widget.eventIndex(event) orelse return null;
            self.widget.selectOnly(index);
            self.focus_index = index;
            self.syncTraitsFromRendered();
            return self.selectedElement();
        }

        /// Position of the selected row for keyboard context-menu invocation.
        pub fn selectionAnchor(self: *AbstractTreeForModel(T, Model)) ?struct { x: usize, y: usize } {
            const node = self.selection() orelse return null;
            self.setSelectionNode(node);
            const index = self.widget.selection() orelse return null;
            const rect = self.widget.last_rect;
            if (rect.floatW() <= 0 or rect.floatH() <= 0) return null;
            const top = self.widget.view.range_map.positionAt(@intCast(index)) - self.widget.view.scroll_top;
            return .{
                .x = rect.x.snap(),
                .y = rect.y.snap() + @min(rect.h.snap() -| 1, ui.cell.snap(@max(0, top))),
            };
        }

        pub fn selectedElement(self: *AbstractTreeForModel(T, Model)) ?T {
            const node = self.selection() orelse return null;
            return node.element;
        }

        pub fn setActivateHandler(
            self: *AbstractTreeForModel(T, Model),
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.selection_context = context;
            self.on_activate = handler;
            self.widget.activation_context = @ptrCast(self);
            self.widget.on_activate = activateCallback;
        }

        fn activateCallback(context: ?*anyopaque, _: usize) void {
            const self: *AbstractTreeForModel(T, Model) = @ptrCast(@alignCast(context orelse return));
            const node = self.selection() orelse return;
            if (node.element) |element| {
                if (self.on_activate) |handler| handler(self.selection_context, element);
            }
        }
    };
}
