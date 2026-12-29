// Port of the core view behavior of `src/vs/base/browser/ui/tree/abstractTree.ts`.
//
// Terminal adaptation: rows are mounted as retained DOM rows through
// `ListWidget.renderDom`. `AbstractTreeForModel` drives `ListWidget`
// incrementally via the model's `on_did_splice_rendered_nodes` and
// `on_did_splice_model` events (mirroring upstream `AbstractTree.setupModel`),
// supporting `IndexTreeModel`, `ObjectTreeModel`, and `CompressedObjectTreeModel`.
// `FindFilter` composes into the model's filter so `node.render_node_count` and
// `self.rendered` stay consistent (including with sticky scroll). Drag/drop,
// `TFilterData` generics, `TreeRenderer` / `ComposedTreeDelegate`, and the
// browser ARIA accessibility layer are not ported in this slice.
//
// Sticky scroll is ported from `StickyScrollController`/`StickyScrollWidget`/
// `StickyScrollFocus`, caching state across unchanged `(scroll_top,
// viewport_height)` paints and reusing row buffers with zero per-frame
// allocations. Rows are whole cells, so a pinned row that upstream would clip
// in pixels at the viewport edge is either painted whole or hidden.

const std = @import("std");
const ui = @import("ui");
const event_mod = @import("../../../common/event.zig");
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

