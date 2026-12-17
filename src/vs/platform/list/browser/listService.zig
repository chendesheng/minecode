// Port of ListService from src/vs/platform/list/browser/listService.ts.
// Native list/tree adapters emit focus and disposal at their actual lifetime
// boundaries instead of the browser's DOM focus and dispose events.
const std = @import("std");
const ui = @import("ui");
const Emitter = @import("../../../base/common/event.zig").Emitter;
const SignalSubscription = @import("../../../base/common/event.zig").SignalSubscription;
const list_mod = @import("../../../base/browser/ui/list/list.zig");
const list_widget_mod = @import("../../../base/browser/ui/list/listWidget.zig");
const list_paging = @import("../../../base/browser/ui/list/listPaging.zig");
const table_mod = @import("../../../base/browser/ui/table/tableWidget.zig");
const abstract_tree = @import("../../../base/browser/ui/tree/abstractTree.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const configuration = @import("../../configuration/common/configuration.zig");
const instantiation = @import("../../instantiation/common/instantiation.zig");

pub const multiple_select_modifier_setting_key = "workbench.list.multiSelectModifier";
pub const horizontal_scrolling_setting_key = "workbench.list.horizontalScrolling";
pub const mouse_wheel_scroll_sensitivity_setting_key = "workbench.list.mouseWheelScrollSensitivity";
pub const fast_scroll_sensitivity_setting_key = "workbench.list.fastScrollSensitivity";
pub const scroll_by_page_setting_key = "workbench.list.scrollByPage";
pub const smooth_scrolling_setting_key = "workbench.list.smoothScrolling";
pub const type_navigation_mode_setting_key = "workbench.list.typeNavigationMode";
pub const list_type_navigation_mode_context_key = "listTypeNavigationMode";
pub const list_automatic_keyboard_navigation_context_key = "listAutomaticKeyboardNavigation";
pub const default_find_mode_setting_key = "workbench.list.defaultFindMode";
pub const default_find_match_type_setting_key = "workbench.list.defaultFindMatchType";
pub const keyboard_navigation_setting_key = "workbench.list.keyboardNavigation";
pub const open_mode_setting_key = "workbench.list.openMode";
pub const tree_expand_mode_setting_key = "workbench.tree.expandMode";
pub const tree_indent_setting_key = "workbench.tree.indent";
pub const tree_render_indent_guides_setting_key = "workbench.tree.renderIndentGuides";
pub const tree_enable_sticky_scroll_setting_key = "workbench.tree.enableStickyScroll";

pub const TreeFindMode = abstract_tree.TreeFindMode;
pub const TreeFindMatchType = abstract_tree.TreeFindMatchType;

pub const TreeExpandMode = enum { single_click, double_click };

/// Shared `workbenchTreeDataPreamble` tree settings. `expand_only_on_twistie_click`
/// mirrors upstream's option derived from `workbench.tree.expandMode`.
pub const WorkbenchTreeSettings = struct {
    indent: usize = 2,
    render_indent_guides: abstract_tree.RenderIndentGuides = .on_hover,
    expand_only_on_twistie_click: bool = false,
    enable_sticky_scroll: bool = true,

    pub fn read(configuration_service: configuration.IConfigurationService) WorkbenchTreeSettings {
        var result = WorkbenchTreeSettings{};
        if (configuration_service.getValue(tree_indent_setting_key)) |value| switch (value.*) {
            .integer => |raw| {
                if (raw > 0) result.indent = std.math.clamp(@as(usize, @intCast(raw)), 1, 6);
            },
            else => {},
        };
        if (configuration_service.getString(tree_render_indent_guides_setting_key)) |text| {
            result.render_indent_guides = abstract_tree.RenderIndentGuides.fromString(text);
        }
        if (configuration_service.getString(tree_expand_mode_setting_key)) |text| {
            result.expand_only_on_twistie_click = std.mem.eql(u8, text, "doubleClick");
        }
        result.enable_sticky_scroll = configuration_service.getBool(tree_enable_sticky_scroll_setting_key, true);
        return result;
    }
};

/// Fields supplied explicitly by a tree owner stay outside the shared
/// configuration update.
pub const WorkbenchTreeOptionOverrides = struct {
    indent: bool = false,
    render_indent_guides: bool = false,
    expand_only_on_twistie_click: bool = false,
    enable_sticky_scroll: bool = false,
};

pub fn workbenchTreeOptionsUpdate(
    settings: WorkbenchTreeSettings,
    overrides: WorkbenchTreeOptionOverrides,
) abstract_tree.OptionsUpdate {
    return .{
        .indent = if (overrides.indent) null else settings.indent,
        .render_indent_guides = if (overrides.render_indent_guides) null else settings.render_indent_guides,
        .expand_only_on_twistie_click = if (overrides.expand_only_on_twistie_click)
            null
        else
            settings.expand_only_on_twistie_click,
        .enable_sticky_scroll = if (overrides.enable_sticky_scroll) null else settings.enable_sticky_scroll,
    };
}

pub fn affectsWorkbenchTreeSettings(change: configuration.Change) bool {
    if (change.keys.len == 0) return true;
    return configuration.affectsConfiguration(change, tree_expand_mode_setting_key) or
        configuration.affectsConfiguration(change, tree_indent_setting_key) or
        configuration.affectsConfiguration(change, tree_render_indent_guides_setting_key) or
        configuration.affectsConfiguration(change, tree_enable_sticky_scroll_setting_key);
}

/// Upstream `TypeNavigationMode` from `base/browser/ui/list/listWidget.ts`.
pub const TypeNavigationMode = enum { automatic, trigger };

pub const ExpandSelectionDirection = enum { up, down };

pub const ListScrollBoundary = enum { none, top, bottom, both };

pub const TreeElementState = struct {
    can_collapse: bool = false,
    has_parent: bool = false,
    can_expand: bool = false,
    has_child: bool = false,
};

pub const scroll_at_boundary_context_key = "listScrollAtBoundary";
const scroll_at_boundary_top = contextkey.Expr{ .Equals = .{ .key = scroll_at_boundary_context_key, .value = .{ .string = "top" } } };
const scroll_at_boundary_bottom = contextkey.Expr{ .Equals = .{ .key = scroll_at_boundary_context_key, .value = .{ .string = "bottom" } } };
const scroll_at_boundary_both = contextkey.Expr{ .Equals = .{ .key = scroll_at_boundary_context_key, .value = .{ .string = "both" } } };
pub const scroll_at_top_context_key = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &scroll_at_boundary_top, &scroll_at_boundary_both }) };
pub const scroll_at_bottom_context_key = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &scroll_at_boundary_bottom, &scroll_at_boundary_both }) };

pub fn scrollBoundaryFor(scroll_top: f64, scroll_height: f64, render_height: f64) ListScrollBoundary {
    const at_top = scroll_top == 0;
    const at_bottom = scroll_height - render_height - scroll_top < 1;
    if (at_top and at_bottom) return .both;
    if (at_top) return .top;
    if (at_bottom) return .bottom;
    return .none;
}

pub fn treeElementStateFromNode(node: anytype) ?TreeElementState {
    const focused = node orelse return null;
    return .{
        .can_collapse = focused.collapsible and !focused.collapsed,
        .has_parent = focused.parent != null and focused.parent.?.element != null,
        .can_expand = focused.collapsible and focused.collapsed,
        .has_child = focused.children.items.len > 0,
    };
}

/// Terminal counterpart of the browser's `SelectionKeyboardEvent`. Upstream
/// attaches `preserveFocus`, `pinned` and `__forceEvent` to a KeyboardEvent
/// passed to selection APIs; the terminal key event carries those fields so
/// selection commands still receive the same typed metadata.
pub const SelectionKeyboardEvent = ui.KeyEvent;

pub fn getSelectionKeyboardEvent(preserve_focus: ?bool, pinned: ?bool) SelectionKeyboardEvent {
    var event: SelectionKeyboardEvent = .{ .key = .enter };
    event.setSelectionMetadata(preserve_focus, pinned, true);
    return event;
}

pub fn getSelectionKeyboardEventWithKey(key: ui.Key, preserve_focus: ?bool, pinned: ?bool) SelectionKeyboardEvent {
    var event = getSelectionKeyboardEvent(preserve_focus, pinned);
    event.key = key;
    return event;
}

pub const Navigation = enum {
    focus_previous,
    focus_next,
    focus_first,
    focus_last,
    focus_previous_page,
    focus_next_page,
    collapse,
    expand,
    toggle_expand,
    select,
    focus_parent,
    select_preserve_focus,

    /// The native List/Tree controllers already implement these keyboard
    /// operations. Translate the portable command into that input contract.
    pub fn key(self: Navigation) ui.Key {
        return switch (self) {
            .focus_previous => .up,
            .focus_next => .down,
            .focus_first => .home,
            .focus_last => .end,
            .focus_previous_page => .page_up,
            .focus_next_page => .page_down,
            .collapse => .left,
            .expand => .right,
            .toggle_expand => .{ .char = ' ' },
            .select, .select_preserve_focus => .enter,
            .focus_parent => .left,
        };
    }

    /// Selection commands carry the upstream SelectionKeyboardEvent metadata;
    /// other navigation commands are plain key events.
    pub fn keyboardEvent(self: Navigation, preserve_focus: ?bool, pinned: ?bool) ui.KeyEvent {
        if (self == .select) return getSelectionKeyboardEventWithKey(self.key(), preserve_focus, pinned);
        if (self == .select_preserve_focus) return getSelectionKeyboardEventWithKey(self.key(), true, null);
        return .{ .key = self.key() };
    }
};

pub const ResourceNavigatorOptions = struct {
    configuration: ?configuration.IConfigurationService = null,
    open_on_single_click: ?bool = null,
};

pub const OpenEventEditorOptions = struct {
    preserve_focus: bool = false,
    pinned: bool = false,
    reveal_if_visible: bool = true,
};

pub const OpenEventBrowserEvent = union(enum) {
    keyboard: ui.KeyEvent,
    mouse: ui.MouseEvent,
};

