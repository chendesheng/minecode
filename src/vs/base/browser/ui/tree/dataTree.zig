// Port of `src/vs/base/browser/ui/tree/dataTree.ts`.
//
// Terminal adaptation: this is the synchronous data-tree shell. Children are
// resolved eagerly from an `IDataSource`. The asynchronous data tree lives in
// `asyncDataTree.zig` and is used by the Explorer; this adapter remains the
// terminal `DataTree` for synchronous callers. The rendered view is the same
// `ObjectTree`/`AbstractTree` path as the object tree.
//
// Allocation optimization: `setInput` populates the underlying `ObjectTreeModel`
// directly through a comptime `DataSourceAdapter` instead of allocating an
// intermediate tree of `ObjectTreeElement` slices.
//
// Terminal adaptation: `abstract_tree.Options` is shared by every tree and is
// not generic over the element type, so the optional identity provider lives
// on the DataTree (`identity_provider`, the analogue of upstream
// `options.identityProvider`). Selection and focus are single rows, adapted
// from upstream's element sets. Zig has no optional positional argument, so
// the upstream `setInput(input, viewState)` overload is
// `setInputWithViewState`.

const std = @import("std");
const ui = @import("ui");
const object_tree = @import("./objectTree.zig");
const abstract_tree = @import("./abstractTree.zig");
const tree_mod = @import("./tree.zig");