/// Port of `IAbstractTreeViewState`. Preserves `focus`, primary `selection`
/// (plus multi-selection in `selections`), `expanded` states by identity, and
/// `scroll_top`.
pub const AbstractTreeViewState = struct {
    arena: std.heap.ArenaAllocator,
    focus: ?[]const u8 = null,
    selection: ?[]const u8 = null,
    selections: std.ArrayList([]const u8) = .empty,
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
    on_did_change_find_open_state: *event_mod.Emitter(bool),
    on_did_change_find_pattern: *event_mod.Emitter([]const u8),
    on_did_render_find: *event_mod.Emitter(void),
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
pub const Options = struct {
    indent: usize = 2,
    render_indent_guides: RenderIndentGuides = .on_hover,
    enable_sticky_scroll: bool = false,
    sticky_scroll_max_item_count: usize = 7,
    sticky_scroll_max_node_height: ?f64 = null,
    sticky_scroll_node_source_range_provider: ?StickyScrollNodeSourceRangeProvider = null,
    multiple_selection_support: bool = true,
    expand_only_on_twistie_click: bool = false,
    disable_expand_on_spacebar: bool = false,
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
    disable_expand_on_spacebar: ?bool = null,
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

/// View over any model exposing `Node`, incremental splice events,
/// `getListIndex` / `getListIndexNode`, and `setCollapsedNode`. Mirrors
/// upstream `AbstractTree`'s use of `ITreeModel`.
pub fn AbstractTreeForModel(comptime T: type, comptime Model: type) type {
    const Node = Model.Node;
    const ElementField = @FieldType(Node, "element");
    const element_is_optional = @typeInfo(ElementField) == .optional;
    const IndexModel = blk: {
        if (@hasField(Model, "root") and @hasDecl(Model, "spliceNodeFrom")) {
            break :blk Model;
        }
        const Inner = @FieldType(Model, "model");
        if (@hasField(Inner, "root") and @hasDecl(Inner, "spliceNodeFrom")) {
            break :blk Inner;
        }
        break :blk @FieldType(Inner, "model");
    };
    const IndexFilter = tree_mod.TreeFilter(@FieldType(IndexModel.Node, "element"));

    return struct {
        const Self = @This();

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
        rendered: std.ArrayList(*Node),
        selection_context: ?*anyopaque = null,
        on_activate: ?*const fn (context: ?*anyopaque, element: T) void = null,
        /// Single-row counterpart of the list view's focus indexes. Selection
        /// changes move focus with them unless `setFocusNode` explicitly
        /// points it at another rendered row.
        focus_index: ?usize = null,
        /// Upstream AbstractTree's focus/selection `Trait` identity provider,
        /// supplied by `ObjectTree` from its typed options.
        identity_provider: ?tree_mod.IdentityProvider(T) = null,
        /// Retained node references for the selection, focus, and anchor traits
        /// (upstream `Trait<T>`). Retaining `*Node` lets traits survive parent
        /// collapse/expand and enables O(1) fast-path checks on model splices.
        selection_nodes: std.ArrayList(*Node),
        focus_node: ?*Node = null,
        anchor_node: ?*Node = null,
        /// Saved pre-splice selection/focus indices for fallback clamping when
        /// no identity provider is installed and all trait nodes are deleted.
        pre_splice_selected_index: ?usize = null,
        pre_splice_focus_index: ?usize = null,
        /// Scratch projection returned by `getSelection`.
        selection_buffer: std.ArrayList(T),
        /// Model event subscriptions disposed in `deinit`.
        splice_rendered_sub: ?event_mod.SignalSubscription = null,
        splice_model_sub: ?event_mod.SignalSubscription = null,
        /// Cached sticky-scroll projection, top row first.
        sticky_nodes: std.ArrayList(StickyNode),
        sticky_constrained: std.ArrayList(StickyNode),
        sticky_row_buffer: std.ArrayList(ui.StickyRow),
        sticky_height: f64 = 0,
        sticky_delegate: ?StickyDelegate = null,
        sticky_focused: bool = false,
        on_did_change_sticky_scroll_focused: event_mod.Emitter(bool),
        sticky_focused_index: ?usize = null,
        sticky_hovered_index: ?usize = null,
        sticky_dirty: bool = true,
        sticky_last_scroll_top: f64 = -1,
        sticky_last_viewport_height: f64 = -1,
        /// List rectangle used by the last sticky paint; hit testing and
        /// painting must agree on the clipped row geometry.
        sticky_rect: ui.Rect = .{},
        /// Portable tree find state.
        find_open: bool = false,
        find_pattern: std.ArrayList(u8),
        find_previous_pattern: std.ArrayList(u8),
        find_mode: TreeFindMode = .highlight,
        find_match_type: TreeFindMatchType = .fuzzy,
        find_match_count: usize = 0,
        find_total_count: usize = 0,
        find_filter_installed: bool = false,
        saved_index_filter: ?IndexFilter = null,
        /// Matching rows (sorted ascending) after the current find projection.
        find_match_rows: std.ArrayList(usize),
        find_label_context: ?*anyopaque = null,
        find_label_provider: ?*const fn (context: *anyopaque, element: *const anyopaque) []const u8 = null,
        on_did_change_find_open_state: event_mod.Emitter(bool),
        on_did_change_find_pattern: event_mod.Emitter([]const u8),
        on_did_render_find: event_mod.Emitter(void),

        fn indexModel(self: *Self) *IndexModel {
            if (comptime Model == IndexModel) return self.model;
            const Inner = @FieldType(Model, "model");
            if (comptime Inner == IndexModel) return &self.model.model;
            return &self.model.model.model;
        }

        fn indexModelConst(self: *const Self) *const IndexModel {
            if (comptime Model == IndexModel) return self.model;
            const Inner = @FieldType(Model, "model");
            if (comptime Inner == IndexModel) return &self.model.model;
            return &self.model.model.model;
        }

        fn nodeElement(node: *const Node) ?T {
            if (comptime element_is_optional) {
                return node.element;
            }
            if (node.parent == null) return null;
            return node.element;
        }

        fn modelRoot(self: *Self) *Node {
            return self.indexModel().root;
        }

        pub fn init(
            allocator: std.mem.Allocator,
            model: *Model,
            options: Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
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
                .rendered = .empty,
                .selection_nodes = .empty,
                .selection_buffer = .empty,
                .sticky_nodes = .empty,
                .on_did_change_sticky_scroll_focused = .init(allocator),
                .sticky_constrained = .empty,
                .sticky_row_buffer = .empty,
                .find_pattern = .empty,
                .find_previous_pattern = .empty,
                .find_match_rows = .empty,
                .on_did_change_find_open_state = .init(allocator),
                .on_did_change_find_pattern = .init(allocator),
                .on_did_render_find = .init(allocator),
            };
            self.widget.view.delegate.context = @ptrCast(self);
            self.widget.multiple_selection_support = validated_options.multiple_selection_support;
            errdefer self.deinit();

            const im = self.indexModel();
            self.splice_rendered_sub = try im.on_did_splice_rendered_nodes.listenDisposable(self, onModelSpliceRendered);
            self.splice_model_sub = try im.on_did_splice_model.listenDisposable(self, onModelSpliceModel);

            try self.syncInitialProjection();
            return self;
        }

        pub fn deinit(self: *Self) void {
            if (self.find_filter_installed) {
                self.indexModel().options.filter = self.saved_index_filter;
                self.find_filter_installed = false;
            }
            if (self.splice_rendered_sub) |sub| sub.dispose();
            if (self.splice_model_sub) |sub| sub.dispose();
            self.invalidateStickyScroll();
            self.sticky_constrained.deinit(self.allocator);
            self.sticky_row_buffer.deinit(self.allocator);
            self.widget.deinit();
            self.on_did_change_sticky_scroll_focused.deinit();
            self.on_did_change_find_open_state.deinit();
            self.on_did_change_find_pattern.deinit();
            self.on_did_render_find.deinit();
            self.sticky_nodes.deinit(self.allocator);
            self.rendered.deinit(self.allocator);
            self.selection_nodes.deinit(self.allocator);
            self.selection_buffer.deinit(self.allocator);
            self.find_pattern.deinit(self.allocator);
            self.find_previous_pattern.deinit(self.allocator);
            self.find_match_rows.deinit(self.allocator);
            self.allocator.destroy(self);
        }

        fn syncInitialProjection(self: *Self) !void {
            self.rendered.clearRetainingCapacity();
            try self.indexModel().collectRendered(self.allocator, &self.rendered);
            if (self.rendered.items.len == 0) {
                self.find_total_count = 0;
                self.find_match_count = 0;
                return;
            }
            const elements: []const list.Element = @as([*]const list.Element, @ptrCast(self.rendered.items.ptr))[0..self.rendered.items.len];
            try self.widget.splice(0, self.widget.count(), elements);
            self.widget.selectOnly(0);
            self.focus_index = 0;
            self.syncTraitsFromRendered();
            self.updateFindMatches();
        }

        /// Incremental handler for `IndexTreeModel.on_did_splice_rendered_nodes`
        /// (mirrors upstream `AbstractTree.setupModel`). Runs in O(delta).
        fn onModelSpliceRendered(data: IndexModel.ListSpliceData, self: *Self) anyerror!void {
            self.sticky_dirty = true;
            self.resetStickyState();

            const old_len = self.rendered.items.len;
            self.pre_splice_selected_index = self.widget.selection();
            self.pre_splice_focus_index = self.focus_index;

            const start = @min(data.start, old_len);
            const delete_count = @min(data.delete_count, old_len - start);
            const new_len = old_len - delete_count + data.elements.len;
            const after = start + delete_count;
            const tail_len = old_len - after;

            try self.rendered.ensureTotalCapacity(self.allocator, new_len);
            const buf = self.rendered.allocatedSlice();
            if (tail_len > 0 and data.elements.len != delete_count) {
                if (data.elements.len > delete_count) {
                    std.mem.copyBackwards(*Node, buf[start + data.elements.len .. new_len], buf[after..old_len]);
                } else {
                    std.mem.copyForwards(*Node, buf[start + data.elements.len .. new_len], buf[after..old_len]);
                }
            }
            if (data.elements.len > 0) {
                @memcpy(buf[start .. start + data.elements.len], data.elements);
            }
            self.rendered.items.len = new_len;

            const elements: []const list.Element = if (data.elements.len == 0)
                &.{}
            else
                @as([*]const list.Element, @ptrCast(data.elements.ptr))[0..data.elements.len];

            try self.widget.splice(start, delete_count, elements);

            // Shift focus index across the splice range.
            if (self.focus_index) |fi| {
                if (fi >= after) {
                    const delta: isize = @as(isize, @intCast(data.elements.len)) - @as(isize, @intCast(delete_count));
                    self.focus_index = @intCast(@as(isize, @intCast(fi)) + delta);
                } else if (fi >= start) {
                    self.focus_index = null;
                }
            }

            // Re-project retained traits that became visible again (e.g., when
            // a collapsed parent of a previously selected/focused node expands).
            if (data.elements.len > 0) {
                if (self.selection_nodes.items.len > self.widget.getSelection().len) {
                    self.reprojectSelectionToWidget();
                }
                if (self.focus_index == null) {
                    if (self.focus_node) |fn_node| {
                        if (self.getNodeIndex(fn_node)) |idx| {
                            self.focus_index = idx;
                        }
                    }
                }
            }

            // Initial population from empty: auto-select row 0 (matches
            // existing terminal tree startup contract).
            if (old_len == 0 and new_len > 0 and self.selection_nodes.items.len == 0 and self.focus_node == null) {
                self.widget.selectOnly(0);
                self.focus_index = 0;
                self.syncTraitsFromRendered();
            } else {
                self.syncWidgetFocusIndices();
            }

            self.updateFindMatches();
        }

        /// Incremental handler for `IndexTreeModel.on_did_splice_model`
        /// (mirrors upstream `Trait.onDidModelSplice`). Exits in O(1) when no
        /// retained trait node was deleted.
        fn onModelSpliceModel(ev: IndexModel.ModelSpliceEvent, self: *Self) anyerror!void {
            if (ev.deleted_nodes.len == 0) return;
            if (self.selection_nodes.items.len == 0 and self.focus_node == null and self.anchor_node == null) return;

            var any_selection_deleted = false;
            for (self.selection_nodes.items) |node| {
                if (isNodeInSubtrees(node, ev.deleted_nodes)) {
                    any_selection_deleted = true;
                    break;
                }
            }
            const focus_deleted = if (self.focus_node) |n| isNodeInSubtrees(n, ev.deleted_nodes) else false;
            const anchor_deleted = if (self.anchor_node) |n| isNodeInSubtrees(n, ev.deleted_nodes) else false;
            if (!any_selection_deleted and !focus_deleted and !anchor_deleted) return;

            if (self.identity_provider) |identity| {
                // Collect identity strings of only the deleted trait nodes,
                // then scan only `ev.inserted_nodes` subtrees to remap them.
                if (any_selection_deleted) {
                    var write: usize = 0;
                    for (self.selection_nodes.items) |node| {
                        if (!isNodeInSubtrees(node, ev.deleted_nodes)) {
                            self.selection_nodes.items[write] = node;
                            write += 1;
                        } else if (nodeElement(node)) |el| {
                            const id = identity.get_id(identity.context, el);
                            if (findNodeByIdInSubtrees(ev.inserted_nodes, identity, id)) |replacement| {
                                if (std.mem.indexOfScalar(*Node, self.selection_nodes.items[0..write], replacement) == null) {
                                    self.selection_nodes.items[write] = replacement;
                                    write += 1;
                                }
                            }
                        }
                    }
                    self.selection_nodes.items.len = write;
                }

                if (focus_deleted) {
                    const old = self.focus_node.?;
                    self.focus_node = null;
                    if (nodeElement(old)) |el| {
                        const id = identity.get_id(identity.context, el);
                        self.focus_node = findNodeByIdInSubtrees(ev.inserted_nodes, identity, id);
                    }
                }

                if (anchor_deleted) {
                    const old = self.anchor_node.?;
                    self.anchor_node = null;
                    if (nodeElement(old)) |el| {
                        const id = identity.get_id(identity.context, el);
                        self.anchor_node = findNodeByIdInSubtrees(ev.inserted_nodes, identity, id);
                    }
                }
            } else {
                if (any_selection_deleted) {
                    var write: usize = 0;
                    for (self.selection_nodes.items) |node| {
                        if (!isNodeInSubtrees(node, ev.deleted_nodes)) {
                            self.selection_nodes.items[write] = node;
                            write += 1;
                        }
                    }
                    self.selection_nodes.items.len = write;
                }
                if (focus_deleted) self.focus_node = null;
                if (anchor_deleted) self.anchor_node = null;
            }

            // Re-project surviving/remapped traits to the list widget.
            const new_count = self.rendered.items.len;
            if (any_selection_deleted) {
                self.reprojectSelectionToWidget();
                if (self.widget.getSelection().len == 0 and new_count > 0) {
                    if (self.pre_splice_selected_index) |prev| {
                        const clamped = @min(prev, new_count - 1);
                        self.widget.selectOnly(clamped);
                        self.selection_nodes.clearRetainingCapacity();
                        self.selection_nodes.append(self.allocator, self.rendered.items[clamped]) catch {};
                    }
                }
            }

            if (focus_deleted) {
                if (self.focus_node) |fn_node| {
                    self.focus_index = self.getNodeIndex(fn_node);
                } else if (new_count == 0) {
                    self.focus_index = null;
                } else if (self.pre_splice_focus_index) |prev| {
                    if (self.pre_splice_selected_index != null and self.pre_splice_selected_index.? == prev) {
                        self.focus_index = self.widget.selection();
                    } else {
                        self.focus_index = @min(prev, new_count - 1);
                    }
                    if (self.focus_index) |idx| {
                        self.focus_node = if (idx < new_count) self.rendered.items[idx] else null;
                    }
                } else {
                    self.focus_index = null;
                }
            } else if (self.focus_node) |fn_node| {
                self.focus_index = self.getNodeIndex(fn_node);
            }

            self.syncWidgetFocusIndices();
            self.syncFindDecorations();
        }

        /// Checks whether `target` is equal to or a descendant of any root in
        /// `roots` by walking up `target.parent` (O(depth * roots.len), or
        /// fast O(depth) since `roots` is checked at each ancestor).
        fn isNodeInSubtrees(target: *const Node, roots: []const *Node) bool {
            var cur: ?*const Node = target;
            while (cur) |node| : (cur = node.parent) {
                for (roots) |root| {
                    if (node == root) return true;
                }
            }
            return false;
        }

        fn findNodeByIdInSubtrees(
            roots: []const *Node,
            identity: tree_mod.IdentityProvider(T),
            wanted_id: []const u8,
        ) ?*Node {
            for (roots) |root| {
                if (findNodeByIdRecursive(root, identity, wanted_id)) |found| return found;
            }
            return null;
        }

        fn findNodeByIdRecursive(
            node: *Node,
            identity: tree_mod.IdentityProvider(T),
            wanted_id: []const u8,
        ) ?*Node {
            if (nodeElement(node)) |el| {
                if (std.mem.eql(u8, wanted_id, identity.get_id(identity.context, el))) return node;
            }
            for (node.children.items) |child| {
                if (findNodeByIdRecursive(child, identity, wanted_id)) |found| return found;
            }
            return null;
        }

        fn reprojectSelectionToWidget(self: *Self) void {
            var stack_buf: [32]usize = undefined;
            var heap_buf: std.ArrayList(usize) = .empty;
            defer heap_buf.deinit(self.allocator);
            var stack_len: usize = 0;

            for (self.selection_nodes.items) |node| {
                const idx = self.getNodeIndex(node) orelse continue;
                if (heap_buf.items.len == 0 and stack_len < stack_buf.len) {
                    if (std.mem.indexOfScalar(usize, stack_buf[0..stack_len], idx) == null) {
                        stack_buf[stack_len] = idx;
                        stack_len += 1;
                    }
                } else {
                    if (heap_buf.items.len == 0) {
                        heap_buf.appendSlice(self.allocator, stack_buf[0..stack_len]) catch return;
                    }
                    if (std.mem.indexOfScalar(usize, heap_buf.items, idx) == null) {
                        heap_buf.append(self.allocator, idx) catch return;
                    }
                }
            }
            const indices = if (heap_buf.items.len > 0) heap_buf.items else stack_buf[0..stack_len];
            self.widget.selectOnlyArray(indices);
        }

        fn syncWidgetFocusIndices(self: *Self) void {
            if (self.focus_index) |index| {
                self.widget.setFocusIndices(&.{index});
            } else {
                self.widget.setFocusIndices(&.{});
            }
        }

        /// Port of `AbstractTree.updateOptions`: apply the supplied options
        /// and invalidate the sticky projection so the next paint reflects
        /// the new enablement and maximum.
        pub fn updateOptions(self: *Self, update: OptionsUpdate) void {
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
            if (update.disable_expand_on_spacebar) |value| {
                self.options.disable_expand_on_spacebar = value;
            }
            self.invalidateStickyScroll();
        }

        fn getHeight(context: *anyopaque, _: list.Element) f64 {
            _ = context;
            return 1;
        }

        fn getTemplateId(context: *anyopaque, _: list.Element) usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return if (self.dom_renderer) |renderer| renderer.template_id else 0;
        }

        /// Installs the sticky-scroll delegate. `CompressibleObjectTree` sets
        /// the compressible delegate after construction because `Options` is
        /// not generic over the node type.
        pub fn setStickyScrollDelegate(self: *Self, delegate: ?StickyDelegate) void {
            self.sticky_delegate = delegate;
            self.invalidateStickyScroll();
        }

        pub fn stickyScrollNodes(self: *const Self) []const StickyNode {
            return self.sticky_nodes.items;
        }

        pub fn stickyScrollHeight(self: *const Self) f64 {
            return self.sticky_height;
        }

        pub fn stickyScrollFocused(self: *const Self) bool {
            return self.sticky_focused;
        }

        /// Port of `StickyScrollFocus.getFocus`.
        pub fn stickyScrollFocus(self: *const Self) ?*const Node {
            if (!self.sticky_focused) return null;
            const index = self.sticky_focused_index orelse return null;
            if (index >= self.sticky_nodes.items.len) return null;
            return self.sticky_nodes.items[index].node;
        }

        pub fn stickyScrollHovered(self: *const Self) ?usize {
            return self.sticky_hovered_index;
        }

        fn resolveStickyNodeIndex(self: *const Self, sticky: StickyNode) ?usize {
            if (self.getNodeIndex(sticky.node)) |idx| return idx;
            // Synthesized compressed overflow sticky nodes are not in the model
            // tree; fall back to the first covered rendered row index.
            if (sticky.start_index < self.rendered.items.len) return sticky.start_index;
            return null;
        }

        /// Port of `AbstractTree.handleStickyScrollMouseEvent`: a click on a
        /// pinned row reveals and selects the original node in the tree, so
        /// the row jumps back into the list under the remaining sticky rows.
        fn activateStickyNode(self: *Self, sticky_index: usize) void {
            if (sticky_index >= self.sticky_nodes.items.len) return;
            const sticky = self.sticky_nodes.items[sticky_index];
            const node_index = self.resolveStickyNodeIndex(sticky) orelse return;
            const target_node = self.rendered.items[node_index];

            const element_scroll_top = self.widget.view.range_map.positionAt(@intCast(node_index));
            const element_target_view_top = self.nodePositionTopBelowWidget(target_node);
            self.widget.view.setScrollTop(element_scroll_top - element_target_view_top);
            self.clearStickyScrollFocus();
            self.widget.setFocus(true);
            self.widget.setSelection(node_index);
            self.focus_index = node_index;
            self.syncTraitsFromRendered();
        }

        /// Port of `StickyScrollFocus.domFocus`.
        pub fn focusStickyScroll(self: *Self) bool {
            if (self.sticky_nodes.items.len == 0) return false;
            if (!self.sticky_focused) {
                self.sticky_focused_index = @min(self.sticky_focused_index orelse 0, self.sticky_nodes.items.len - 1);
                self.setStickyScrollFocused(true);
            }
            self.widget.setFocus(true);
            return true;
        }

        fn setStickyScrollFocused(self: *Self, has_focus: bool) void {
            if (self.sticky_focused == has_focus) return;
            self.sticky_focused = has_focus;
            self.on_did_change_sticky_scroll_focused.fire(has_focus) catch {};
        }

        pub fn clearStickyScrollFocus(self: *Self) void {
            self.setStickyScrollFocused(false);
        }

        pub fn hasHoveredRow(self: *const Self) bool {
            return self.sticky_hovered_index != null or self.widget.hasHoveredRow();
        }

        /// Row of the sticky widget under viewport cell `(x, y)`, if any.
        pub fn stickyRowAt(self: *const Self, x: usize, y: usize) ?usize {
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

        /// Port of `StickyScrollController.update`: caches the sticky state for
        /// unchanged `(scroll_top, viewport_height)` so steady-state paints do
        /// not re-walk ancestors or re-invoke source-range providers.
        fn updateStickyScroll(self: *Self) void {
            if (!self.options.enable_sticky_scroll) {
                if (self.sticky_nodes.items.len > 0 or self.sticky_focused or !self.sticky_dirty) {
                    self.invalidateStickyScroll();
                }
                return;
            }

            const scroll_top = self.widget.view.scroll_top;
            const viewport_height = self.widget.view.viewport_height;
            if (!self.sticky_dirty and
                self.sticky_last_scroll_top == scroll_top and
                self.sticky_last_viewport_height == viewport_height)
            {
                return;
            }

            self.sticky_last_scroll_top = scroll_top;
            self.sticky_last_viewport_height = viewport_height;
            self.sticky_dirty = false;

            self.resetStickyState();
            if (viewport_height <= 0 or scroll_top <= 0) {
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

        fn resetStickyState(self: *Self) void {
            if (self.sticky_delegate) |delegate| delegate.reset(delegate.context);
            self.sticky_nodes.clearRetainingCapacity();
            self.sticky_constrained.clearRetainingCapacity();
            self.sticky_height = 0;
        }

        fn invalidateStickyScroll(self: *Self) void {
            self.sticky_dirty = true;
            self.resetStickyState();
            self.setStickyScrollFocused(false);
            self.sticky_focused_index = null;
            self.sticky_hovered_index = null;
        }

        fn clampStickyScrollFocus(self: *Self) void {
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

        fn getNodeAtHeight(self: *Self, height: f64) ?*Node {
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

        fn findStickyState(self: *Self, first_visible: *Node) !void {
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

        fn getNextVisibleNode(self: *Self, previous: StickyNode) ?*Node {
            return self.getNodeAtHeight(previous.position + previous.height);
        }

        fn getNextStickyNode(
            self: *Self,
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
            if (render_count == 0 or index + render_count > self.rendered.items.len) return null;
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
            self: *Self,
            node: *const Node,
        ) ?StickyScrollNodeSourceRange {
            const default_range = StickyScrollNodeSourceRange{
                .start = 0,
                .end = self.getNodeHeight(node),
            };
            const provider = self.options.sticky_scroll_node_source_range_provider orelse return default_range;
            const element = nodeElement(node) orelse return default_range;
            var value = element;
            return provider.get(provider.context, @ptrCast(&value), default_range);
        }

        fn getStickyScrollNodeHeight(
            self: *Self,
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

        fn getNodeHeight(self: *Self, node: *const Node) f64 {
            return self.widget.view.delegate.height(@ptrCast(node));
        }

        fn clampNodeHeight(self: *Self, height: f64) f64 {
            const max = self.options.sticky_scroll_max_node_height orelse return height;
            return @min(height, max);
        }

        fn createStickyScrollNode(
            self: *Self,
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

        /// O(depth + preceding siblings) lookup via `IndexTreeModel.getListIndex`,
        /// replacing the previous O(N) linear scan over `self.rendered`.
        fn getNodeIndex(self: *const Self, node: *const Node) ?usize {
            const idx = self.indexModelConst().getListIndex(node) orelse return null;
            if (idx < self.rendered.items.len and self.rendered.items[idx] == node) return idx;
            return null;
        }

        fn getNodeRange(self: *const Self, node: *const Node) ?NodeRange {
            const start_index = self.getNodeIndex(node) orelse return null;
            const render_count = node.render_node_count;
            if (render_count == 0 or start_index + render_count > self.rendered.items.len) return null;
            return .{
                .start_index = start_index,
                .end_index = start_index + render_count - 1,
            };
        }

        fn getAncestorUnderPrevious(
            self: *const Self,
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

        fn getParentNode(self: *const Self, node: *Node) ?*Node {
            _ = self;
            const parent = node.parent orelse return null;
            if (parent.parent == null) return null;
            return parent;
        }

        fn nodeIsUncollapsedParent(self: *const Self, node: *const Node) bool {
            _ = self;
            return node.render_node_count > 1;
        }

        fn calculateStickyNodePosition(
            self: *Self,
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

        fn constrainStickyNodes(self: *Self) !void {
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
                return error.StickyScrollDelegateViolation;
            }
        }

        /// Port of `StickyScrollController.nodePositionTopBelowWidget`.
        pub fn nodePositionTopBelowWidget(self: *Self, node: *const Node) f64 {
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

        fn lastStickyNodePartiallyVisible(self: *const Self) bool {
            const sticky_count = self.sticky_nodes.items.len;
            if (sticky_count == 0) return false;
            const last = self.sticky_nodes.items[sticky_count - 1];
            if (sticky_count == 1) return last.position != 0;
            const second_last = self.sticky_nodes.items[sticky_count - 2];
            return second_last.position + second_last.height != last.position;
        }

        fn setStickyFocusedElement(self: *Self, sticky_index: usize) void {
            if (sticky_index >= self.sticky_nodes.items.len) return;
            self.sticky_focused_index = sticky_index;
            self.setStickyScrollFocused(true);

            if (sticky_index + 1 == self.sticky_nodes.items.len and self.lastStickyNodePartiallyVisible()) {
                const last = self.sticky_nodes.items[sticky_index];
                self.scrollNodeUnderWidget(last.end_index + 1);
            }
        }

        fn scrollNodeUnderWidget(self: *Self, node_index: usize) void {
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

        fn moveStickyFocusIntoTree(self: *Self) void {
            const sticky_count = self.sticky_nodes.items.len;
            if (sticky_count == 0) return;
            const last = self.sticky_nodes.items[sticky_count - 1];
            const node_index = last.start_index + 1;
            if (node_index >= self.rendered.items.len) return;
            self.clearStickyScrollFocus();
            self.widget.setSelection(node_index);
            self.focus_index = node_index;
            self.syncTraitsFromRendered();
            self.scrollNodeUnderWidget(node_index);
        }

        const StickyScrollAction = enum { focus, collapse, select, reveal_and_select, reveal_and_collapse };

        fn revealFocusedStickyScroll(self: *Self, action: StickyScrollAction) void {
            if (!self.sticky_focused) return;
            const sticky_index = self.sticky_focused_index orelse return;
            if (sticky_index >= self.sticky_nodes.items.len) return;
            const sticky = self.sticky_nodes.items[sticky_index];
            const index = self.resolveStickyNodeIndex(sticky) orelse return;
            const target_node = self.rendered.items[index];

            self.widget.setFocus(true);
            self.clearStickyScrollFocus();

            switch (action) {
                .focus => {
                    self.focus_index = index;
                    self.syncTraitsFromRendered();
                },
                .select => {
                    self.focus_index = index;
                    self.setSelectionIndices(&.{index});
                },
                .collapse => {
                    self.focus_index = index;
                    self.syncTraitsFromRendered();
                    _ = self.indexModel().setCollapsedNode(target_node, true, false) catch {};
                },
                .reveal_and_select => {
                    self.setSelectionNode(target_node);
                },
                .reveal_and_collapse => {
                    self.setSelectionNode(target_node);
                    _ = self.indexModel().setCollapsedNode(target_node, true, false) catch {};
                },
            }
        }

        pub fn stickyScrollCollapseFocused(self: *Self) void {
            self.revealFocusedStickyScroll(.collapse);
        }

        pub fn stickyScrollSelectFocused(self: *Self) void {
            self.revealFocusedStickyScroll(.select);
        }

        pub fn stickyScrollToggleExpandFocused(self: *Self) void {
            self.revealFocusedStickyScroll(.focus);
        }

        fn onStickyScrollKey(self: *Self, event: *const ui.KeyEvent) bool {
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
                .left => {
                    self.revealFocusedStickyScroll(.reveal_and_collapse);
                    return true;
                },
                .enter => {
                    self.revealFocusedStickyScroll(.reveal_and_select);
                    return true;
                },
                .char => |ch| {
                    if (ch == ' ') {
                        self.revealFocusedStickyScroll(.reveal_and_select);
                        return true;
                    }
                },
                .tab, .backtab, .escape => {
                    self.clearStickyScrollFocus();
                    return true;
                },
                else => {},
            }
            return false;
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            if (!focus) self.clearStickyScrollFocus();
            self.widget.setFocus(focus);
        }

        pub fn focused(self: *const Self) bool {
            return self.widget.focused;
        }

        pub fn count(self: *const Self) usize {
            return self.widget.count();
        }

        pub fn selection(self: *Self) ?*Node {
            const index = self.widget.selection() orelse return null;
            if (index >= self.rendered.items.len) return null;
            return self.rendered.items[index];
        }

        /// Port of `AbstractTree.getSelection`: the selected elements in
        /// trait order. The slice is owned by the view and replaced by the
        /// next call.
        pub fn getSelection(self: *Self) []const T {
            self.selection_buffer.clearRetainingCapacity();
            for (self.widget.getSelection()) |index| {
                if (index >= self.rendered.items.len) continue;
                const element = nodeElement(self.rendered.items[index]) orelse continue;
                self.selection_buffer.append(self.allocator, element) catch break;
            }
            return self.selection_buffer.items;
        }

        pub fn getAnchor(self: *const Self) ?T {
            const node = self.anchor_node orelse return null;
            return nodeElement(node);
        }

        pub fn setAnchor(self: *Self, element: ?T) void {
            if (element) |el| {
                if (self.lookupNodeByElement(el)) |node| {
                    self.anchor_node = node;
                    self.widget.anchor = self.getNodeIndex(node);
                    return;
                }
            }
            self.anchor_node = null;
            self.widget.anchor = null;
        }

        pub fn focusIndex(self: *const Self) ?usize {
            return self.focus_index;
        }

        /// AbstractTree.reveal for a row already in the expanded projection.
        pub fn revealIndex(self: *Self, index: usize, relative_top: ?f64) void {
            if (index >= self.rendered.items.len) return;
            self.widget.reveal(index, relative_top, self.selectionPadding(self.rendered.items[index]));
        }

        pub fn setSelectionIndices(self: *Self, indexes: []const usize) void {
            self.widget.selectOnlyArray(indexes);
            self.syncTraitsFromRendered();
        }

        /// Port of the tree branch of upstream `list.selectAll`: runs in O(K)
        /// by slicing the contiguous rendered range `[start..start + count]`
        /// instead of O(N^2) per-child linear lookups.
        pub fn selectAll(self: *Self) void {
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
            const root = traversal_root orelse self.modelRoot();
            var range_start: usize = 0;
            var range_len: usize = 0;
            if (root == self.modelRoot()) {
                range_start = 0;
                range_len = self.rendered.items.len;
            } else if (self.getNodeIndex(root)) |root_idx| {
                range_start = root_idx + 1;
                range_len = @min(root.render_node_count -| 1, self.rendered.items.len -| range_start);
            } else {
                return;
            }

            const include_scope = if (scope != null and selection_len == range_len) true else false;
            const total = range_len + @as(usize, if (include_scope) 1 else 0);
            var next: std.ArrayList(usize) = .empty;
            defer next.deinit(self.allocator);
            next.ensureTotalCapacity(self.allocator, total) catch return;

            if (include_scope) {
                if (self.getNodeIndex(scope.?)) |scope_idx| {
                    next.appendAssumeCapacity(scope_idx);
                }
            }
            for (0..range_len) |offset| {
                next.appendAssumeCapacity(range_start + offset);
            }
            self.setSelectionIndices(next.items);
        }

        /// Port of `list.focusParent`: move the single focus trait to the
        /// current row's parent without changing selection.
        pub fn focusParent(self: *Self) void {
            const node = self.focusedNode() orelse return;
            const parent = node.parent orelse return;
            if (parent.parent == null) return;
            const index = self.getNodeIndex(parent) orelse return;
            self.focus_index = index;
            self.syncTraitsFromRendered();
        }

        pub fn collapseAll(self: *Self) void {
            _ = self.indexModel().setCollapsedNode(self.modelRoot(), true, true) catch {};
        }

        pub fn collapseAllToFocus(self: *Self) void {
            const focus_index = self.focus_index orelse return;
            if (focus_index >= self.rendered.items.len) return;
            const node = self.rendered.items[focus_index];
            _ = self.indexModel().setCollapsedNode(node, true, true) catch {};
            const index = self.getNodeIndex(node) orelse return;
            self.focus_index = index;
            self.setSelectionIndices(&.{index});
            self.widget.anchor = index;
            self.anchor_node = node;
        }

        fn lookupNodeByElement(self: *Self, element: T) ?*Node {
            if (@hasDecl(Model, "getNode") and comptime Model != IndexModel) {
                return self.model.getNode(element) catch null;
            }
            for (self.rendered.items) |node| {
                if (nodeElement(node)) |candidate| {
                    if (std.meta.eql(candidate, element)) return node;
                }
            }
            return null;
        }

        /// Port of `AbstractTree.setSelection(elements)` in O(S * depth).
        pub fn setSelection(self: *Self, elements: []const T) void {
            self.selection_nodes.clearRetainingCapacity();
            var stack_idx: [32]usize = undefined;
            var stack_len: usize = 0;
            var heap_idx: std.ArrayList(usize) = .empty;
            defer heap_idx.deinit(self.allocator);

            for (elements) |element| {
                const node = self.lookupNodeByElement(element) orelse continue;
                self.selection_nodes.append(self.allocator, node) catch break;
                const index = self.getNodeIndex(node) orelse continue;
                if (heap_idx.items.len == 0 and stack_len < stack_idx.len) {
                    stack_idx[stack_len] = index;
                    stack_len += 1;
                } else {
                    if (heap_idx.items.len == 0) {
                        heap_idx.appendSlice(self.allocator, stack_idx[0..stack_len]) catch break;
                    }
                    heap_idx.append(self.allocator, index) catch break;
                }
            }
            const indices = if (heap_idx.items.len > 0) heap_idx.items else stack_idx[0..stack_len];
            self.widget.selectOnlyArray(indices);
            self.syncFindDecorations();
        }

        pub fn clearSelection(self: *Self, use_selection_navigation: bool) void {
            const had_multiple = self.widget.getSelection().len > 1;
            self.widget.clearSelectionWithFocus(use_selection_navigation, self.focus_index);
            if (!had_multiple) self.focus_index = null;
            self.syncTraitsFromRendered();
        }

        /// Records the `*Node`s currently carrying the selection and focus
        /// traits from the rendered list widget state.
        fn syncTraitsFromRendered(self: *Self) void {
            self.selection_nodes.clearRetainingCapacity();
            for (self.widget.getSelection()) |index| {
                if (index >= self.rendered.items.len) continue;
                self.selection_nodes.append(self.allocator, self.rendered.items[index]) catch break;
            }
            if (self.focus_index) |index| {
                self.focus_node = if (index < self.rendered.items.len) self.rendered.items[index] else null;
                self.widget.setFocusIndices(&.{index});
            } else {
                self.focus_node = null;
                self.widget.setFocusIndices(&.{});
            }
            self.syncFindDecorations();
        }

        pub fn setSelectionNode(self: *Self, node: ?*Node) void {
            if (node) |value| {
                if (self.getNodeIndex(value)) |index| {
                    self.focus_index = index;
                    self.widget.setSelectionWithPadding(index, self.selectionPadding(value));
                    self.syncTraitsFromRendered();
                    return;
                }
            }
            self.focus_index = null;
            self.widget.setSelection(null);
            self.syncTraitsFromRendered();
        }

        pub fn setSelectionNodeNoReveal(self: *Self, node: ?*Node) void {
            if (node) |value| {
                if (self.getNodeIndex(value)) |index| {
                    self.focus_index = index;
                    self.widget.selectOnly(index);
                    self.syncTraitsFromRendered();
                    return;
                }
            }
            self.focus_index = null;
            self.widget.selectOnly(null);
            self.syncTraitsFromRendered();
        }

        pub fn focusedNode(self: *Self) ?*Node {
            const index = self.focus_index orelse return null;
            if (index >= self.rendered.items.len) return null;
            return self.rendered.items[index];
        }

        pub fn focusedElement(self: *Self) ?T {
            const node = self.focusedNode() orelse return null;
            return nodeElement(node);
        }

        pub fn setFocusNode(self: *Self, node: ?*Node) void {
            if (node) |value| {
                if (self.getNodeIndex(value)) |index| {
                    self.focus_index = index;
                    self.focus_node = value;
                    self.syncWidgetFocusIndices();
                    self.syncFindDecorations();
                    return;
                }
            }
            self.focus_index = null;
            self.focus_node = null;
            self.syncWidgetFocusIndices();
            self.syncFindDecorations();
        }

        pub fn getViewState(self: *Self, identity: tree_mod.IdentityProvider(T)) !AbstractTreeViewState {
            var state = AbstractTreeViewState.init(self.allocator);
            errdefer state.deinit();
            const a = state.arena.allocator();
            state.scroll_top = self.widget.view.scroll_top;
            if (self.selectedElement()) |selected| {
                state.selection = try a.dupe(u8, identity.get_id(identity.context, selected));
            }
            for (self.getSelection()) |sel| {
                try state.selections.append(a, try a.dupe(u8, identity.get_id(identity.context, sel)));
            }
            if (self.focusedElement()) |focused_element| {
                state.focus = try a.dupe(u8, identity.get_id(identity.context, focused_element));
            }

            // Iterative DFS (matching upstream `abstractTree.ts:3364-3374`).
            var stack: std.ArrayList(*Node) = .empty;
            defer stack.deinit(self.allocator);
            const root = self.modelRoot();
            try stack.appendSlice(self.allocator, root.children.items);
            while (stack.pop()) |node| {
                if (node.collapsible) {
                    if (nodeElement(node)) |element| {
                        try state.expanded.put(a, try a.dupe(u8, identity.get_id(identity.context, element)), !node.collapsed);
                    }
                }
                if (node.children.items.len > 0) {
                    try stack.appendSlice(self.allocator, node.children.items);
                }
            }
            return state;
        }

        /// Restore a state after replacing the tree input.
        pub fn restoreViewState(self: *Self, identity: tree_mod.IdentityProvider(T), state: *const AbstractTreeViewState) !void {
            const im = self.indexModel();
            const root = self.modelRoot();
            for (root.children.items) |child| {
                try self.restoreViewStateNode(im, child, identity, state);
            }
            if (state.selections.items.len > 1) {
                var selected_nodes: std.ArrayList(usize) = .empty;
                defer selected_nodes.deinit(self.allocator);
                for (state.selections.items) |id| {
                    if (self.findRenderedIndexById(identity, id)) |idx| {
                        try selected_nodes.append(self.allocator, idx);
                    }
                }
                self.setSelectionIndices(selected_nodes.items);
            } else {
                self.setSelectionNodeNoReveal(self.findRenderedById(identity, state.selection));
            }
            self.setFocusNode(self.findRenderedById(identity, state.focus));
            self.widget.view.setScrollTop(state.scroll_top);
        }

        fn findRenderedIndexById(
            self: *Self,
            identity: tree_mod.IdentityProvider(T),
            wanted: []const u8,
        ) ?usize {
            for (self.rendered.items, 0..) |node, idx| {
                if (nodeElement(node)) |element| {
                    if (std.mem.eql(u8, wanted, identity.get_id(identity.context, element))) return idx;
                }
            }
            return null;
        }

        fn findRenderedById(
            self: *Self,
            identity: tree_mod.IdentityProvider(T),
            id: ?[]const u8,
        ) ?*Node {
            const wanted = id orelse return null;
            const idx = self.findRenderedIndexById(identity, wanted) orelse return null;
            return self.rendered.items[idx];
        }

        fn restoreViewStateNode(
            self: *Self,
            im: *IndexModel,
            node: *Node,
            identity: tree_mod.IdentityProvider(T),
            state: *const AbstractTreeViewState,
        ) !void {
            if (node.collapsible) if (nodeElement(node)) |element| {
                if (state.expanded.get(identity.get_id(identity.context, element))) |expanded| {
                    if (node.collapsed == expanded) _ = try im.setCollapsedNode(node, !expanded, false);
                }
            };
            for (node.children.items) |child| {
                try self.restoreViewStateNode(im, child, identity, state);
            }
        }

        fn selectionPadding(self: *Self, node: *const Node) f64 {
            if (!self.options.enable_sticky_scroll) return 0;
            return self.nodePositionTopBelowWidget(node);
        }

        /// Composed model filter used when `find_mode == .filter` is active so
        /// `node.render_node_count` and `self.rendered` always agree.
        fn composedFindFilter(
            context: *anyopaque,
            raw_element: @FieldType(IndexModel.Node, "element"),
            parent_visibility: tree_mod.TreeVisibility,
        ) tree_mod.TreeVisibility {
            const self: *Self = @ptrCast(@alignCast(context));
            var user_vis = tree_mod.TreeVisibility.visible;
            if (self.saved_index_filter) |saved| {
                user_vis = saved.filter(saved.context, raw_element, parent_visibility);
                if (user_vis == .hidden) return .hidden;
            }
            if (self.find_pattern.items.len == 0 or self.find_label_provider == null) return user_vis;
            if (self.findElementMatches(raw_element)) {
                return if (user_vis == .recurse) .recurse else .visible;
            }
            return .recurse;
        }

        /// Updates the model filter while preserving an active find filter wrapper.
        pub fn setModelFilter(self: *Self, filter: ?IndexFilter) !void {
            const im = self.indexModel();
            if (self.find_filter_installed) {
                self.saved_index_filter = filter;
                try im.refilter();
            } else {
                try im.setFilter(filter);
            }
        }

        fn syncFindModelFilter(self: *Self) !void {
            const want_filter = self.find_mode == .filter and
                self.find_label_provider != null and
                self.find_pattern.items.len > 0;
            const im = self.indexModel();
            if (want_filter) {
                if (!self.find_filter_installed) {
                    self.saved_index_filter = im.options.filter;
                    self.find_filter_installed = true;
                }
                im.options.filter = .{
                    .context = @ptrCast(self),
                    .filter = composedFindFilter,
                };
                try im.refilter();
            } else if (self.find_filter_installed) {
                im.options.filter = self.saved_index_filter;
                self.saved_index_filter = null;
                self.find_filter_installed = false;
                try im.refilter();
            } else {
                self.updateFindMatches();
            }
        }

        pub fn setFindLabelProvider(
            self: *Self,
            context: *anyopaque,
            provider: *const fn (context: *anyopaque, element: *const anyopaque) []const u8,
        ) void {
            self.find_label_context = context;
            self.find_label_provider = provider;
            self.syncFindModelFilter() catch {};
        }

        pub fn findWidgetEnabled(self: *const Self) bool {
            return self.find_label_provider != null;
        }

        pub fn isFindOpen(self: *const Self) bool {
            return self.find_open;
        }

        fn findLabelMatches(self: *const Self, label: []const u8) bool {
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

        fn findNodeMatches(self: *const Self, node: *const Node) bool {
            const element = nodeElement(node) orelse return false;
            return self.findElementMatches(element);
        }

        fn findElementMatches(self: *const Self, value: anytype) bool {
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
                        return false;
                    }
                    const provider = self.find_label_provider orelse return false;
                    return self.findLabelMatches(provider(self.find_label_context.?, @ptrCast(&value)));
                },
                else => {
                    const provider = self.find_label_provider orelse return false;
                    return self.findLabelMatches(provider(self.find_label_context.?, @ptrCast(&value)));
                },
            }
        }

        /// Single-pass match scan over `self.rendered` (reusing
        /// `self.find_match_rows` with zero extra HashMap allocations).
        fn updateFindMatches(self: *Self) void {
            self.find_match_rows.clearRetainingCapacity();
            self.find_match_count = 0;
            self.find_total_count = self.rendered.items.len;
            if (self.find_label_provider == null) {
                self.syncFindDecorations();
                return;
            }
            if (self.find_pattern.items.len == 0) {
                self.find_match_count = self.find_total_count;
                self.syncFindDecorations();
                return;
            }
            for (self.rendered.items, 0..) |node, index| {
                if (self.findNodeMatches(node)) {
                    self.find_match_rows.append(self.allocator, index) catch break;
                }
            }
            self.find_match_count = self.find_match_rows.items.len;
            self.syncFindDecorations();
        }

        fn syncFindDecorations(self: *Self) void {
            const highlight = self.find_mode == .highlight and self.find_pattern.items.len > 0;
            self.widget.view.find_matches = if (highlight) self.find_match_rows.items else &.{};
            self.widget.view.find_current = if (highlight) self.focus_index else null;
            if (self.find_open) self.on_did_render_find.fire({}) catch {};
        }

        fn focusFirstFindMatch(self: *Self) void {
            if (self.find_pattern.items.len == 0 or self.find_match_rows.items.len == 0) return;
            const first_row = self.find_match_rows.items[0];
            if (first_row < self.rendered.items.len) {
                self.setSelectionNode(self.rendered.items[first_row]);
            }
        }

        /// Moves focus to the next (or previous) match using O(log M) binary
        /// search on sorted `find_match_rows`.
        pub fn findNext(self: *Self, reverse: bool) bool {
            if (self.find_pattern.items.len == 0 or self.find_match_rows.items.len == 0) return false;
            const rows = self.find_match_rows.items;
            var target = rows[0];
            if (self.focus_index) |focus| {
                if (reverse) {
                    // Find largest row < focus (lower_bound - 1), wrapping to last.
                    var lo: usize = 0;
                    var hi: usize = rows.len;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        if (rows[mid] < focus) lo = mid + 1 else hi = mid;
                    }
                    target = if (lo > 0) rows[lo - 1] else rows[rows.len - 1];
                } else {
                    // Find smallest row > focus (upper_bound), wrapping to first.
                    var lo: usize = 0;
                    var hi: usize = rows.len;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        if (rows[mid] <= focus) lo = mid + 1 else hi = mid;
                    }
                    target = if (lo < rows.len) rows[lo] else rows[0];
                }
            } else if (reverse) {
                target = rows[rows.len - 1];
            }
            if (target >= self.rendered.items.len) return false;
            self.setSelectionNode(self.rendered.items[target]);
            return true;
        }

        /// 1-based position of the focused match via O(log M) binary search.
        pub fn currentFindMatch(self: *const Self) usize {
            const focus = self.focus_index orelse return 0;
            const rows = self.find_match_rows.items;
            var lo: usize = 0;
            var hi: usize = rows.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (rows[mid] == focus) return mid + 1;
                if (rows[mid] < focus) lo = mid + 1 else hi = mid;
            }
            return 0;
        }

        pub fn setFindPattern(self: *Self, pattern: []const u8) !void {
            self.find_pattern.clearRetainingCapacity();
            try self.find_pattern.appendSlice(self.allocator, pattern);
            try self.on_did_change_find_pattern.fire(self.find_pattern.items);
            try self.syncFindModelFilter();
            self.focusFirstFindMatch();
        }

        pub fn setFindMode(self: *Self, mode: TreeFindMode) void {
            if (self.find_mode == mode) return;
            self.find_mode = mode;
            self.syncFindModelFilter() catch {};
        }

        pub fn setFindMatchType(self: *Self, match_type: TreeFindMatchType) void {
            if (self.find_match_type == match_type) return;
            self.find_match_type = match_type;
            self.syncFindModelFilter() catch {};
        }

        pub fn toggleFindMode(self: *Self) void {
            self.setFindMode(if (self.find_mode == .filter) .highlight else .filter);
        }

        pub fn toggleFindMatchType(self: *Self) void {
            self.setFindMatchType(if (self.find_match_type == .contiguous) .fuzzy else .contiguous);
        }

        pub fn openFind(self: *Self) void {
            if (self.find_open or !self.findWidgetEnabled()) return;
            self.find_open = true;
            if (self.find_previous_pattern.items.len > 0) {
                self.setFindPattern(self.find_previous_pattern.items) catch {};
            }
            self.on_did_change_find_open_state.fire(self.find_open) catch {};
        }

        pub fn closeFind(self: *Self) void {
            if (!self.find_open) return;
            self.find_previous_pattern.clearRetainingCapacity();
            self.find_previous_pattern.appendSlice(self.allocator, self.find_pattern.items) catch {};
            self.setFindPattern("") catch {};
            self.find_open = false;
            self.on_did_change_find_open_state.fire(self.find_open) catch {};
        }

        fn findAccessIsOpen(context: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.isFindOpen();
        }

        fn findAccessOpen(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.openFind();
        }

        fn findAccessClose(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.closeFind();
        }

        fn findAccessToggleMode(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.toggleFindMode();
        }

        fn findAccessToggleMatchType(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.toggleFindMatchType();
        }

        fn findAccessSetMode(context: *anyopaque, mode: TreeFindMode) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.setFindMode(mode);
        }

        fn findAccessSetMatchType(context: *anyopaque, match_type: TreeFindMatchType) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.setFindMatchType(match_type);
        }

        fn findAccessGetMode(context: *anyopaque) TreeFindMode {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.find_mode;
        }

        fn findAccessGetMatchType(context: *anyopaque) TreeFindMatchType {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.find_match_type;
        }

        fn findAccessGetPattern(context: *anyopaque) []const u8 {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.find_pattern.items;
        }

        fn findAccessSetPattern(context: *anyopaque, pattern: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.setFindPattern(pattern);
        }

        fn findAccessFindNext(context: *anyopaque, reverse: bool) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.findNext(reverse);
        }

        fn findAccessGetMatchCount(context: *anyopaque) usize {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.find_match_count;
        }

        fn findAccessGetTotalCount(context: *anyopaque) usize {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.find_total_count;
        }

        fn findAccessGetCurrentMatch(context: *anyopaque) usize {
            const self: *const Self = @ptrCast(@alignCast(context));
            return self.currentFindMatch();
        }

        pub fn treeFindAccess(self: *Self) TreeFindAccess {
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

        /// Compatibility sync point for legacy callers that still invoke
        /// `view.refresh()` after model mutations. Because model splices now
        /// keep `self.rendered` and `self.widget` synchronized incrementally,
        /// this is a cheap O(1) check unless an out-of-band mutation occurred.
        pub fn refresh(self: *Self) !void {
            self.sticky_dirty = true;
            const root_count = self.modelRoot().render_node_count;
            if (self.rendered.items.len != root_count or self.widget.count() != root_count) {
                self.rendered.clearRetainingCapacity();
                try self.indexModel().collectRendered(self.allocator, &self.rendered);
                const elements: []const list.Element = if (self.rendered.items.len == 0)
                    &.{}
                else
                    @as([*]const list.Element, @ptrCast(self.rendered.items.ptr))[0..self.rendered.items.len];
                const old_count = self.widget.count();
                if (old_count == elements.len) {
                    try self.widget.replaceAll(elements);
                } else {
                    try self.widget.splice(0, old_count, elements);
                }
                self.reprojectSelectionToWidget();
                if (self.focus_node) |fn_node| {
                    self.focus_index = self.getNodeIndex(fn_node);
                }
                self.syncWidgetFocusIndices();
            }
            if (self.find_pattern.items.len > 0) {
                self.updateFindMatches();
            }
        }

        pub fn setDomRenderer(self: *Self, renderer: ?list.DomRenderer) void {
            self.dom_renderer = renderer;
        }

        fn sameDomRenderer(a: ?list.DomRenderer, b: list.DomRenderer) bool {
            const cur = a orelse return false;
            return cur.context == b.context and
                cur.template_id == b.template_id and
                cur.render_template == b.render_template and
                cur.render_element == b.render_element and
                cur.dispose_element == b.dispose_element and
                cur.dispose_template == b.dispose_template and
                cur.row_class == b.row_class;
        }

        pub fn renderDom(
            self: *Self,
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            const renderer = self.dom_renderer orelse return error.MissingDomRenderer;
            if (!sameDomRenderer(self.widget.view.dom_renderer, renderer)) {
                self.widget.view.setDomRenderer(renderer);
            }
            self.prepareRender(rect);
            self.widget.view.render_indent_guides = switch (self.options.render_indent_guides) {
                .none => false,
                .always => true,
                .on_hover => self.widget.view.mouse_inside,
            };
            try self.widget.renderDom(doc, parent, rect, background);
            try self.renderStickyScrollDom(rect);
        }

        pub fn prepareRender(self: *Self, rect: ui.Rect) void {
            self.widget.prepareRender(rect);
            self.sticky_rect = rect;
            self.updateStickyScroll();
        }

        fn renderStickyScrollDom(self: *Self, rect: ui.Rect) !void {
            const host = if (self.widget.view.dom_host) |*mounted| mounted else return;
            const height = rect.h.snap();
            if (height == 0 or self.sticky_nodes.items.len == 0) {
                if (host.sticky_root != null) try host.renderSticky(&.{});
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
                if (host.sticky_root != null) try host.renderSticky(&.{});
                return;
            }

            self.sticky_row_buffer.clearRetainingCapacity();
            const guides = switch (self.options.render_indent_guides) {
                .none => false,
                .always => true,
                .on_hover => self.sticky_hovered_index != null,
            };
            const template_id = if (self.dom_renderer) |renderer| renderer.template_id else 0;
            for (self.sticky_nodes.items, 0..) |sticky, index| {
                const visible_top = @ceil(sticky.position);
                const visible_bottom = @floor(sticky.position + sticky.height);
                if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
                const clipped_top = @max(visible_top, 0);
                const clipped_bottom = @min(visible_bottom, @as(f64, @floatFromInt(height)));
                if (clipped_bottom <= clipped_top) continue;
                try self.sticky_row_buffer.append(self.allocator, .{
                    .index = sticky.start_index,
                    .element = @ptrCast(sticky.node),
                    .top = clipped_top,
                    .height = clipped_bottom - clipped_top,
                    .template_id = template_id,
                    .focused = self.sticky_focused and self.sticky_focused_index == index,
                    .hovered = self.sticky_hovered_index != null and self.sticky_hovered_index.? == index,
                    .list_hovered = self.sticky_hovered_index != null,
                    .render_indent_guides = guides,
                    .last = last_painted.? == index,
                });
            }
            try host.renderSticky(self.sticky_row_buffer.items);
        }

        const SelectionSnapshot = struct {
            stack: [16]usize = undefined,
            heap: ?[]usize = null,
            len: usize = 0,

            fn capture(allocator: std.mem.Allocator, current: []const usize) SelectionSnapshot {
                var snap = SelectionSnapshot{ .len = current.len };
                if (current.len <= snap.stack.len) {
                    @memcpy(snap.stack[0..current.len], current);
                } else {
                    snap.heap = allocator.dupe(usize, current) catch null;
                }
                return snap;
            }

            fn deinit(self: *SelectionSnapshot, allocator: std.mem.Allocator) void {
                if (self.heap) |buf| allocator.free(buf);
            }

            fn eql(self: *const SelectionSnapshot, current: []const usize) bool {
                if (self.len != current.len) return false;
                if (self.len <= self.stack.len) {
                    return std.mem.eql(usize, self.stack[0..self.len], current);
                }
                const buf = self.heap orelse return false;
                return std.mem.eql(usize, buf, current);
            }
        };

        pub fn handleKey(self: *Self, event: *const ui.KeyEvent) bool {
            var prev = SelectionSnapshot.capture(self.allocator, self.widget.getSelection());
            defer prev.deinit(self.allocator);
            const handled = self.handleKeyInner(event);
            if (handled) {
                if (!prev.eql(self.widget.getSelection())) {
                    self.focus_index = self.widget.selection();
                    self.syncTraitsFromRendered();
                }
            }
            return handled;
        }

        fn handleKeyInner(self: *Self, event: *const ui.KeyEvent) bool {
            if (self.sticky_focused) {
                if (self.onStickyScrollKey(event)) return true;
            }
            if (self.options.enable_sticky_scroll and event.key == .page_up) {
                return self.widget.handleKeyWithPadding(event, self.sticky_height);
            }
            if (!self.widget.focused) return false;
            switch (event.key) {
                .left => {
                    const node = self.selection() orelse return true;
                    if (node.collapsible and !node.collapsed) {
                        _ = self.indexModel().setCollapsedNode(node, true, event.mods.alt) catch {};
                    } else if (node.parent) |parent| {
                        if (parent.parent != null) self.setSelectionNode(parent);
                    }
                    return true;
                },
                .right => {
                    const node = self.selection() orelse return true;
                    if (node.collapsible and node.collapsed) {
                        _ = self.indexModel().setCollapsedNode(node, false, event.mods.alt) catch {};
                    } else if (self.widget.selection()) |sel_idx| {
                        // Upstream checks whether a visible child is rendered
                        // right after `node` (`sel_idx + 1`), preventing
                        // selection loss when `children[0]` is filtered out.
                        if (sel_idx + 1 < self.rendered.items.len and self.rendered.items[sel_idx + 1].parent == node) {
                            self.setSelectionNode(self.rendered.items[sel_idx + 1]);
                        }
                    }
                    return true;
                },
                .char => |ch| {
                    if (ch == ' ' and !self.options.disable_expand_on_spacebar) {
                        const node = self.selection() orelse return true;
                        if (node.collapsible) {
                            _ = self.indexModel().setCollapsedNode(node, !node.collapsed, event.mods.alt) catch {};
                        }
                        return true;
                    }
                    return self.widget.handleKey(event);
                },
                else => return self.widget.handleKey(event),
            }
        }

        pub fn stickyRowForEvent(self: *const Self, event: *const ui.MouseEvent) ?usize {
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

        pub fn handleMouse(self: *Self, event: *const ui.MouseEvent) bool {
            var prev = SelectionSnapshot.capture(self.allocator, self.widget.getSelection());
            defer prev.deinit(self.allocator);
            const handled = self.handleMouseInner(event);
            if (handled and !prev.eql(self.widget.getSelection())) {
                if (event.kind == .down and event.button == .left and self.stickyRowForEvent(event) == null) {
                    self.focus_index = self.widget.eventIndex(event) orelse self.widget.selection();
                } else {
                    self.focus_index = self.widget.selection();
                }
                self.syncTraitsFromRendered();
            }
            return handled;
        }

        fn handleMouseInner(self: *Self, event: *const ui.MouseEvent) bool {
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
                    .wheel => {},
                    else => {},
                }
            } else if (event.kind == .move or event.kind == .down) {
                self.sticky_hovered_index = null;
            }

            if (event.kind == .down) self.clearStickyScrollFocus();
            return self.widget.handleMouse(event);
        }

        pub fn clearHover(self: *Self) void {
            self.sticky_hovered_index = null;
            self.widget.clearHover();
        }

        pub fn selectElementAt(self: *Self, event: *const ui.MouseEvent) ?T {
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

        pub fn selectionAnchor(self: *Self) ?struct { x: usize, y: usize } {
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

        pub fn selectedElement(self: *Self) ?T {
            const node = self.selection() orelse return null;
            return nodeElement(node);
        }

        pub fn setActivateHandler(
            self: *Self,
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.selection_context = context;
            self.on_activate = handler;
            self.widget.activation_context = @ptrCast(self);
            self.widget.on_activate = activateCallback;
        }

        fn activateCallback(context: ?*anyopaque, _: usize) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            const node = self.selection() orelse return;
            if (nodeElement(node)) |element| {
                if (self.on_activate) |handler| handler(self.selection_context, element);
            }
        }
    };
}