pub fn OpenEvent(comptime T: type) type {
    return struct {
        editor_options: OpenEventEditorOptions,
        side_by_side: bool,
        element: T,
        browser_event: ?OpenEventBrowserEvent = null,
    };
}

/// Port of `ResourceNavigator` from `platform/list/browser/listService.ts`.
/// Browser event emitters are replaced by explicit terminal-keyboard/mouse
/// entry points; owners supply selection getters because the terminal list
/// stores element pointers externally from its generic ListWidget.
pub fn ResourceNavigator(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        context: *anyopaque,
        get_selected_element: *const fn (context: *anyopaque) ?T,
        get_selection_count: *const fn (context: *anyopaque) usize,
        configuration_service: ?configuration.IConfigurationService = null,
        configuration_listener: ?SignalSubscription = null,
        open_on_single_click: bool = true,
        on_did_open: Emitter(OpenEvent(T)),

        pub fn init(
            allocator: std.mem.Allocator,
            context: *anyopaque,
            get_selected_element: *const fn (context: *anyopaque) ?T,
            get_selection_count: *const fn (context: *anyopaque) usize,
            options: ResourceNavigatorOptions,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .context = context,
                .get_selected_element = get_selected_element,
                .get_selection_count = get_selection_count,
                .on_did_open = Emitter(OpenEvent(T)).init(allocator),
            };
            if (options.open_on_single_click) |value| {
                self.open_on_single_click = value;
            } else if (options.configuration) |service| {
                self.configuration_service = service;
                self.open_on_single_click = self.readOpenMode();
                if (service.on_did_change_configuration) |changes| {
                    self.configuration_listener = changes.listenDisposable(self, onConfigurationChanged) catch null;
                }
            }
            return self;
        }

        fn readOpenMode(self: *const Self) bool {
            const service = self.configuration_service orelse return true;
            const value = service.getString(open_mode_setting_key) orelse return true;
            return !std.mem.eql(u8, value, "doubleClick");
        }

        fn onConfigurationChanged(change: configuration.Change, self: *Self) !void {
            if (configuration.affectsConfiguration(change, open_mode_setting_key)) {
                self.open_on_single_click = self.readOpenMode();
            }
        }

        fn fireOpen(
            self: *Self,
            element: ?T,
            preserve_focus: bool,
            pinned: bool,
            side_by_side: bool,
            browser_event: ?OpenEventBrowserEvent,
        ) void {
            const selected = element orelse return;
            self.on_did_open.fire(.{
                .editor_options = .{
                    .preserve_focus = preserve_focus,
                    .pinned = pinned,
                    .reveal_if_visible = true,
                },
                .side_by_side = side_by_side,
                .element = selected,
                .browser_event = browser_event,
            }) catch {};
        }

        pub fn onSelectionFromKeyboard(self: *Self, event: *const ui.KeyEvent) void {
            if (self.get_selection_count(self.context) != 1) return;
            const preserve_focus = event.selectionPreserveFocus() orelse true;
            const pinned = event.selectionPinned() orelse !preserve_focus;
            self.fireOpen(
                self.get_selected_element(self.context),
                preserve_focus,
                pinned,
                false,
                .{ .keyboard = event.* },
            );
        }

        pub fn onPointer(self: *Self, event: *const ui.MouseEvent) void {
            if (!self.open_on_single_click or event.detail == 2) return;
            self.fireOpen(
                self.get_selected_element(self.context),
                true,
                event.button == .middle,
                event.mods.ctrl or event.mods.alt,
                .{ .mouse = event.* },
            );
        }

        pub fn onMouseDblClick(self: *Self, event: *const ui.MouseEvent) void {
            self.fireOpen(
                self.get_selected_element(self.context),
                false,
                true,
                event.mods.ctrl or event.mods.alt,
                .{ .mouse = event.* },
            );
        }

        pub fn dispose(self: *Self) void {
            if (self.configuration_listener) |listener| listener.dispose();
            self.configuration_listener = null;
            self.on_did_open.deinit();
            self.allocator.destroy(self);
        }
    };
}

/// List-backed ResourceNavigator adapter. Selection callbacks are supplied by
/// the owner because ListWidget stores only opaque element pointers.
pub fn ListResourceNavigator(comptime T: type) type {
    return struct {
        const Self = @This();
        const Base = ResourceNavigator(T);

        allocator: std.mem.Allocator,
        widget: *list_widget_mod.ListWidget,
        element_context: *anyopaque,
        get_element: *const fn (context: *anyopaque, index: usize) ?T,
        navigator: *Base,

        pub fn init(
            allocator: std.mem.Allocator,
            widget: *list_widget_mod.ListWidget,
            element_context: *anyopaque,
            get_element: *const fn (context: *anyopaque, index: usize) ?T,
            options: ResourceNavigatorOptions,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .widget = widget,
                .element_context = element_context,
                .get_element = get_element,
                .navigator = undefined,
            };
            self.navigator = try Base.init(allocator, self, selectedElement, selectionCount, options);
            widget.resource_navigator = .{
                .context = self,
                .selection_from_keyboard = selectionFromKeyboard,
                .pointer = onPointer,
                .mouse_double_click = onMouseDblClick,
            };
            return self;
        }

        fn selectedElement(context: *anyopaque) ?T {
            const self: *Self = @ptrCast(@alignCast(context));
            const selection = self.widget.getSelection();
            if (selection.len == 0) return null;
            return self.get_element(self.element_context, selection[0]);
        }

        fn selectionCount(context: *anyopaque) usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.widget.getSelection().len;
        }

        fn selectionFromKeyboard(context: *anyopaque, event: *const ui.KeyEvent) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.navigator.onSelectionFromKeyboard(event);
        }

        fn onPointer(context: *anyopaque, event: *const ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.navigator.onPointer(event);
        }

        fn onMouseDblClick(context: *anyopaque, event: *const ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.navigator.onMouseDblClick(event);
        }

        pub fn dispose(self: *Self) void {
            if (self.widget.resource_navigator) |hooks| {
                if (hooks.context == @as(*anyopaque, @ptrCast(self))) self.widget.resource_navigator = null;
            }
            self.navigator.dispose();
            self.allocator.destroy(self);
        }
    };
}

pub const ListFocus = struct {
    focused: bool = false,
    on_did_focus: Emitter(void),
    on_did_change: Emitter(void),
    on_did_change_selection: Emitter(void),
    on_did_change_scroll: Emitter(void),
    on_did_dispose: Emitter(void),

    pub fn init(allocator: std.mem.Allocator) ListFocus {
        return .{
            .on_did_focus = .init(allocator),
            .on_did_change = .init(allocator),
            .on_did_change_selection = .init(allocator),
            .on_did_change_scroll = .init(allocator),
            .on_did_dispose = .init(allocator),
        };
    }

    pub fn setFocused(self: *ListFocus, focused: bool) void {
        if (self.focused == focused) return;
        self.focused = focused;
        if (focused) self.on_did_focus.fire({}) catch {};
        self.on_did_change.fire({}) catch {};
    }

    /// Upstream `WorkbenchList` also re-evaluates `listHasSelectionOrFocus`
    /// from `onDidChangeSelection`. The terminal list owners report their
    /// single-selection changes through the focus handle they already own.
    pub fn notifySelectionChanged(self: *ListFocus) void {
        self.on_did_change_selection.fire({}) catch {};
    }

    pub fn notifyScrollChanged(self: *ListFocus) void {
        self.on_did_change_scroll.fire({}) catch {};
    }

    pub fn deinit(self: *ListFocus) void {
        self.on_did_dispose.fire({}) catch {};
        self.on_did_focus.deinit();
        self.on_did_change.deinit();
        self.on_did_change_selection.deinit();
        self.on_did_change_scroll.deinit();
        self.on_did_dispose.deinit();
    }
};