pub fn DataTree(comptime T: type) type {
    const Tree = object_tree.ObjectTree(T);

    return struct {
        pub const Node = Tree.Model.Node;
        pub const View = Tree.View;
        pub const Navigator = Tree.Navigator;

        pub const DataSource = struct {
            context: *anyopaque,
            get_children: *const fn (context: *anyopaque, element: T) []const T,
            has_children: ?*const fn (context: *anyopaque, element: T) bool = null,
        };

        const DataSourceAdapter = struct {
            data_source: DataSource,
            model: *Tree.Model,

            pub fn getElement(_: DataSourceAdapter, item: T) ?T {
                return item;
            }

            pub fn getChildren(self: DataSourceAdapter, item: T) []const T {
                return self.data_source.get_children(self.data_source.context, item);
            }

            pub fn isCollapsible(self: DataSourceAdapter, item: T, child_count: usize) bool {
                if (self.data_source.has_children) |check| {
                    return check(self.data_source.context, item) or child_count > 0;
                }
                return child_count > 0;
            }

            pub fn isCollapsed(self: DataSourceAdapter, item: T) ?bool {
                if (self.model.nodes.get(item)) |old| return old.collapsed;
                return self.model.collapse_by_default;
            }
        };

        allocator: std.mem.Allocator,
        tree: *Tree,
        data_source: DataSource,
        input: ?T = null,
        /// Upstream DataTree options identity provider. Required by
        /// `getViewState` and `setInputWithViewState`.
        identity_provider: ?tree_mod.IdentityProvider(T) = null,
        selection_buffer: [1]T = undefined,
        focus_buffer: [1]T = undefined,

        pub fn init(
            allocator: std.mem.Allocator,
            user: []const u8,
            data_source: DataSource,
            collapse_by_default: bool,
            options: abstract_tree.Options,
        ) !*DataTree(T) {
            const self = try allocator.create(DataTree(T));
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .tree = try Tree.init(allocator, user, collapse_by_default, Tree.Options.fromViewOptions(options)),
                .data_source = data_source,
            };
            return self;
        }

        pub fn deinit(self: *DataTree(T)) void {
            self.tree.deinit();
            self.allocator.destroy(self);
        }

        pub fn setInput(self: *DataTree(T), input: ?T) !void {
            return self.setInputWithViewState(input, null);
        }

        /// Port of upstream `DataTree.setInput(input, viewState)`.
        pub fn setInputWithViewState(
            self: *DataTree(T),
            input: ?T,
            view_state: ?*const abstract_tree.AbstractTreeViewState,
        ) !void {
            if (view_state != null and self.identity_provider == null) {
                return error.TreeViewStateRequiresIdentityProvider;
            }
            self.input = input;
            if (input) |element| {
                const children = self.data_source.get_children(self.data_source.context, element);
                const adapter = DataSourceAdapter{
                    .data_source = self.data_source,
                    .model = self.tree.model,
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
                try self.tree.view.refresh();
                if (view_state) |state| {
                    try self.tree.view.restoreViewState(self.identity_provider.?, state);
                    return;
                }
            } else {
                try self.tree.setChildren(null, &.{});
            }
            self.tree.view.setSelectionNode(null);
        }

        pub fn getViewState(self: *DataTree(T)) !abstract_tree.AbstractTreeViewState {
            const identity = self.identity_provider orelse
                return error.TreeViewStateRequiresIdentityProvider;
            return self.tree.view.getViewState(identity);
        }

        pub fn getInput(self: *const DataTree(T)) ?T {
            return self.input;
        }

        pub fn updateChildren(self: *DataTree(T)) !void {
            try self.setInput(self.input);
        }

        pub fn count(self: *DataTree(T)) usize {
            return self.tree.count();
        }

        pub fn navigate(self: *DataTree(T), start: ?T) Navigator {
            return self.tree.navigate(start);
        }

        pub fn setCollapsed(self: *DataTree(T), element: ?T, collapsed: bool, recursive: bool) !bool {
            return self.tree.setCollapsed(element, collapsed, recursive);
        }

        pub fn collapse(self: *DataTree(T), element: T, recursive: bool) !bool {
            return self.tree.setCollapsed(element, true, recursive);
        }

        pub fn expand(self: *DataTree(T), element: T, recursive: bool) !bool {
            return self.tree.setCollapsed(element, false, recursive);
        }

        pub fn isCollapsed(self: *DataTree(T), element: ?T) bool {
            return self.tree.isCollapsed(element);
        }

        fn nodeForElement(self: *DataTree(T), element: ?T) ?*Node {
            const value = element orelse return null;
            return self.tree.model.getNode(value) catch null;
        }

        /// Port of upstream `AbstractTree.setSelection(elements)`, adapted to
        /// the terminal's single-selection row. Additional elements are
        /// ignored; an empty slice clears the selection.
        pub fn setSelection(self: *DataTree(T), elements: []const T) void {
            self.tree.view.setSelectionNode(if (elements.len == 0) null else self.nodeForElement(elements[0]));
        }

        /// Returns the single selected element, or an empty slice. The slice
        /// is owned by the tree and is overwritten by the next call.
        pub fn getSelection(self: *DataTree(T)) []const T {
            const element = self.tree.view.selectedElement() orelse return self.selection_buffer[0..0];
            self.selection_buffer[0] = element;
            return self.selection_buffer[0..1];
        }

        /// Port of upstream `AbstractTree.setFocus(elements)`. Named
        /// differently because the terminal `setFocus(bool)` selects the DOM
        /// focus. Only the first element is used by the single-focus model.
        pub fn setFocusElements(self: *DataTree(T), elements: []const T) void {
            self.tree.view.setFocusNode(if (elements.len == 0) null else self.nodeForElement(elements[0]));
        }

        /// Returns the single focused element, or an empty slice. The slice
        /// is owned by the tree and is overwritten by the next call.
        pub fn getFocus(self: *DataTree(T)) []const T {
            const element = self.tree.view.focusedElement() orelse return self.focus_buffer[0..0];
            self.focus_buffer[0] = element;
            return self.focus_buffer[0..1];
        }

        pub fn setFocus(self: *DataTree(T), focus: bool) void {
            self.tree.setFocus(focus);
        }

        pub fn setDomRenderer(self: *DataTree(T), renderer: ?@import("../list/list.zig").DomRenderer) void {
            self.tree.setDomRenderer(renderer);
        }

        pub fn renderDom(
            self: *DataTree(T),
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            try self.tree.renderDom(doc, parent, rect, background);
        }

        pub fn handleKey(self: *DataTree(T), event: *const ui.KeyEvent) bool {
            return self.tree.handleKey(event);
        }

        pub fn handleMouse(self: *DataTree(T), event: *const ui.MouseEvent) bool {
            return self.tree.handleMouse(event);
        }
    };
}
