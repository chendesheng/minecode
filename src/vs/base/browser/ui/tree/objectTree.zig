// Port of `src/vs/base/browser/ui/tree/objectTree.ts`.
//
// Terminal adaptation: wraps the ported `ObjectTreeModel` and `AbstractTree`.
// Sorter options are not part of this terminal subset yet; tree options
// (indent, indent guides and sticky scroll) are passed through. The shared
// `abstract_tree.Options` is not generic over the element type, so the typed
// `identity_provider` option lives on `ObjectTree.Options` and is installed on
// the view, mirroring upstream's `IAbstractTreeOptions.identityProvider`.

const std = @import("std");
const ui = @import("ui");
const list = @import("../list/list.zig");
const tree = @import("./tree.zig");
const object_model = @import("./objectTreeModel.zig");
const abstract_tree = @import("./abstractTree.zig");

pub fn ObjectTree(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Model = object_model.ObjectTreeModel(T);
        pub const View = abstract_tree.AbstractTree(T);
        pub const Element = object_model.ObjectTreeElement(T);
        pub const ElementType = T;
        pub const Navigator = abstract_tree.TreeNavigatorFor(Self);

        /// Port of upstream `IObjectTreeOptions<T>` for this terminal subset:
        /// the shared tree options plus the element-typed identity provider.
        pub const Options = struct {
            indent: usize = 2,
            render_indent_guides: abstract_tree.RenderIndentGuides = .on_hover,
            enable_sticky_scroll: bool = false,
            sticky_scroll_max_item_count: usize = 7,
            sticky_scroll_max_node_height: ?f64 = null,
            sticky_scroll_node_source_range_provider: ?abstract_tree.StickyScrollNodeSourceRangeProvider = null,
            multiple_selection_support: bool = true,
            expand_only_on_twistie_click: bool = false,
            identity_provider: ?tree.IdentityProvider(T) = null,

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
        ) !*ObjectTree(T) {
            const self = try allocator.create(ObjectTree(T));
            errdefer allocator.destroy(self);
            const model = try allocator.create(Model);
            errdefer allocator.destroy(model);
            model.* = try Model.init(allocator, user, collapse_by_default);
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

        pub fn deinit(self: *ObjectTree(T)) void {
            self.view.deinit();
            self.model.deinit();
            self.allocator.destroy(self.model);
            self.allocator.destroy(self);
        }

        pub fn setChildren(self: *ObjectTree(T), element: ?T, children: []const Element) !void {
            try self.model.setChildren(element, children);
            try self.view.refresh();
        }

        pub fn count(self: *ObjectTree(T)) usize {
            return self.view.count();
        }

        /// Port of the model's `getListIndex(start)` support used by
        /// `TreeNavigator`: only rendered (visible and revealed) nodes have a
        /// list index.
        pub fn renderedItem(self: *ObjectTree(T), index: usize) ?T {
            if (index >= self.view.rendered.items.len) return null;
            return self.view.rendered.items[index].element;
        }

        /// Port of `AbstractTree.navigate(start)` from `abstractTree.ts`.
        pub fn navigate(self: *ObjectTree(T), start: ?T) Navigator {
            var index: isize = -1;
            if (start) |element| {
                index = if (self.model.getListIndex(element) catch null) |value| @intCast(value) else -1;
            }
            return .{ .tree = self, .index = index };
        }

        pub fn hasElement(self: *ObjectTree(T), element: T) bool {
            return self.model.has(element);
        }

        pub fn getListRenderCount(self: *ObjectTree(T), element: ?T) !usize {
            return self.model.getListRenderCount(element);
        }

        pub fn isCollapsed(self: *ObjectTree(T), element: ?T) bool {
            return self.model.isCollapsed(element);
        }

        pub fn setCollapsed(self: *ObjectTree(T), element: ?T, collapsed: bool, recursive: bool) !bool {
            const changed = try self.model.setCollapsed(element, collapsed, recursive);
            if (changed) try self.view.refresh();
            return changed;
        }

        /// Port of `AbstractTree.updateOptions`: update the view options
        /// while keeping the construction-time identity provider.
        pub fn updateOptions(self: *ObjectTree(T), update: OptionsUpdate) void {
            self.view.updateOptions(update);
        }

        pub fn refilter(self: *ObjectTree(T)) !void {
            try self.model.refilter();
            try self.view.refresh();
        }

        pub fn setFilter(self: *ObjectTree(T), filter: ?tree.TreeFilter(T)) !void {
            if (filter) |value| {
                self.filter_adapter = .{ .tree_filter = value };
                try self.model.setFilter(.{
                    .context = &self.filter_adapter,
                    .filter = FilterAdapter.filter,
                });
            } else {
                try self.model.setFilter(null);
            }
            try self.view.refresh();
        }

        pub fn selection(self: *ObjectTree(T)) ?*Model.Node {
            return self.view.selection();
        }

        pub fn getSelection(self: *ObjectTree(T)) []const T {
            return self.view.getSelection();
        }

        pub fn setSelection(self: *ObjectTree(T), elements: []const T) void {
            self.view.setSelection(elements);
        }

        /// Port of `ObjectTree.rerender(element)`: rebuilding the projection
        /// re-renders the current rows while identity traits keep selection.
        pub fn rerender(self: *ObjectTree(T), element: ?T) void {
            if (element) |value| {
                self.model.rerender(value) catch return;
            } else {
                self.view.widget.rerender() catch {};
            }
            self.view.refresh() catch {};
        }

        pub fn setFocus(self: *ObjectTree(T), focus: bool) void {
            self.view.setFocus(focus);
        }

        pub fn setDomRenderer(self: *ObjectTree(T), renderer: ?list.DomRenderer) void {
            self.view.setDomRenderer(renderer);
        }

        pub fn renderDom(
            self: *ObjectTree(T),
            doc: *ui.Document,
            parent: *ui.Node,
            rect: ui.Rect,
            background: ?ui.Color,
        ) !void {
            try self.view.renderDom(doc, parent, rect, background);
        }

        pub fn handleKey(self: *ObjectTree(T), event: *const ui.KeyEvent) bool {
            return self.view.handleKey(event);
        }

        pub fn handleMouse(self: *ObjectTree(T), event: *const ui.MouseEvent) bool {
            return self.view.handleMouse(event);
        }
    };
}

pub fn ObjectTreeElement(comptime T: type) type {
    return @import("./objectTreeModel.zig").ObjectTreeElement(T);
}