pub const WorkbenchListWidget = struct {
    context: *anyopaque,
    focus: *ListFocus,
    run: *const fn (*anyopaque, Navigation) anyerror!void,
    /// The low-level list whose mouse selection follows the shared
    /// configuration-driven `MultipleSelectionController`. Upstream every
    /// `WorkbenchList` wrapper owns its controller; terminal list owners that
    /// expose their underlying `ListWidget` receive the service-owned one.
    list_widget: ?*list_widget_mod.ListWidget = null,
    /// Upstream `WorkbenchList` keeps the original `options.horizontalScrolling`.
    /// null follows `workbench.list.horizontalScrolling`; a non-null value is
    /// the wrapper's explicit option and ignores later configuration changes.
    horizontal_scrolling: ?bool = null,
    /// Option sink for owners whose scroll surface is not one ListWidget -
    /// for example the breadcrumb picker shell owns two trees and quick input
    /// owns its own scrollbar state. Called alongside `list_widget` whenever
    /// configuration-driven options are applied.
    update_options: ?*const fn (context: *anyopaque, options: list_widget_mod.OptionsUpdate) anyerror!void = null,
    /// Shared `workbench.tree.*` settings sink for AbstractTree-backed
    /// owners. `tree_options_overrides` keeps owner-supplied explicit options.
    update_tree_options: ?*const fn (context: *anyopaque, update: abstract_tree.OptionsUpdate) anyerror!void = null,
    tree_options_overrides: WorkbenchTreeOptionOverrides = .{},
    /// Optional type-navigation support. The terminal host owns the `/` input,
    /// matching and input row; the focused widget supplies its visible rows.
    type_navigation: ?ListTypeNavigation = null,
    /// Whether this widget's single-selection model currently has a
    /// selection. Upstream binds `listHasSelectionOrFocus` to
    /// `selection.length > 0 || focus.length > 0`.
    has_selection: ?*const fn (context: *anyopaque) bool = null,
    /// Number of rows in this widget's selection array.
    selection_count: ?*const fn (context: *anyopaque) usize = null,
    /// Whether the widget has an active focus row. The workbench list focus
    /// scope (`ListFocus.focused`) is separate from the focus trait array.
    has_focus: ?*const fn (context: *anyopaque) bool = null,
    /// Whether the tree's sticky-scroll widget currently owns the focus row.
    sticky_scroll_focused: ?*const fn (context: *anyopaque) bool = null,
    on_did_change_sticky_scroll_focused: ?*Emitter(bool) = null,
    /// Focus/selection snapshots for upstream `updateFocus`. Tree wrappers
    /// expose their independent focus trait; owners without a focus separate
    /// from selection leave these null and retain the previous navigation path.
    focus_index: ?*const fn (context: *anyopaque) ?usize = null,
    selection_indices: ?*const fn (context: *anyopaque) []const usize = null,
    set_selection_indices: ?*const fn (context: *anyopaque, indices: []const usize) void = null,
    /// Array-based focus hooks for List-backed wrappers. Tree wrappers keep
    /// `focus_index` above for their single terminal focus trait.
    focus_indices: ?*const fn (context: *anyopaque) []const usize = null,
    set_focus_indices: ?*const fn (context: *anyopaque, indices: []const usize) void = null,
    /// Tree-only navigation capabilities used by the upstream list commands.
    focus_parent: ?*const fn (context: *anyopaque) void = null,
    collapse_all: ?*const fn (context: *anyopaque) void = null,
    collapse_all_to_focus: ?*const fn (context: *anyopaque) void = null,
    /// Multi-selection owners implement range selection; single-selection
    /// owners leave this null.
    select_all: ?*const fn (context: *anyopaque) void = null,
    /// Upstream `WorkbenchListSupportsMultiSelectContextKey` mirrors the
    /// widget's `multipleSelectionSupport` option.
    multiple_selection_support: bool = true,
    /// Upstream `WorkbenchListSelectionNavigation` mirrors the widget's
    /// `selectionNavigation` option.
    selection_navigation: bool = false,
    /// Upstream `WorkbenchListSupportsFind`, bound by trees from
    /// `findWidgetEnabled` (plain lists leave the raw default true).
    supports_find: bool = true,
    /// Portable AbstractTree find controller hooks.
    tree_find: ?abstract_tree.TreeFindAccess = null,
    /// Scroll boundary computed from the widget's current viewport/content.
    scroll_boundary: ?*const fn (context: *anyopaque) ListScrollBoundary = null,
    scroll_top: ?*const fn (context: *anyopaque) f64 = null,
    set_scroll_top: ?*const fn (context: *anyopaque, value: f64) void = null,
    scroll_left: ?*const fn (context: *anyopaque) usize = null,
    set_scroll_left: ?*const fn (context: *anyopaque, value: usize) void = null,
    show_hover: ?*const fn (context: *anyopaque) void = null,
    sticky_scroll_collapse: ?*const fn (context: *anyopaque) void = null,
    sticky_scroll_select: ?*const fn (context: *anyopaque) void = null,
    sticky_scroll_toggle_expand: ?*const fn (context: *anyopaque) void = null,
    tree_element_state: ?*const fn (context: *anyopaque) ?TreeElementState = null,
    /// Performs the widget-specific selection/focus/anchor reset for
    /// `list.clear`. The boolean is `listSelectionNavigation`.
    clear_selection: ?*const fn (context: *anyopaque, use_selection_navigation: bool) void = null,
    /// Upstream `ListService.register(widget, extraContextKeys?)`. Owners whose
    /// wrapper creates extra boolean context keys carry those handles here.
    extra_context_keys: []const contextkey.IContextKey = &.{},
    /// Boolean keys bound to the widget's own context key service. They
    /// follow the active list scope even when a container has several lists.
    focus_context_keys: []const []const u8 = &.{},
    /// Per-widget context key overrides created by ListService when a root
    /// ContextKeyService is bound (upstream `WorkbenchList.contextKeyService`).
    context_scope: ?*contextkey.ScopedContextKeyService = null,
    /// Optional notification for wrappers that expose the bound scope as a
    /// property (upstream `WorkbenchTable.contextKeyService`).
    on_context_scope: ?*const fn (context: *anyopaque, scope: ?*contextkey.ScopedContextKeyService) void = null,
};

/// Port of `listService.ts` `MultipleSelectionController` behavior. Upstream
/// creates one per `WorkbenchList` and listens to configuration there. The
/// terminal list owners register directly with `ListService`, so the service
/// owns one controller bound at workbench startup; every registered
/// `list_widget` keeps a pointer to it and observes configuration changes.
pub const MultipleSelectionController = struct {
    use_alt_as_multiple_selection_modifier: bool = false,

    pub fn interface(self: *MultipleSelectionController) list_widget_mod.IMultipleSelectionController {
        return .{
            .context = self,
            .is_selection_single_change_event = isSelectionSingleChangeEvent,
            .is_selection_range_change_event = isSelectionRangeChangeEvent,
        };
    }

    fn isSelectionSingleChangeEvent(context: *anyopaque, event: *const ui.MouseEvent) bool {
        const self: *MultipleSelectionController = @ptrCast(@alignCast(context));
        if (self.use_alt_as_multiple_selection_modifier) return event.mods.alt;
        return event.mods.ctrl;
    }

    fn isSelectionRangeChangeEvent(_: *anyopaque, event: *const ui.MouseEvent) bool {
        return event.mods.shift;
    }
};

/// The visible-row access a list exposes to the terminal's type-navigation
/// input. Upstream `List.triggerTypeNavigation` is an invisible type-ahead; the
/// terminal renders the query in the side bar title row instead.
pub const ListTypeNavigation = struct {
    context: *anyopaque,
    count: *const fn (context: *anyopaque) usize,
    label: *const fn (context: *anyopaque, index: usize) ?[]const u8,
    selected_index: *const fn (context: *anyopaque) ?usize,
    select_index: *const fn (context: *anyopaque, index: usize) void,
};

pub const IListSearchService = struct {
    context: *anyopaque,
    start_fn: *const fn (context: *anyopaque, widget: WorkbenchListWidget) anyerror!void,

    pub fn start(self: IListSearchService, widget: WorkbenchListWidget) !void {
        return self.start_fn(self.context, widget);
    }
};

pub const list_search_service_id = instantiation.ServiceIdentifier(IListSearchService, "listSearchService");

pub const IListService = struct {
    context: *anyopaque,
    last_focused_list: *const fn (*anyopaque) ?WorkbenchListWidget,
    clear_selection: *const fn (*anyopaque) void,
    navigate_fn: *const fn (*anyopaque, Navigation) anyerror!void,
    expand_selection_fn: *const fn (*anyopaque, ExpandSelectionDirection) anyerror!void,
    toggle_selection_fn: *const fn (*anyopaque) void,

    pub fn lastFocusedList(self: IListService) ?WorkbenchListWidget {
        return self.last_focused_list(self.context);
    }

    pub fn clearSelection(self: IListService) void {
        self.clear_selection(self.context);
    }

    pub fn navigate(self: IListService, operation: Navigation) !void {
        return self.navigate_fn(self.context, operation);
    }

    pub fn expandSelection(self: IListService, direction: ExpandSelectionDirection) !void {
        return self.expand_selection_fn(self.context, direction);
    }

    pub fn toggleSelection(self: IListService) void {
        self.toggle_selection_fn(self.context);
    }
};

pub const list_service_id = instantiation.ServiceIdentifier(IListService, "listService");

