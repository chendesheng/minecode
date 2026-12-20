// Port of `src/vs/base/browser/ui/tree/dataTree.ts`.
//
// Terminal adaptation: synchronous data-tree shell backed by `ObjectTree(T)`.
// Children are resolved eagerly from `DataSource` via a comptime
// `DataSourceAdapter` directly into `ObjectTreeModel.spliceNodeFrom` without
// intermediate `ObjectTreeElement` slices. `setInputWithViewState` resolves
// preserved collapse states in a single pass during construction, and
// `updateChildren` / `updateChildrenAt` refreshes in place without clearing
// selection or focus.

const std = @import("std");
const ui = @import("ui");
const object_tree = @import("./objectTree.zig");
const abstract_tree = @import("./abstractTree.zig");
const tree_mod = @import("./tree.zig");

pub fn DataTree(comptime T: type) type {
    const Tree = object_tree.ObjectTree(T);

    return struct {
        const Self = @This();

        pub const Node = Tree.Model.Node;
        pub const View = Tree.View;
        pub const Navigator = Tree.Navigator;

        pub const DataSource = struct {
            context: *anyopaque,
            get_children: *const fn (context: *anyopaque, element: T) []const T,
            has_children: ?*const fn (context: *anyopaque, element: T) bool = null,
        };

        const CollapseResolution = struct {
            collapsible: bool,
            collapsed: ?bool,
        };

        const DataSourceAdapter = struct {
            data_source: DataSource,
            model: *Tree.Model,
            identity_provider: ?tree_mod.IdentityProvider(T) = null,
            view_state: ?*const abstract_tree.AbstractTreeViewState = null,
            preserve_existing: bool = true,

            pub fn getElement(_: DataSourceAdapter, item: T) ?T {
                return item;
            }

            pub fn getChildren(self: DataSourceAdapter, item: T) []const T {
                return self.data_source.get_children(self.data_source.context, item);
            }

            pub fn resolveCollapse(self: DataSourceAdapter, item: T, child_count: usize) CollapseResolution {
                const has_children = if (self.data_source.has_children) |check|
                    check(self.data_source.context, item) or child_count > 0
                else
                    child_count > 0;

                // Single-pass view state restoration (matching upstream `dataTree.ts:55-68`).
                if (self.view_state) |state| {
                    if (self.identity_provider) |id_prov| {
                        const id = id_prov.get_id(id_prov.context, item);
                        if (state.expanded.get(id)) |expanded| {
                            return .{
                                .collapsible = has_children,
                                .collapsed = !expanded,
                            };
                        }
                    }
                    return .{
                        .collapsible = has_children,
                        .collapsed = if (has_children) self.model.collapse_by_default else null,
                    };
                }

                if (self.preserve_existing) {
                    if (self.model.nodes.get(item)) |old| {
                        return .{
                            .collapsible = has_children or old.collapsible,
                            .collapsed = old.collapsed,
                        };
                    }
                    if (self.identity_provider) |id_prov| {
                        const id = id_prov.get_id(id_prov.context, item);
                        if (self.model.nodes_by_identity.get(id)) |old| {
                            return .{
                                .collapsible = has_children or old.collapsible,
                                .collapsed = old.collapsed,
                            };
                        }
                    }
                }

                return .{
                    .collapsible = has_children,
                    .collapsed = if (has_children) self.model.collapse_by_default else null,
                };
            }
        };

        allocator: std.mem.Allocator,
        tree: *Tree,
        data_source: DataSource,
        input: ?T = null,
        /// Upstream DataTree options identity provider. Forwarded to the
        /// underlying model and view when synced or via `setIdentityProvider`.
        identity_provider: ?tree_mod.IdentityProvider(T) = null,
        focus_buffer: [1]T = undefined,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            data_source: DataSource,
            collapse_by_default: bool,
            options: abstract_tree.Options,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .tree = try Tree.init(allocator, user, collapse_by_default, Tree.Options.fromViewOptions(options)),
                .data_source = data_source,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.tree.deinit();
            self.allocator.destroy(self);
        }

        fn syncIdentityProvider(self: *Self) void {
            self.tree.identity_provider = self.identity_provider;
            self.tree.model.identity_provider = self.identity_provider;
            self.tree.view.identity_provider = self.identity_provider;
        }

        pub fn setIdentityProvider(self: *Self, provider: ?tree_mod.IdentityProvider(T)) void {
            self.identity_provider = provider;
            self.syncIdentityProvider();
        }

        pub fn setSorter(self: *Self, sorter: ?tree_mod.TreeSorter(T)) void {
            self.tree.model.sorter = sorter;
        }

        pub fn resort(self: *Self, element: ?T, recursive: bool) !void {
            try self.tree.resort(element, recursive);
        }

        pub fn setInput(self: *Self, input: ?T) !void {
            return self.setInputWithViewState(input, null);
        }

        /// Port of upstream `DataTree.setInput(input, viewState)` in a single
        /// tree-construction pass (no double refresh).
        pub fn setInputWithViewState(
            self: *Self,
            input: ?T,
            view_state: ?*const abstract_tree.AbstractTreeViewState,
        ) !void {
            if (view_state != null and self.identity_provider == null) {
                return error.TreeViewStateRequiresIdentityProvider;
            }
            self.syncIdentityProvider();
            self.input = input;
            if (input) |element| {
                const children = self.data_source.get_children(self.data_source.context, element);
                const adapter = DataSourceAdapter{
                    .data_source = self.data_source,
                    .model = self.tree.model,
                    .identity_provider = self.identity_provider,
                    .view_state = view_state,
                    .preserve_existing = view_state == null,
                };
                try self.tree.model.spliceNodeFrom(
                    self.tree.model.model.root,
                    0,
                    std.math.maxInt(usize),
                    children,
                    adapter,
                    .{},
                    true,
                );
                if (self.tree.model.sorter != null) {
                    try self.tree.resort(null, true);
                }
                if (view_state) |state| {
                    if (state.selections.items.len > 1) {
                        var selected_indices: std.ArrayList(usize) = .empty;
                        defer selected_indices.deinit(self.allocator);
                        for (state.selections.items) |id| {
                            if (self.tree.model.nodes_by_identity.get(id)) |node| {
                                if (self.tree.model.getListIndexNode(node)) |idx| {
                                    try selected_indices.append(self.allocator, idx);
                                }
                            }
                        }
                        self.tree.view.setSelectionIndices(selected_indices.items);
                    } else if (state.selection) |sel_id| {
                        self.tree.view.setSelectionNodeNoReveal(self.tree.model.nodes_by_identity.get(sel_id));
                    } else {
                        self.tree.view.setSelectionNodeNoReveal(null);
                    }
                    if (state.focus) |focus_id| {
                        self.tree.view.setFocusNode(self.tree.model.nodes_by_identity.get(focus_id));
                    } else {
                        self.tree.view.setFocusNode(null);
                    }
                    self.tree.view.widget.view.setScrollTop(state.scroll_top);
                    return;
                }
            } else {
                try self.tree.setChildren(null, &.{});
            }
            self.tree.view.setSelectionNodeNoReveal(null);
        }

        pub fn getViewState(self: *Self) !abstract_tree.AbstractTreeViewState {
            const identity = self.identity_provider orelse
                return error.TreeViewStateRequiresIdentityProvider;
            return self.tree.view.getViewState(identity);
        }

        pub fn getInput(self: *const Self) ?T {
            return self.input;
        }

        /// Port of upstream `DataTree.updateChildren(element)`: refreshes the
        /// entire input (when `null`) or a single subtree without clearing
        /// selection or focus.
        pub fn updateChildrenAt(self: *Self, element: ?T) !void {
            const root_input = self.input orelse return error.TreeInputNotSet;
            self.syncIdentityProvider();
            const target_element = element orelse root_input;
            const parent_node = if (element) |el|
                try self.tree.model.getNode(el)
            else
                self.tree.model.model.root;
            const children = self.data_source.get_children(self.data_source.context, target_element);
            const adapter = DataSourceAdapter{
                .data_source = self.data_source,
                .model = self.tree.model,
                .identity_provider = self.identity_provider,
                .view_state = null,
                .preserve_existing = true,
            };
            try self.tree.model.spliceNodeFrom(
                parent_node,
                0,
                std.math.maxInt(usize),
                children,
                adapter,
                .{},
                true,
            );
            if (self.tree.model.sorter != null) {
                try self.tree.resort(element, true);
            }
        }

        pub fn updateChildren(self: *Self) !void {
            if (self.input == null) {
                try self.tree.setChildren(null, &.{});
                return;
            }
            try self.updateChildrenAt(null);
        }

        pub fn count(self: *const Self) usize {
            return self.tree.count();
        }

        pub fn navigate(self: *Self, start: ?T) Navigator {
            return self.tree.navigate(start);
        }

        pub fn setCollapsed(self: *Self, element: ?T, collapsed: ?bool, recursive: bool) !bool {
            return self.tree.setCollapsed(element, collapsed, recursive);
        }

        pub fn collapse(self: *Self, element: T, recursive: bool) !bool {
            return self.tree.setCollapsed(element, true, recursive);
        }

        pub fn expand(self: *Self, element: T, recursive: bool) !bool {
            return self.tree.setCollapsed(element, false, recursive);
        }

        pub fn isCollapsed(self: *Self, element: ?T) bool {
            return self.tree.isCollapsed(element);
        }

        pub fn expandTo(self: *Self, element: T) !void {
            try self.tree.expandTo(element);
        }

        pub fn collapseAll(self: *Self) void {
            self.tree.view.collapseAll();
        }

        pub fn setFilter(self: *Self, filter: ?tree_mod.TreeFilter(T)) !void {
            try self.tree.setFilter(filter);
        }

        pub fn refilter(self: *Self) !void {
            try self.tree.refilter();
        }

        pub fn updateOptions(self: *Self, update: abstract_tree.OptionsUpdate) void {
            self.tree.updateOptions(update);
        }

        fn nodeForElement(self: *Self, element: ?T) ?*Node {
            const value = element orelse return null;
            return self.tree.model.getNode(value) catch null;
        }

        /// Port of upstream `AbstractTree.setSelection(elements)` with full
        /// multi-selection support.
        pub fn setSelection(self: *Self, elements: []const T) void {
            self.tree.setSelection(elements);
        }

        /// Returns the selected elements. The slice is owned by the tree and
        /// overwritten by the next call.
        pub fn getSelection(self: *Self) []const T {
            return self.tree.getSelection();
        }

        pub fn setFocusElements(self: *Self, elements: []const T) void {
            self.tree.view.setFocusNode(if (elements.len == 0) null else self.nodeForElement(elements[0]));
        }

        pub fn getFocus(self: *Self) []const T {
            const element = self.tree.view.focusedElement() orelse return self.focus_buffer[0..0];
            self.focus_buffer[0] = element;
            return self.focus_buffer[0..1];
        }

        pub fn setFocus(self: *Self, focus: bool) void {
            self.tree.setFocus(focus);
        }

        pub fn setDomRenderer(self: *Self, renderer: ?@import("../list/list.zig").DomRenderer) void {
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

        pub fn handleKey(self: *Self, event: *const ui.KeyEvent) bool {
            return self.tree.handleKey(event);
        }

        pub fn handleMouse(self: *Self, event: *const ui.MouseEvent) bool {
            return self.tree.handleMouse(event);
        }

        pub fn setActivateHandler(
            self: *Self,
            context: ?*anyopaque,
            handler: *const fn (context: ?*anyopaque, element: T) void,
        ) void {
            self.tree.setActivateHandler(context, handler);
        }
    };
}