pub const ListService = struct {
    allocator: std.mem.Allocator,
    lists: std.ArrayList(*Registration) = .empty,
    last_focused_widget: ?*Registration = null,
    last_selection: ?SelectionKeys = null,
    context_key_service: ?*contextkey.ContextKeyService = null,
    multiple_selection_controller: MultipleSelectionController = .{},
    configuration: ?configuration.IConfigurationService = null,
    configuration_listener: ?SignalSubscription = null,
    on_did_change_focus: Emitter(void),
    /// The terminal shares one input between trees. A focus change switches
    /// its owner even when the tree's own find controller stays open.
    on_did_change_find_input: Emitter(void),
    on_did_change_selection: Emitter(void),
    on_did_change_scroll: Emitter(void),

    // Commands invoked outside the list can still target the last focused
    // widget in the terminal. Keep its selection after blur until another
    // list takes focus or the registration is disposed.
    const SelectionKeys = struct {
        has_selection_or_focus: contextkey.IContextKey,
        double: contextkey.IContextKey,
        multi: contextkey.IContextKey,

        fn update(self: SelectionKeys, selected_or_focused: bool, count: usize) void {
            self.has_selection_or_focus.set(.{ .boolean = selected_or_focused });
            self.double.set(.{ .boolean = count == 2 });
            self.multi.set(.{ .boolean = count > 1 });
        }
    };

    const Registration = struct {
        service: *ListService,
        widget: WorkbenchListWidget,
        focus_listener: usize,
        focus_change_listener: usize,
        selection_listener: usize,
        scroll_listener: usize,
        sticky_listener: ?SignalSubscription = null,
        find_listener: ?SignalSubscription = null,
        pattern_listener: ?SignalSubscription = null,
        dispose_listener: usize,

        fn onFocus(_: void, self: *Registration) !void {
            self.service.last_focused_widget = self;
            if (self.service.context_key_service) |keys| {
                if (self.widget.context_scope) |scope| keys.setActiveScope(scope);
            }
        }

        fn onFocusChange(_: void, self: *Registration) !void {
            self.service.refreshScopedContext(self);
            if (!self.widget.focus.focused) {
                if (self.service.context_key_service) |keys| {
                    if (self.widget.context_scope) |scope| {
                        if (keys.activeScope() == scope) keys.setActiveScope(null);
                    }
                }
            }
            self.service.on_did_change_find_input.fire({}) catch {};
            self.service.on_did_change_focus.fire({}) catch {};
        }

        fn onFindPatternChange(_: []const u8, self: *Registration) !void {
            if (self.service.last_focused_widget == self and self.widget.focus.focused) {
                try self.service.on_did_change_find_input.fire({});
            }
        }

        fn onFindOpenChange(open: bool, self: *Registration) !void {
            if (self.widget.context_scope) |scope| scope.setValue("treeFindOpen", .{ .boolean = open });
            if (self.service.last_focused_widget == self and self.widget.focus.focused) {
                try self.service.on_did_change_find_input.fire({});
            }
        }

        fn onStickyFocusChange(_: bool, self: *Registration) !void {
            self.service.refreshScopedContext(self);
            if (self.service.last_focused_widget == self) try self.service.on_did_change_focus.fire({});
        }

        fn onSelectionChange(_: void, self: *Registration) !void {
            self.service.refreshScopedContext(self);
            self.service.on_did_change_selection.fire({}) catch {};
        }

        // createScrollObserver updates only the boundary key. A scroll can
        // arrive while selection and focus are still changing during a splice.
        fn updateScrollBoundary(self: *Registration) void {
            const scope = self.widget.context_scope orelse return;
            const boundary = if (self.widget.scroll_boundary) |read| read(self.widget.context) else .none;
            scope.setValue("listScrollAtBoundary", .{ .string = @tagName(boundary) });
        }

        fn onScrollChange(_: void, self: *Registration) !void {
            self.updateScrollBoundary();
            self.service.on_did_change_scroll.fire({}) catch {};
        }

        fn disposeContextScope(self: *Registration) void {
            const scope = self.widget.context_scope orelse return;
            self.widget.context_scope = null;
            if (self.widget.on_context_scope) |changed| changed(self.widget.context, null);
            scope.deinit();
        }

        fn onDispose(_: void, self: *Registration) !void {
            self.service.unregister(self);
        }
    };

    pub fn init(allocator: std.mem.Allocator) ListService {
        return .{
            .allocator = allocator,
            .on_did_change_focus = .init(allocator),
            .on_did_change_find_input = .init(allocator),
            .on_did_change_selection = .init(allocator),
            .on_did_change_scroll = .init(allocator),
        };
    }

    pub fn deinit(self: *ListService) void {
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.configuration = null;
        while (self.lists.items.len != 0) self.unregister(self.lists.items[self.lists.items.len - 1]);
        self.lists.deinit(self.allocator);
        self.on_did_change_focus.deinit();
        self.on_did_change_find_input.deinit();
        self.on_did_change_selection.deinit();
        self.on_did_change_scroll.deinit();
        self.context_key_service = null;
    }

    /// Create one scoped override layer per registered widget, mirroring
    /// `createScopedContextKeyService(contextKeyService, widget)` in upstream
    /// listService.ts. Scopes are stable for the registration lifetime and the
    /// focused widget's scope is the active lookup target on the root service.
    pub fn bindContextKeyService(self: *ListService, service: *contextkey.ContextKeyService) !void {
        if (self.context_key_service == service) return;
        self.unbindContextKeyService();
        // Defaults when no list has an active scope.
        _ = try service.createKey("listFocus", .{ .boolean = false });
        _ = try service.createKey("treeElementCanCollapse", .{ .boolean = false });
        _ = try service.createKey("treeElementHasParent", .{ .boolean = false });
        _ = try service.createKey("treeElementCanExpand", .{ .boolean = false });
        _ = try service.createKey("treeElementHasChild", .{ .boolean = false });
        _ = try service.createKey("treestickyScrollFocused", .{ .boolean = false });
        _ = try service.createKey(list_type_navigation_mode_context_key, .{ .string = "" });
        _ = try service.createKey(list_automatic_keyboard_navigation_context_key, .{ .boolean = true });
        _ = try service.createKey("listSelectionNavigation", .{ .boolean = false });
        _ = try service.createKey("listSupportsMultiselect", .{ .boolean = true });
        _ = try service.createKey("listSupportsFind", .{ .boolean = true });
        _ = try service.createKey("listScrollAtBoundary", .{ .string = "none" });
        self.last_selection = .{
            .has_selection_or_focus = try service.createKey("listHasSelectionOrFocus", .{ .boolean = false }),
            .double = try service.createKey("listDoubleSelection", .{ .boolean = false }),
            .multi = try service.createKey("listMultiSelection", .{ .boolean = false }),
        };
        self.context_key_service = service;
        errdefer self.unbindContextKeyService();
        for (self.lists.items) |entry| {
            try self.ensureContextScope(entry);
            self.refreshScopedContext(entry);
        }
        if (self.last_focused_widget) |entry| {
            if (entry.widget.focus.focused) {
                if (entry.widget.context_scope) |scope| service.setActiveScope(scope);
            }
        }
    }

    pub fn unbindContextKeyService(self: *ListService) void {
        if (self.context_key_service == null) return;
        self.context_key_service = null;
        self.last_selection = null;
        for (self.lists.items) |entry| entry.disposeContextScope();
    }

    fn ensureContextScope(self: *ListService, entry: *Registration) !void {
        if (entry.widget.context_scope != null) return;
        const keys = self.context_key_service orelse return;
        for (entry.widget.focus_context_keys) |name| _ = try keys.createKey(name, .{ .boolean = false });
        const scope = try keys.createScoped();
        for (entry.widget.focus_context_keys) |name| scope.setValue(name, .{ .boolean = true });
        entry.widget.context_scope = scope;
        const widget = entry.widget;
        entry.updateScrollBoundary();
        scope.setValue("listSelectionNavigation", .{ .boolean = widget.selection_navigation });
        scope.setValue("listSupportsMultiselect", .{ .boolean = widget.multiple_selection_support });
        scope.setValue("listSupportsFind", .{ .boolean = widget.supports_find });
        scope.setValue("treeFindOpen", .{ .boolean = if (widget.tree_find) |tree_find| tree_find.is_open(tree_find.context) else false });
        if (entry.widget.on_context_scope) |changed| changed(entry.widget.context, entry.widget.context_scope);
    }

    /// Recompute the context-key values owned by one list/tree registration.
    /// Each registration keeps its own scope so background widgets retain
    /// independent selection/find/scroll state until focus switches to them.
    fn refreshScopedContext(self: *ListService, entry: *Registration) void {
        const widget = entry.widget;
        const scope = widget.context_scope orelse return;
        const sticky = stickyScrollFocusedForWidget(widget);
        const count = selectionCountForWidget(widget);
        scope.setValue("listFocus", .{ .boolean = widget.focus.focused and !sticky });
        const selected_or_focused = count != 0 or hasFocusForWidget(widget);
        scope.setValue("listHasSelectionOrFocus", .{ .boolean = selected_or_focused });
        scope.setValue("listDoubleSelection", .{ .boolean = count == 2 });
        scope.setValue("listMultiSelection", .{ .boolean = count > 1 });
        var can_collapse = false;
        var has_parent = false;
        var can_expand = false;
        var has_child = false;
        if (widget.tree_element_state) |tree_element_state| {
            if (tree_element_state(widget.context)) |state| {
                can_collapse = state.can_collapse;
                has_parent = state.has_parent;
                can_expand = state.can_expand;
                has_child = state.has_child;
            }
        }
        scope.setValue("treeElementCanCollapse", .{ .boolean = can_collapse });
        scope.setValue("treeElementHasParent", .{ .boolean = has_parent });
        scope.setValue("treeElementCanExpand", .{ .boolean = can_expand });
        scope.setValue("treeElementHasChild", .{ .boolean = has_child });
        scope.setValue("treestickyScrollFocused", .{ .boolean = sticky });
        if (self.last_focused_widget == entry) {
            if (self.last_selection) |keys| keys.update(selected_or_focused, count);
        }
    }

    fn updateMultipleSelectionSupport(self: *ListService, focus: *ListFocus, value: bool) void {
        for (self.lists.items) |entry| {
            if (entry.widget.focus != focus) continue;
            entry.widget.multiple_selection_support = value;
            if (entry.widget.context_scope) |scope| scope.setValue("listSupportsMultiselect", .{ .boolean = value });
            return;
        }
    }

    pub fn interface(self: *ListService) IListService {
        return .{
            .context = self,
            .last_focused_list = lastFocusedListContext,
            .clear_selection = clearSelectionContext,
            .navigate_fn = navigateContext,
            .expand_selection_fn = expandSelectionContext,
            .toggle_selection_fn = toggleSelectionContext,
        };
    }

    /// Upstream `toWorkbenchListOptions`/`WorkbenchList` subscribe to
    /// `workbench.list.multiSelectModifier` individually. The terminal
    /// workbench binds its stable configuration-service interface once at
    /// startup; all registered list widgets share this controller.
    pub fn bindConfiguration(self: *ListService, configuration_service: configuration.IConfigurationService) !void {
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.configuration = configuration_service;
        self.refreshMultipleSelectionModifier();
        try self.refreshConfiguredOptions();
        self.refreshFindDefaults();
        if (configuration_service.on_did_change_configuration) |changes| {
            self.configuration_listener = try changes.listenDisposable(self, onConfigurationChanged);
        }
    }

    pub fn multipleSelectionController(self: *ListService) list_widget_mod.IMultipleSelectionController {
        return self.multiple_selection_controller.interface();
    }

    fn onConfigurationChanged(change: configuration.Change, self: *ListService) !void {
        if (self.configuration == null) return;
        if (change.keys.len == 0 or configuration.affectsConfiguration(change, multiple_select_modifier_setting_key)) {
            self.refreshMultipleSelectionModifier();
        }
        if (change.keys.len == 0 or
            configuration.affectsConfiguration(change, horizontal_scrolling_setting_key) or
            configuration.affectsConfiguration(change, mouse_wheel_scroll_sensitivity_setting_key) or
            configuration.affectsConfiguration(change, fast_scroll_sensitivity_setting_key) or
            configuration.affectsConfiguration(change, scroll_by_page_setting_key) or
            configuration.affectsConfiguration(change, smooth_scrolling_setting_key) or
            affectsWorkbenchTreeSettings(change))
        {
            try self.refreshConfiguredOptions();
        }
        if (change.keys.len == 0 or
            configuration.affectsConfiguration(change, default_find_mode_setting_key) or
            configuration.affectsConfiguration(change, default_find_match_type_setting_key) or
            configuration.affectsConfiguration(change, keyboard_navigation_setting_key))
        {
            self.refreshFindDefaults();
        }
    }

    fn refreshMultipleSelectionModifier(self: *ListService) void {
        const configuration_service = self.configuration orelse {
            self.multiple_selection_controller.use_alt_as_multiple_selection_modifier = false;
            return;
        };
        const modifier = configuration_service.getString(multiple_select_modifier_setting_key);
        self.multiple_selection_controller.use_alt_as_multiple_selection_modifier =
            if (modifier) |value| std.mem.eql(u8, value, "alt") else false;
    }

    fn configuredHorizontalScrolling(self: *const ListService) bool {
        const configuration_service = self.configuration orelse return false;
        return configuration_service.getBool(horizontal_scrolling_setting_key, false);
    }

    fn configuredNumber(self: *const ListService, key: []const u8, default: f64) f64 {
        const configuration_service = self.configuration orelse return default;
        const value = configuration_service.getValue(key) orelse return default;
        return switch (value.*) {
            .integer => |number| @floatFromInt(number),
            .float => |number| number,
            else => default,
        };
    }

    fn configuredFindMode(self: *const ListService) ?TreeFindMode {
        const configuration_service = self.configuration orelse return null;
        if (configuration_service.getString(default_find_mode_setting_key)) |value| {
            if (std.mem.eql(u8, value, "highlight")) return .highlight;
            if (std.mem.eql(u8, value, "filter")) return .filter;
        }
        if (configuration_service.getString(keyboard_navigation_setting_key)) |value| {
            if (std.mem.eql(u8, value, "simple") or std.mem.eql(u8, value, "highlight")) return .highlight;
            if (std.mem.eql(u8, value, "filter")) return .filter;
        }
        return null;
    }

    fn configuredFindMatchType(self: *const ListService) ?TreeFindMatchType {
        const configuration_service = self.configuration orelse return null;
        const value = configuration_service.getString(default_find_match_type_setting_key) orelse return null;
        if (std.mem.eql(u8, value, "fuzzy")) return .fuzzy;
        if (std.mem.eql(u8, value, "contiguous")) return .contiguous;
        return null;
    }

    fn applyFindDefaults(self: *ListService, widget: WorkbenchListWidget) void {
        const tree_find = widget.tree_find orelse return;
        if (self.configuredFindMode()) |mode| {
            tree_find.set_mode(tree_find.context, mode);
        }
        if (self.configuredFindMatchType()) |match_type| {
            tree_find.set_match_type(tree_find.context, match_type);
        }
    }

    fn refreshFindDefaults(self: *ListService) void {
        for (self.lists.items) |entry| self.applyFindDefaults(entry.widget);
    }

    fn applyConfiguredOptions(self: *ListService, widget: WorkbenchListWidget) !void {
        if (self.configuration == null) return;
        var update: list_widget_mod.OptionsUpdate = .{
            .mouse_wheel_scroll_sensitivity = self.configuredNumber(mouse_wheel_scroll_sensitivity_setting_key, 1),
            .fast_scroll_sensitivity = self.configuredNumber(fast_scroll_sensitivity_setting_key, 5),
            .scroll_by_page = self.configuration.?.getBool(scroll_by_page_setting_key, false),
            .smooth_scrolling = self.configuration.?.getBool(smooth_scrolling_setting_key, false),
        };
        if (widget.horizontal_scrolling == null) {
            update.horizontal_scrolling = self.configuredHorizontalScrolling();
        }
        if (widget.list_widget) |list_widget| try list_widget.updateOptions(update);
        if (widget.update_options) |callback| try callback(widget.context, update);
        if (widget.update_tree_options) |callback| {
            try callback(widget.context, self.configuredWorkbenchTreeOptions(widget.tree_options_overrides));
        }
    }

    fn configuredTreeSettings(self: *const ListService) WorkbenchTreeSettings {
        const configuration_service = self.configuration orelse return .{};
        return WorkbenchTreeSettings.read(configuration_service);
    }

    pub fn workbenchTreeSettings(self: *const ListService) WorkbenchTreeSettings {
        return self.configuredTreeSettings();
    }

    /// Shared update for lazily created trees and owners that configure their
    /// tree outside `WorkbenchListWidget.update_tree_options`.
    pub fn configuredWorkbenchTreeOptions(
        self: *const ListService,
        overrides: WorkbenchTreeOptionOverrides,
    ) abstract_tree.OptionsUpdate {
        return workbenchTreeOptionsUpdate(self.configuredTreeSettings(), overrides);
    }

    /// Applies the current configuration-driven options and the shared
    /// multiple-selection controller to a low-level list created after its
    /// owner registered with ListService.
    pub fn configureListWidget(self: *ListService, list_widget: *list_widget_mod.ListWidget) !void {
        if (list_widget.multiple_selection_controller == null) {
            list_widget.multiple_selection_controller = self.multipleSelectionController();
        }
        if (self.configuration == null) return;
        try list_widget.updateOptions(.{
            .mouse_wheel_scroll_sensitivity = self.configuredNumber(mouse_wheel_scroll_sensitivity_setting_key, 1),
            .fast_scroll_sensitivity = self.configuredNumber(fast_scroll_sensitivity_setting_key, 5),
            .horizontal_scrolling = self.configuredHorizontalScrolling(),
            .scroll_by_page = self.configuration.?.getBool(scroll_by_page_setting_key, false),
            .smooth_scrolling = self.configuration.?.getBool(smooth_scrolling_setting_key, false),
        });
    }

    fn refreshConfiguredOptions(self: *ListService) !void {
        for (self.lists.items) |entry| {
            try self.applyConfiguredOptions(entry.widget);
        }
    }

    fn lastFocusedListContext(context: *anyopaque) ?WorkbenchListWidget {
        const self: *ListService = @ptrCast(@alignCast(context));
        return self.lastFocusedList();
    }

    fn clearSelectionContext(context: *anyopaque) void {
        const self: *ListService = @ptrCast(@alignCast(context));
        self.clearSelection();
    }

    fn navigateContext(context: *anyopaque, operation: Navigation) anyerror!void {
        const self: *ListService = @ptrCast(@alignCast(context));
        try self.navigate(operation);
    }

    /// Port of `navigate` / `updateFocus` from listCommands.ts. Running the
    /// operation still goes through the existing owner key handler. When
    /// selection navigation is enabled, snapshot the independent focus and
    /// selection traits and reproduce updateFocus after it completes.
    pub fn navigate(self: *ListService, operation: Navigation) !void {
        const widget = self.lastFocusedList() orelse return;
        const has_focus_hooks = widget.focus_indices != null or widget.focus_index != null or widget.list_widget != null;
        const has_selection_hooks = (widget.selection_indices != null and widget.set_selection_indices != null) or widget.list_widget != null;
        if (operation == .focus_parent) {
            const focus_parent = widget.focus_parent orelse return;
            if (!widget.selection_navigation or !has_focus_hooks or !has_selection_hooks) {
                focus_parent(widget.context);
                return;
            }
        } else if (!widget.selection_navigation or !has_focus_hooks or !has_selection_hooks) {
            try widget.run(widget.context, operation);
            return;
        }

        var old_focus_buffer = [_]usize{0};
        const old_focus = try self.allocator.dupe(usize, widgetFocusIndices(widget, &old_focus_buffer));
        defer self.allocator.free(old_focus);
        const old_selection = try self.allocator.dupe(usize, widgetSelectionIndices(widget));
        defer self.allocator.free(old_selection);

        // The terminal tree handlers navigate from the selection row. Upstream
        // focusNext/Previous/Page and collapse/expand operate on the focus
        // trait. Temporarily align selection to the old focus so focus moves
        // from the right row; updateFocus below restores the selection
        // snapshot unless the old selection equaled that focus.
        if (!std.mem.eql(usize, old_selection, old_focus)) {
            widgetSetSelectionIndices(widget, old_focus);
        }

        if (operation == .focus_parent) {
            widget.focus_parent.?(widget.context);
        } else {
            try widget.run(widget.context, operation);
        }

        var new_focus_buffer = [_]usize{0};
        const new_focus = widgetFocusIndices(widget, &new_focus_buffer);
        if (old_selection.len > 1 or !std.mem.eql(usize, old_focus, old_selection) or
            std.mem.eql(usize, old_focus, new_focus))
        {
            // The terminal tree handlers currently navigate through the
            // selection API. Restore the snapshot when upstream updateFocus
            // would not copy the new focus into the selection.
            const current = widgetSelectionIndices(widget);
            if (!std.mem.eql(usize, current, old_selection)) {
                widgetSetSelectionIndices(widget, old_selection);
            }
            return;
        }

        widgetSetSelectionIndices(widget, new_focus);
    }

    fn widgetFocusIndices(widget: WorkbenchListWidget, buffer: *[1]usize) []const usize {
        if (widget.focus_indices) |focus_indices| return focus_indices(widget.context);
        if (widget.focus_index) |focus_index| {
            if (focus_index(widget.context)) |index| {
                buffer[0] = index;
                return buffer[0..1];
            }
            return &.{};
        }
        if (widget.list_widget) |list_widget| return list_widget.getFocus();
        return &.{};
    }

    fn widgetSelectionIndices(widget: WorkbenchListWidget) []const usize {
        if (widget.selection_indices) |selection_indices| return selection_indices(widget.context);
        if (widget.list_widget) |list_widget| return list_widget.getSelection();
        return &.{};
    }

    fn widgetSetSelectionIndices(widget: WorkbenchListWidget, indices: []const usize) void {
        if (widget.set_selection_indices) |set_selection_indices| {
            return set_selection_indices(widget.context, indices);
        }
        if (widget.list_widget) |list_widget| list_widget.selectOnlyArray(indices);
    }

    fn expandSelectionContext(context: *anyopaque, direction: ExpandSelectionDirection) anyerror!void {
        const self: *ListService = @ptrCast(@alignCast(context));
        try self.expandSelection(direction);
    }

    fn toggleSelectionContext(context: *anyopaque) void {
        const self: *ListService = @ptrCast(@alignCast(context));
        self.toggleSelection();
    }

    /// Port of `expandMultiSelection` plus the focus move from
    /// `list.expandSelectionUp/Down`. Focus moves first; a single selection is
    /// extended to (or removes the previous row for) the new focus row.
    pub fn expandSelection(self: *ListService, direction: ExpandSelectionDirection) !void {
        const widget = self.lastFocusedList() orelse return;
        if ((widget.selection_indices == null or widget.set_selection_indices == null) and
            widget.list_widget == null) return;
        if (widget.focus_indices == null and widget.focus_index == null and widget.list_widget == null) return;

        var old_focus_buffer = [_]usize{0};
        const old_focus = try self.allocator.dupe(usize, widgetFocusIndices(widget, &old_focus_buffer));
        defer self.allocator.free(old_focus);
        const old_selection = try self.allocator.dupe(usize, widgetSelectionIndices(widget));
        defer self.allocator.free(old_selection);

        if (!std.mem.eql(usize, old_selection, old_focus)) {
            widgetSetSelectionIndices(widget, old_focus);
        }
        try widget.run(widget.context, if (direction == .up) .focus_previous else .focus_next);

        var new_focus_buffer = [_]usize{0};
        const new_focus = widgetFocusIndices(widget, &new_focus_buffer);
        if (new_focus.len == 0 or std.mem.eql(usize, old_focus, new_focus)) {
            if (!std.mem.eql(usize, widgetSelectionIndices(widget), old_selection)) {
                widgetSetSelectionIndices(widget, old_selection);
            }
            return;
        }

        const new_index = new_focus[0];
        var next: std.ArrayList(usize) = .empty;
        defer next.deinit(self.allocator);
        try next.appendSlice(self.allocator, old_selection);
        const contains = blk: {
            for (next.items) |value| if (value == new_index) break :blk true;
            break :blk false;
        };
        if (contains) {
            if (old_focus.len > 0) {
                const previous_focus = old_focus[0];
                var write: usize = 0;
                for (next.items) |value| {
                    if (value == previous_focus) continue;
                    next.items[write] = value;
                    write += 1;
                }
                next.items.len = write;
            }
        } else {
            try next.append(self.allocator, new_index);
        }
        widgetSetSelectionIndices(widget, next.items);
    }

    /// Port of `list.toggleSelection`: add or remove the first focus row from
    /// the current selection, preserving selection order.
    pub fn toggleSelection(self: *ListService) void {
        const widget = self.lastFocusedList() orelse return;
        var focus_buffer = [_]usize{0};
        const focus = widgetFocusIndices(widget, &focus_buffer);
        if (focus.len == 0) return;
        const selected = widgetSelectionIndices(widget);

        var next: std.ArrayList(usize) = .empty;
        defer next.deinit(self.allocator);
        next.ensureTotalCapacity(self.allocator, selected.len + 1) catch return;
        var found = false;
        for (selected) |value| {
            if (value == focus[0]) {
                found = true;
                continue;
            }
            next.appendAssumeCapacity(value);
        }
        if (!found) next.appendAssumeCapacity(focus[0]);
        widgetSetSelectionIndices(widget, next.items);
    }

    pub fn widgetScrollTop(widget: WorkbenchListWidget) f64 {
        if (widget.scroll_top) |scroll_top| return scroll_top(widget.context);
        if (widget.list_widget) |list_widget| return list_widget.scrollTop();
        return 0;
    }

    pub fn widgetSetScrollTop(widget: WorkbenchListWidget, value: f64) void {
        if (widget.set_scroll_top) |set_scroll_top| return set_scroll_top(widget.context, value);
        if (widget.list_widget) |list_widget| list_widget.setScrollTop(value);
    }

    pub fn widgetScrollLeft(widget: WorkbenchListWidget) usize {
        if (widget.scroll_left) |scroll_left| return scroll_left(widget.context);
        if (widget.list_widget) |list_widget| return list_widget.scrollLeft();
        return 0;
    }

    pub fn widgetSetScrollLeft(widget: WorkbenchListWidget, value: usize) void {
        if (widget.set_scroll_left) |set_scroll_left| return set_scroll_left(widget.context, value);
        if (widget.list_widget) |list_widget| list_widget.setScrollLeft(value);
    }

    pub fn lastFocusedList(self: *const ListService) ?WorkbenchListWidget {
        return if (self.last_focused_widget) |registration| registration.widget else null;
    }

    /// Upstream `workbenchTreeDataPreamble`'s `getTypeNavigationMode`: the
    /// scoped string context key wins, then the deprecated automatic-keyboard-
    /// navigation boolean, then `workbench.list.typeNavigationMode`. The list
    /// default is Automatic when none yields a recognized value.
    pub fn typeNavigationMode(
        self: *const ListService,
        context_mode: contextkey.ContextKeyValue,
        legacy_automatic_keyboard_navigation: contextkey.ContextKeyValue,
    ) TypeNavigationMode {
        switch (context_mode) {
            .string => |value| {
                if (std.mem.eql(u8, value, "automatic")) return .automatic;
                if (std.mem.eql(u8, value, "trigger")) return .trigger;
            },
            else => {},
        }
        switch (legacy_automatic_keyboard_navigation) {
            .boolean => |enabled| if (!enabled) return .trigger,
            else => {},
        }
        if (self.configuration) |configuration_service| {
            if (configuration_service.getString(type_navigation_mode_setting_key)) |value| {
                if (std.mem.eql(u8, value, "automatic")) return .automatic;
                if (std.mem.eql(u8, value, "trigger")) return .trigger;
            }
        }
        return .automatic;
    }

    /// The last focused list's current selection length. `has_selection`
    /// remains supported for single-selection widgets/tests that predate the
    /// selection array.
    pub fn selectionCount(self: *const ListService) usize {
        const widget = self.lastFocusedList() orelse return 0;
        return selectionCountForWidget(widget);
    }

    fn selectionCountForWidget(widget: WorkbenchListWidget) usize {
        if (widget.selection_count) |selection_count| return selection_count(widget.context);
        if (widget.has_selection) |has_selection| return if (has_selection(widget.context)) 1 else 0;
        return 0;
    }

    /// Port of the value WorkbenchList/WorkbenchTree assign to
    /// `WorkbenchListHasSelectionOrFocus`: a selection exists, or the list
    /// itself has focus. The single-focus model has no separate focus row, so
    /// `ListFocus.focused` is the terminal counterpart of `getFocus().length > 0`.
    pub fn hasSelectionOrFocus(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return false;
        return hasSelectionOrFocusForWidget(widget);
    }

    fn hasSelectionOrFocusForWidget(widget: WorkbenchListWidget) bool {
        return selectionCountForWidget(widget) > 0 or hasFocusForWidget(widget);
    }

    fn hasFocusForWidget(widget: WorkbenchListWidget) bool {
        if (widget.has_focus) |has_focus| return has_focus(widget.context);
        if (widget.focus_indices) |focus_indices| return focus_indices(widget.context).len > 0;
        if (widget.focus_index) |focus_index| return focus_index(widget.context) != null;
        if (widget.list_widget) |list_widget| return list_widget.getFocus().len > 0;
        return false;
    }

    fn stickyScrollFocusedForWidget(widget: WorkbenchListWidget) bool {
        return if (widget.sticky_scroll_focused) |sticky_scroll_focused|
            sticky_scroll_focused(widget.context)
        else
            false;
    }

    /// The last focused list's tree sticky-scroll focus state. Plain lists and
    /// tree adapters without sticky-scroll support report false.
    pub fn stickyScrollFocused(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return false;
        return stickyScrollFocusedForWidget(widget);
    }

    pub fn hasDoubleSelection(self: *const ListService) bool {
        return self.selectionCount() == 2;
    }

    pub fn hasMultiSelection(self: *const ListService) bool {
        return self.selectionCount() > 1;
    }

    pub fn supportsMultiselect(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return true;
        return widget.multiple_selection_support;
    }

    pub fn selectionNavigation(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return false;
        return widget.selection_navigation;
    }

    pub fn supportsFind(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return true;
        return widget.supports_find;
    }

    pub fn treeFindOpen(self: *const ListService) bool {
        const widget = self.lastFocusedList() orelse return false;
        const tree_find = widget.tree_find orelse return false;
        return tree_find.is_open(tree_find.context);
    }

    pub fn findMode(self: *const ListService) ?TreeFindMode {
        const widget = self.lastFocusedList() orelse return null;
        const tree_find = widget.tree_find orelse return null;
        return tree_find.get_mode(tree_find.context);
    }

    pub fn findMatchType(self: *const ListService) ?TreeFindMatchType {
        const widget = self.lastFocusedList() orelse return null;
        const tree_find = widget.tree_find orelse return null;
        return tree_find.get_match_type(tree_find.context);
    }

    pub fn openFind(self: *const ListService) void {
        const widget = self.lastFocusedList() orelse return;
        const tree_find = widget.tree_find orelse return;
        tree_find.open(tree_find.context);
    }

    pub fn closeFind(self: *const ListService) void {
        const widget = self.lastFocusedList() orelse return;
        const tree_find = widget.tree_find orelse return;
        tree_find.close(tree_find.context);
    }

    pub fn toggleFindMode(self: *const ListService) void {
        const widget = self.lastFocusedList() orelse return;
        const tree_find = widget.tree_find orelse return;
        tree_find.toggle_mode(tree_find.context);
    }

    pub fn toggleFindMatchType(self: *const ListService) void {
        const widget = self.lastFocusedList() orelse return;
        const tree_find = widget.tree_find orelse return;
        tree_find.toggle_match_type(tree_find.context);
    }

    pub fn scrollAtBoundary(self: *const ListService) ListScrollBoundary {
        const widget = self.lastFocusedList() orelse return .none;
        return if (widget.scroll_boundary) |scroll_boundary| scroll_boundary(widget.context) else .none;
    }

    pub fn clearSelection(self: *const ListService) void {
        const widget = self.lastFocusedList() orelse return;
        if (widget.clear_selection) |clear_selection| {
            clear_selection(widget.context, widget.selection_navigation);
        } else if (widget.list_widget) |list_widget| {
            list_widget.clearSelection(widget.selection_navigation);
        }
    }

    pub fn register(self: *ListService, widget: WorkbenchListWidget) !void {
        return self.registerWidget(widget);
    }

    /// Upstream accepts optional extra context key handles alongside the
    /// widget. The terminal descriptor carries the same slice through this
    /// entry point; the registration owns it for the widget's lifetime.
    pub fn registerWithExtraContextKeys(
        self: *ListService,
        widget: WorkbenchListWidget,
        extra_context_keys: []const contextkey.IContextKey,
    ) !void {
        var registered = widget;
        registered.extra_context_keys = extra_context_keys;
        return self.registerWidget(registered);
    }

    /// The native widget lifetime owns the registration; its dispose event
    /// releases it automatically.
    fn registerWidget(self: *ListService, widget: WorkbenchListWidget) !void {
        for (self.lists.items) |entry| {
            if (entry.widget.focus == widget.focus) return error.ListAlreadyRegistered;
        }
        const entry = try self.allocator.create(Registration);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .service = self,
            .widget = widget,
            .focus_listener = try widget.focus.on_did_focus.listen(entry, Registration.onFocus),
            .focus_change_listener = undefined,
            .selection_listener = undefined,
            .scroll_listener = undefined,
            .dispose_listener = undefined,
        };
        errdefer widget.focus.on_did_focus.unlisten(entry.focus_listener);
        entry.focus_change_listener = try widget.focus.on_did_change.listen(entry, Registration.onFocusChange);
        errdefer widget.focus.on_did_change.unlisten(entry.focus_change_listener);
        entry.selection_listener = try widget.focus.on_did_change_selection.listen(entry, Registration.onSelectionChange);
        errdefer widget.focus.on_did_change_selection.unlisten(entry.selection_listener);
        entry.scroll_listener = try widget.focus.on_did_change_scroll.listen(entry, Registration.onScrollChange);
        errdefer widget.focus.on_did_change_scroll.unlisten(entry.scroll_listener);
        if (widget.on_did_change_sticky_scroll_focused) |changes| {
            entry.sticky_listener = try changes.listenDisposable(entry, Registration.onStickyFocusChange);
        }
        errdefer if (entry.sticky_listener) |listener| listener.dispose();
        if (widget.tree_find) |find| {
            entry.find_listener = try find.on_did_change_find_open_state.listenDisposable(entry, Registration.onFindOpenChange);
        }
        errdefer if (entry.find_listener) |listener| listener.dispose();
        if (widget.tree_find) |find| {
            entry.pattern_listener = try find.on_did_change_find_pattern.listenDisposable(entry, Registration.onFindPatternChange);
        }
        errdefer if (entry.pattern_listener) |listener| listener.dispose();
        entry.dispose_listener = try widget.focus.on_did_dispose.listen(entry, Registration.onDispose);
        errdefer widget.focus.on_did_dispose.unlisten(entry.dispose_listener);
        if (widget.list_widget) |list_widget| {
            if (list_widget.multiple_selection_controller == null) {
                list_widget.multiple_selection_controller = self.multipleSelectionController();
            }
        }
        try self.applyConfiguredOptions(widget);
        self.applyFindDefaults(widget);
        try self.lists.append(self.allocator, entry);
        errdefer _ = self.lists.pop();
        try self.ensureContextScope(entry);
        if (widget.focus.focused) self.last_focused_widget = entry;
        self.refreshScopedContext(entry);
        if (widget.focus.focused) {
            if (self.context_key_service) |keys| {
                if (entry.widget.context_scope) |scope| keys.setActiveScope(scope);
            }
            self.on_did_change_find_input.fire({}) catch {};
        }
    }

    fn unregister(self: *ListService, entry: *Registration) void {
        const index = std.mem.indexOfScalar(*Registration, self.lists.items, entry) orelse return;
        _ = self.lists.orderedRemove(index);
        const was_last = self.last_focused_widget == entry;
        if (was_last) self.last_focused_widget = null;
        entry.widget.focus.on_did_focus.unlisten(entry.focus_listener);
        entry.widget.focus.on_did_change.unlisten(entry.focus_change_listener);
        entry.widget.focus.on_did_change_selection.unlisten(entry.selection_listener);
        entry.widget.focus.on_did_change_scroll.unlisten(entry.scroll_listener);
        if (entry.sticky_listener) |listener| listener.dispose();
        if (entry.find_listener) |listener| listener.dispose();
        if (entry.pattern_listener) |listener| listener.dispose();
        entry.widget.focus.on_did_dispose.unlisten(entry.dispose_listener);
        entry.disposeContextScope();
        self.allocator.destroy(entry);
        if (was_last) {
            if (self.last_selection) |keys| keys.update(false, 0);
            self.on_did_change_find_input.fire({}) catch {};
        }
    }
};

/// Portable slice of `WorkbenchTable<TRow>`.
///
/// The workbench-owned context key service, remaining configuration options,
/// resource navigator/open events, scoped styles and instantiation-service
/// option normalization are not part of the current portable list service.
/// Registration supplies the shared `workbench.list.multiSelectModifier`
/// controller. What is kept is the table owner wrapping a `Table`, list-focus
/// tracking, ListService registration, scroll/selection notifications and the
/// `multipleSelectionSupport` option update.
pub const WorkbenchTableOptions = struct {
    table: table_mod.Options = .{},
    selection_navigation: bool = false,
};

pub const WorkbenchTable = struct {
    allocator: std.mem.Allocator,
    table: *table_mod.Table,
    focus: ListFocus,
    selection_navigation: bool = false,
    multiple_selection_support: bool = true,
    horizontal_scrolling: ?bool = null,
    service: ?*ListService = null,
    context_key_service: ?*contextkey.ScopedContextKeyService = null,
    on_did_change_focus: Emitter(table_mod.TableEvent),
    on_did_change_selection: Emitter(table_mod.TableEvent),
    on_did_open: Emitter(OpenEvent(?list_mod.Element)),
    on_context_menu: Emitter(table_mod.TableContextMenuEvent),
    last_focus: ?[]usize = null,
    last_selection: ?[]usize = null,

    pub fn init(
        allocator: std.mem.Allocator,
        delegate: table_mod.TableVirtualDelegate,
        columns: []const table_mod.TableColumn,
        renderers: []const table_mod.TableRenderer,
        options: WorkbenchTableOptions,
    ) !*WorkbenchTable {
        const self = try allocator.create(WorkbenchTable);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .table = undefined,
            .focus = ListFocus.init(allocator),
            .selection_navigation = options.selection_navigation,
            .multiple_selection_support = options.table.multiple_selection_support,
            .horizontal_scrolling = options.table.horizontal_scrolling,
            .on_did_change_focus = .init(allocator),
            .on_did_change_selection = .init(allocator),
            .on_did_open = .init(allocator),
            .on_context_menu = .init(allocator),
        };
        errdefer self.focus.deinit();
        self.table = try table_mod.Table.initWithOptions(
            allocator,
            delegate,
            columns,
            renderers,
            options.table,
        );
        errdefer self.table.deinit();

        self.table.list.selection_context = self;
        self.table.list.on_selection = onSelection;
        self.table.list.on_focus = onFocus;
        self.table.list.activation_context = self;
        self.table.list.on_activate = onActivate;
        self.table.list.on_context_menu = onContextMenu;
        self.table.list.view.setScrollObserver(.{ .context = self, .callback = onScroll });
        return self;
    }

    pub fn deinit(self: *WorkbenchTable) void {
        self.focus.deinit();
        if (self.last_focus) |values| self.allocator.free(values);
        if (self.last_selection) |values| self.allocator.free(values);
        self.table.deinit();
        self.on_did_change_focus.deinit();
        self.on_did_change_selection.deinit();
        self.on_did_open.deinit();
        self.on_context_menu.deinit();
        self.allocator.destroy(self);
    }

    fn onSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context orelse return));
        self.focus.notifySelectionChanged();
        self.emitChange(&self.on_did_change_selection, &self.last_selection, self.table.list.getSelection());
    }

    fn onFocus(context: ?*anyopaque) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context orelse return));
        self.focus.notifySelectionChanged();
        self.emitChange(&self.on_did_change_focus, &self.last_focus, self.table.list.getFocus());
    }

    fn onActivate(context: ?*anyopaque, index: usize) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context orelse return));
        self.on_did_open.fire(.{
            .editor_options = .{},
            .side_by_side = false,
            .element = self.table.row(index),
            .browser_event = null,
        }) catch {};
    }

    fn onContextMenu(context: ?*anyopaque, index: ?usize, event: *const ui.MouseEvent) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context orelse return));
        self.on_context_menu.fire(.{
            .element = if (index) |value| self.table.row(value) else null,
            .index = index,
            .event = event,
        }) catch {};
    }

    fn emitChange(
        self: *WorkbenchTable,
        emitter: *Emitter(table_mod.TableEvent),
        previous: *?[]usize,
        indexes: []const usize,
    ) void {
        if (previous.*) |known| {
            if (std.mem.eql(usize, known, indexes)) return;
        }
        const snapshot = self.allocator.dupe(usize, indexes) catch return;
        if (previous.*) |known| self.allocator.free(known);
        previous.* = snapshot;
        const elements = self.allocator.alloc(list_mod.Element, snapshot.len) catch return;
        defer self.allocator.free(elements);
        for (snapshot, 0..) |index, position| {
            elements[position] = self.table.row(index) orelse return;
        }
        emitter.fire(.{ .indexes = snapshot, .elements = elements }) catch {};
    }

    fn onContextScope(context: *anyopaque, scope: ?*contextkey.ScopedContextKeyService) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        self.context_key_service = scope;
    }

    fn onScroll(context: *anyopaque) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        self.focus.notifyScrollChanged();
    }

    fn runNavigation(context: *anyopaque, operation: Navigation) anyerror!void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        var event = operation.keyboardEvent(false, null);
        _ = self.table.handleKey(&event);
    }

    fn selectionCount(context: *anyopaque) usize {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        return self.table.getSelection().len;
    }

    fn selectionIndices(context: *anyopaque) []const usize {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        return self.table.list.getSelection();
    }

    fn setSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        self.table.list.selectOnlyArray(indices);
    }

    fn focusIndices(context: *anyopaque) []const usize {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        return self.table.list.getFocus();
    }

    fn setFocusIndices(context: *anyopaque, indices: []const usize) void {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        self.table.list.setFocusIndices(indices);
    }

    fn hasFocus(context: *anyopaque) bool {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        return self.table.list.getFocus().len > 0;
    }

    fn scrollBoundary(context: *anyopaque) ListScrollBoundary {
        const self: *WorkbenchTable = @ptrCast(@alignCast(context));
        return scrollBoundaryFor(
            self.table.scrollTop(),
            self.table.scrollHeight(),
            self.table.renderHeight(),
        );
    }

    pub fn workbenchWidget(self: *WorkbenchTable) WorkbenchListWidget {
        return .{
            .context = self,
            .focus = &self.focus,
            .run = runNavigation,
            .list_widget = &self.table.list,
            .horizontal_scrolling = self.horizontal_scrolling,
            .selection_count = selectionCount,
            .has_focus = hasFocus,
            .selection_indices = selectionIndices,
            .set_selection_indices = setSelectionIndices,
            .focus_indices = focusIndices,
            .set_focus_indices = setFocusIndices,
            .multiple_selection_support = self.multiple_selection_support,
            .selection_navigation = self.selection_navigation,
            .scroll_boundary = scrollBoundary,
            .on_context_scope = onContextScope,
        };
    }

    /// Registers this table with the workbench list service, like the
    /// constructor body of upstream `WorkbenchTable`.
    pub fn attachList(self: *WorkbenchTable, service: *ListService) !void {
        if (self.service != null) return;
        try service.register(self.workbenchWidget());
        self.service = service;
    }

    pub fn domFocus(self: *WorkbenchTable) void {
        self.table.domFocus();
        self.focus.setFocused(true);
    }

    pub fn setDomFocus(self: *WorkbenchTable, focused: bool) void {
        self.table.setDomFocus(focused);
        self.focus.setFocused(focused);
    }

    pub fn updateOptions(self: *WorkbenchTable, options: table_mod.OptionsUpdate) !void {
        try self.table.updateOptions(options);
        if (options.multiple_selection_support) |value| {
            self.multiple_selection_support = value;
            if (self.service) |service| service.updateMultipleSelectionSupport(&self.focus, value);
        }
    }

    pub fn getSelection(self: *const WorkbenchTable) []const usize {
        return self.table.getSelection();
    }

    pub fn getFocus(self: *const WorkbenchTable) []const usize {
        return self.table.getFocus();
    }

    pub fn setSelection(self: *WorkbenchTable, indexes: []const usize) void {
        self.table.setSelection(indexes);
    }

    pub fn setFocus(self: *WorkbenchTable, indexes: []const usize) void {
        self.table.setFocus(indexes);
    }

    pub fn getSelectedElements(self: *const WorkbenchTable) ![]list_mod.Element {
        return self.table.getSelectedElements();
    }

    pub fn getFocusedElements(self: *const WorkbenchTable) ![]list_mod.Element {
        return self.table.getFocusedElements();
    }

    pub fn setAnchor(self: *WorkbenchTable, index: ?usize) void {
        self.table.setAnchor(index);
    }

    pub fn getAnchor(self: *const WorkbenchTable) ?usize {
        return self.table.getAnchor();
    }

    pub fn row(self: *const WorkbenchTable, index: usize) ?list_mod.Element {
        return self.table.row(index);
    }

    pub fn indexOf(self: *const WorkbenchTable, element: list_mod.Element) ?usize {
        return self.table.indexOf(element);
    }

    pub fn length(self: *const WorkbenchTable) usize {
        return self.table.length();
    }

    pub fn rerender(self: *WorkbenchTable) !void {
        try self.table.rerender();
    }

    pub fn reveal(self: *WorkbenchTable, index: usize, relative_top: ?f64) void {
        self.table.reveal(index, relative_top);
    }

    pub fn getRelativeTop(self: *const WorkbenchTable, index: usize) ?f64 {
        return self.table.getRelativeTop(index);
    }

    pub fn focusFirst(self: *WorkbenchTable) void {
        self.table.focusFirst();
    }

    pub fn focusLast(self: *WorkbenchTable) void {
        self.table.focusLast();
    }

    pub fn focusNext(self: *WorkbenchTable, count: usize, loop: bool) void {
        self.table.focusNext(count, loop);
    }

    pub fn focusPrevious(self: *WorkbenchTable, count: usize, loop: bool) void {
        self.table.focusPrevious(count, loop);
    }

    pub fn getHTMLElement(self: *const WorkbenchTable) ?*ui.Node {
        return self.table.getHTMLElement();
    }

    pub fn handleKey(self: *WorkbenchTable, event: *const ui.KeyEvent) bool {
        return self.table.handleKey(event);
    }

    pub fn handleMouse(self: *WorkbenchTable, event: *const ui.MouseEvent) bool {
        return self.table.handleMouse(event);
    }
};

/// Portable slice of `WorkbenchPagedList<T>`.
///
/// The workbench-owned scoped context key service, remaining configuration
/// options, resource navigator/open events, scoped styles and
/// instantiation-service option normalization are not part of the current
/// portable list service. Registration supplies the shared
/// `workbench.list.multiSelectModifier` controller. What is kept is the
/// workbench owner wrapping a `PagedList`, list-focus tracking, ListService
/// registration, scroll/selection notifications and the `selectionNavigation`
/// / `multipleSelectionSupport` options.
pub const WorkbenchPagedListOptions = struct {
    paged: list_paging.Options = .{},
    selection_navigation: bool = false,
};

pub fn WorkbenchPagedList(comptime T: type) type {
    const Paged = list_paging.PagedList(T);
    const Renderer = list_paging.IPagedRenderer(T);
    const Model = list_paging.IPagedModel(T);

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        paged: *Paged,
        focus: ListFocus,
        selection_navigation: bool = false,
        multiple_selection_support: bool = true,
        horizontal_scrolling: ?bool = null,
        service: ?*ListService = null,

        pub fn init(
            allocator: std.mem.Allocator,
            delegate: list_mod.VirtualDelegate,
            renderers: []const Renderer,
            model: Model,
            options: WorkbenchPagedListOptions,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .paged = undefined,
                .focus = ListFocus.init(allocator),
                .selection_navigation = options.selection_navigation,
                .multiple_selection_support = options.paged.multiple_selection_support,
                .horizontal_scrolling = options.paged.horizontal_scrolling,
            };
            errdefer self.focus.deinit();
            self.paged = try Paged.initWithOptions(
                allocator,
                delegate,
                renderers,
                model,
                options.paged,
            );
            errdefer self.paged.deinit();

            const widget = self.paged.widget();
            widget.selection_context = self;
            widget.on_selection = onSelection;
            widget.on_focus = onFocus;
            widget.view.setScrollObserver(.{ .context = self, .callback = onScroll });
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.focus.deinit();
            self.paged.deinit();
            self.allocator.destroy(self);
        }

        fn onSelection(context: ?*anyopaque, _: ?usize) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            self.focus.notifySelectionChanged();
        }

        fn onFocus(context: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context orelse return));
            self.focus.notifySelectionChanged();
        }

        fn onScroll(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.focus.notifyScrollChanged();
        }

        fn runNavigation(context: *anyopaque, operation: Navigation) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            var event = operation.keyboardEvent(false, null);
            _ = self.paged.widget().handleKey(&event);
        }

        fn selectionCount(context: *anyopaque) usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.paged.widget().getSelection().len;
        }

        fn selectionIndices(context: *anyopaque) []const usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.paged.widget().getSelection();
        }

        fn setSelectionIndices(context: *anyopaque, indices: []const usize) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.paged.widget().selectOnlyArray(indices);
        }

        fn focusIndices(context: *anyopaque) []const usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.paged.widget().getFocus();
        }

        fn setFocusIndices(context: *anyopaque, indices: []const usize) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.paged.widget().setFocusIndices(indices);
        }

        fn hasFocus(context: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.paged.widget().getFocus().len > 0;
        }

        fn scrollBoundary(context: *anyopaque) ListScrollBoundary {
            const self: *Self = @ptrCast(@alignCast(context));
            const view = &self.paged.widget().view;
            return scrollBoundaryFor(
                view.scroll_top,
                view.scrollHeight(),
                view.viewport_height,
            );
        }

        pub fn workbenchWidget(self: *Self) WorkbenchListWidget {
            return .{
                .context = self,
                .focus = &self.focus,
                .run = runNavigation,
                .list_widget = self.paged.widget(),
                .horizontal_scrolling = self.horizontal_scrolling,
                .selection_count = selectionCount,
                .has_focus = hasFocus,
                .selection_indices = selectionIndices,
                .set_selection_indices = setSelectionIndices,
                .focus_indices = focusIndices,
                .set_focus_indices = setFocusIndices,
                .multiple_selection_support = self.multiple_selection_support,
                .selection_navigation = self.selection_navigation,
                .scroll_boundary = scrollBoundary,
            };
        }

        /// Registers this paged list with the workbench list service, like the
        /// constructor body of upstream `WorkbenchPagedList`.
        pub fn attachList(self: *Self, service: *ListService) !void {
            if (self.service != null) return;
            try service.register(self.workbenchWidget());
            self.service = service;
        }

        pub fn domFocus(self: *Self) void {
            self.paged.widget().setFocus(true);
            self.focus.setFocused(true);
        }

        pub fn setDomFocus(self: *Self, focused: bool) void {
            self.paged.widget().setFocus(focused);
            self.focus.setFocused(focused);
        }

        pub fn updateOptions(self: *Self, options: list_paging.OptionsUpdate) !void {
            try self.paged.updateOptions(options);
            if (options.multiple_selection_support) |value| {
                self.multiple_selection_support = value;
                if (self.service) |service| service.updateMultipleSelectionSupport(&self.focus, value);
            }
        }
    };
}
