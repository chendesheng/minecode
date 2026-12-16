// Terminal Search view: the TUI adapter over the portable controller in
// `src/vs/workbench/contrib/search/browser/searchView.zig`.
//
// The query lifecycle, messages, focus state, data source, ordering and action
// helpers live under `src/vs/workbench/contrib/search` and
// `src/vs/workbench/services/search`. This file owns terminal layout, focus,
// the DOM result body, mouse handling and the workbench callbacks that open
// editors or apply replacement edits.
//
// Terminal adaptations:
// - the result hierarchy is the shared `CompressibleAsyncDataTree` over
//   `SearchViewDataSource`; rows are retained DOM templates in the shared row
//   host and the body, header and status survive relayout. The view keeps the
//   flattened visible-row projection for its ported action/navigation
//   adapters;
// - the input rows are DOM built by `contrib/search/browser/searchWidget.zig`
//   and mounted under the owning workbench window;
// - multi-selection, context menus and drag/drop are not ported;
// - opening a match is explicit (Enter/click) rather than focusing a browser
//   tree row.

const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const async_tree = @import("../../../../base/browser/ui/tree/asyncDataTree.zig");
const abstract_tree = @import("../../../../base/browser/ui/tree/abstractTree.zig");
const IndentGuides = @import("../../../../base/browser/ui/tree/abstractTree.zig").RenderIndentGuides;
const search_editor = @import("../../searchEditor/browser/searchEditorSerialization.zig");
const search_editor_view = @import("../../searchEditor/browser/searchEditor.zig");
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const keybinding_service = @import("../../../services/keybinding/browser/keybindingService.zig");
const resolved_keybinding_item = @import("../../../../platform/keybinding/common/resolvedKeybindingItem.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybinding_registry = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const search = @import("../../../services/search/common/search.zig");
const search_model = @import("./searchTreeModel/searchModel.zig");
const SearchModel = search_model.SearchModel;
const controller_mod = @import("./searchView.zig");
const Controller = controller_mod.SearchView;
const ControllerField = controller_mod.Field;
const ControllerOption = controller_mod.Option;
const results_view = @import("./searchResultsView.zig");
const top_bar = @import("./searchActionsTopBar.zig");
const actions_base = @import("./searchActionsBase.zig");
const remove_replace = @import("./searchActionsRemoveReplace.zig");
const configuration_mod = @import("../../../services/configuration/browser/configurationService.zig");
const ConfigurationService = configuration_mod.ConfigurationService;
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const tree = @import("./searchTreeModel/searchTreeCommon.zig");
const SearchResult = tree.SearchResult;
const FileMatch = tree.FileMatch;
const FolderMatch = tree.FolderMatch;
const Match = tree.Match;
const ChangeEvent = tree.ChangeEvent;
const replace_service = @import("./replaceService.zig");
const BulkEditService = @import("../../../../editor/browser/services/bulkEditService.zig").IBulkEditService;
const WorkingCopyService = @import("../../../services/workingCopy/common/workingCopyService.zig").WorkingCopyService;
const css = @import("media/searchview_css.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");
const widget_mod = @import("./searchWidget.zig");
const SearchWidget = widget_mod.SearchWidget;
const Field = widget_mod.Field;
const Option = widget_mod.Option;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;

const base_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const base_foreground = ui.Color{ .r = 210, .g = 210, .b = 210 };
const base_dim = ui.Color{ .r = 135, .g = 135, .b = 142 };
const base_header_background = ui.Color{ .r = 38, .g = 38, .b = 42 };
const base_selected_background = ui.Color{ .r = 55, .g = 65, .b = 80 };

const base_match_background = ui.Color{ .r = 88, .g = 71, .b = 47 };
const base_replace_background = ui.Color{ .r = 50, .g = 79, .b = 49 };
const base_removed_background = ui.Color{ .r = 92, .g = 50, .b = 52 };
const base_badge_background = ui.Color{ .r = 74, .g = 74, .b = 80 };
const base_hover_background = ui.Color{ .r = 42, .g = 42, .b = 46 };
const base_scrollbar_track_color = ui.Color{ .r = 30, .g = 32, .b = 40 };
const base_scrollbar_thumb_color = ui.Color{ .r = 105, .g = 108, .b = 122 };

pub const Action = enum { unhandled, handled, focus_editor };

/// Workbench integration points. The search view does not import the
/// workbench; the terminal shell implements these callbacks.
pub const Host = struct {
    context: *anyopaque,
    replace_service: replace_service.ReplaceService,
    open_results: *const fn (context: *anyopaque, config: search_editor_view.Config, snapshot: search_editor.Snapshot) anyerror!void,
    open_match: *const fn (context: *anyopaque, path: []const u8, range: ?Range) anyerror!void,
    highlight_range: *const fn (context: *anyopaque, path: []const u8, range: ?Range) void,
    read_file: *const fn (context: *anyopaque, allocator: Allocator, path: []const u8) anyerror!?[]u8,
    extra_files: *const fn (context: *anyopaque, allocator: Allocator) anyerror![][]u8,
    free_paths: *const fn (context: *anyopaque, allocator: Allocator, paths: [][]u8) void,
    active_selection_text: *const fn (context: *anyopaque, allocator: Allocator) anyerror!?[]u8,
    confirm_replace_all: *const fn (context: *anyopaque, message: []const u8) anyerror!void,
};

pub const Row = tree.Node;
const SearchTreeElement = struct { node: Row };
const SearchTree = async_tree.CompressibleAsyncDataTree(*SearchResult, *SearchTreeElement);

/// A live row's retained DOM template. The shared row host owns the outer row
/// node and keeps it across frames and relayout; the template owns the
/// rendered contents below it and only rebuilds them when the row's paint
/// state changes.
const SearchRowTemplate = struct {
    surface: *ui.Node,
    signature: ?u64 = null,
};

/// Collapse state keyed by a node id. The ids are owned copies because search
/// nodes (and therefore their id slices) are freed and recreated whenever a
/// query restarts; storing borrowed ids would leave dangling keys while the
/// user types.
const OwnedStringSet = struct {
    allocator: Allocator,
    map: std.StringHashMap(void),

    fn init(allocator: Allocator) OwnedStringSet {
        return .{ .allocator = allocator, .map = std.StringHashMap(void).init(allocator) };
    }

    fn deinit(self: *OwnedStringSet) void {
        self.clear();
        self.map.deinit();
    }

    fn contains(self: *const OwnedStringSet, key: []const u8) bool {
        return self.map.contains(key);
    }

    fn put(self: *OwnedStringSet, key: []const u8) void {
        if (self.map.contains(key)) return;
        const copy = self.allocator.dupe(u8, key) catch return;
        self.map.put(copy, {}) catch self.allocator.free(copy);
    }

    fn remove(self: *OwnedStringSet, key: []const u8) bool {
        if (self.map.fetchRemove(key)) |entry| {
            self.allocator.free(entry.key);
            return true;
        }
        return false;
    }

    fn clear(self: *OwnedStringSet) void {
        var iterator = self.map.keyIterator();
        while (iterator.next()) |key| self.allocator.free(key.*);
        self.map.clearRetainingCapacity();
    }
};

/// Terminal view options. The side bar part owns the title area, so the
/// workbench renders the content without the view's own section header.
pub const RenderOptions = struct {
    show_header: bool = true,
    cell_borders: bool = false,
    border_capabilities: ui.cell_border.Capabilities = .{},
};

const PaneCompositePart = @import("../../../browser/parts/paneCompositePart.zig").PaneCompositePart;
const SearchCommandIds = @import("../common/constants.zig").SearchCommandIds;

const list_service = @import("../../../../platform/list/browser/listService.zig");

pub const SearchView = struct {
    pub const ID = @import("../../../services/search/common/search.zig").VIEW_ID;
    allocator: Allocator,
    workspace: *WorkspaceContextService,
    configuration: *ConfigurationService,
    configuration_listener: ?usize = null,
    title_pane: ?*PaneCompositePart = null,
    title_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    host: Host,
    controller: *Controller,
    model: *SearchModel,
    widget: *SearchWidget,
    tree: *SearchTree,
    tree_elements: std.AutoHashMap(Row, *SearchTreeElement),
    tree_child_slices: std.ArrayList([]*SearchTreeElement),
    rows: std.array_list.Managed(Row),
    depths: std.ArrayList(usize),
    collapsed: OwnedStringSet,
    collapse_seen: OwnedStringSet,
    selected: usize = 0,
    hovered_row: ?usize = null,
    results_hovered: bool = false,
    results_y: usize = 0,
    open_in_editor_rect: ui.Rect = .{},
    open_in_editor_hovered: bool = false,
    scroll: usize = 0,
    visible_rows: usize = 0,
    scrollbar_drag: bool = false,
    last_rect: ui.Rect = .{},
    /// Rows above the search widget: one while the view paints its own
    /// section header, zero when the side bar part paints the title.
    header_rows: usize = 1,
    focus_field: Field = .search,
    results_focused: bool = false,
    list_focus: list_service.ListFocus,
    on_did_change_focus: @import("../../../../base/common/event.zig").Emitter(void),
    panel_focused: bool = false,
    scope: ?*@import("../../../../platform/contextkey/common/contextkey.zig").ScopedContextKeyService = null,
    started_once: bool = false,
    replace_confirmation: ?controller_mod.ReplaceAllRequest = null,
    keybindings: ?*keybinding_service.KeybindingService = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    file_icons: *const file_icon.FileIconThemeData = &.{},
    keybinding_removals: []const *const resolved_keybinding_item.ResolvedKeybindingItem = &.{},
    pending_action: ?Action = null,
    activity_service: ?*ActivityService = null,
    activity_listener: ?usize = null,
    badge_buf: [32]u8 = undefined,
    /// The result body is a DOM subtree in the shared document.
    body: ViewBody = .{},
    header_element: ?*ui.Node = null,
    status_element: ?*ui.Node = null,
    /// Incremented whenever model, configuration or theme state changes the
    /// retained row templates must re-render.
    render_generation: u64 = 0,
    render_background: ui.Color = base_background,
    render_foreground: ui.Color = base_foreground,
    render_selected_background: ui.Color = base_selected_background,
    render_hover_background: ui.Color = base_hover_background,
    render_show_inactive_guides: bool = false,
    render_active_guide: ?ActiveGuide = null,
    render_native_center: bool = false,
    render_row_width: usize = 0,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        workspace: *WorkspaceContextService,
        configuration: *ConfigurationService,
        service: search.ISearchService,
        host: Host,
    ) !*SearchView {
        const self = try allocator.create(SearchView);
        errdefer allocator.destroy(self);
        const widget = try SearchWidget.init(allocator);
        errdefer widget.deinit();
        self.* = .{
            .allocator = allocator,
            .on_did_change_focus = .init(allocator),
            .list_focus = .init(allocator),
            .workspace = workspace,
            .configuration = configuration,
            .host = host,
            .controller = undefined,
            .model = undefined,
            .widget = widget,
            .tree = undefined,
            .tree_elements = std.AutoHashMap(Row, *SearchTreeElement).init(allocator),
            .tree_child_slices = .empty,
            .rows = std.array_list.Managed(Row).init(allocator),
            .depths = .empty,
            .collapsed = OwnedStringSet.init(allocator),
            .collapse_seen = OwnedStringSet.init(allocator),
        };

        errdefer self.on_did_change_focus.deinit();
        errdefer self.list_focus.deinit();
        const controller = try Controller.init(
            allocator,
            io,
            workspace,
            configuration,
            service,
            .{
                .context = self,
                .open_match = hostOpenMatch,
                .highlight_range = hostHighlightRange,
                .replace_service = host.replace_service,
                .active_selection_text = hostActiveSelectionText,
                .extra_files = hostExtraFiles,
                .free_paths = hostFreePaths,
            },
            .{
                .context = self,
                .value = widgetValue,
                .set_value = widgetSetValue,
                .clear = widgetClear,
                .option = widgetOption,
                .set_option = widgetSetOption,
                .replace_visible = widgetReplaceVisible,
                .set_replace_visible = widgetSetReplaceVisible,
                .details_visible = widgetDetailsVisible,
                .set_details_visible = widgetSetDetailsVisible,
                .use_excludes = widgetUseExcludes,
                .focus = widgetFocus,
                .cycle_focus = widgetCycleFocus,
            },
            viewerInterface(self),
        );
        errdefer controller.deinit();
        self.controller = controller;
        self.model = controller.searchModel();
        const search_tree = try initSearchTree(self);
        errdefer search_tree.deinit();
        self.tree = search_tree;

        widget.callbacks = .{
            .context = self,
            .on_change = onWidgetChange,
            .on_submit = onWidgetSubmit,
            .on_escape = onWidgetEscape,
            .on_toggle = onWidgetToggle,
            .on_toggle_replace = onWidgetToggleReplace,
            .on_toggle_details = onWidgetToggleDetails,
            .on_use_excludes = onWidgetUseExcludes,
            .on_replace_all = onWidgetReplaceAll,
        };
        try self.setWidgetValueFromSelection();
        try self.attachConfiguration(configuration);
        return self;
    }

    pub fn deinit(self: *SearchView) void {
        if (self.scope) |scope| scope.deinit();
        if (self.title_listener) |listener| listener.dispose();
        self.list_focus.deinit();
        self.detachConfiguration();
        self.detachActivity();
        self.clearHighlight();
        self.clearReplaceConfirmation();
        self.tree.deinit();
        {
            var iterator = self.tree_elements.valueIterator();
            while (iterator.next()) |element| self.allocator.destroy(element.*);
            self.tree_elements.deinit();
        }
        for (self.tree_child_slices.items) |slice| self.allocator.free(slice);
        self.tree_child_slices.deinit(self.allocator);
        self.body.deinit();
        self.controller.deinit();
        self.widget.deinit();
        self.rows.deinit();
        self.depths.deinit(self.allocator);
        self.collapsed.deinit();
        self.collapse_seen.deinit();
        if (self.keybindings) |service| service.deinit();
        self.on_did_change_focus.deinit();
        self.allocator.destroy(self);
    }

    /// Terminal-specific result-count badge. Its input follows the original
    /// SearchResult event, not the workbench paint loop.
    pub fn attachActivity(self: *SearchView, service: *ActivityService) !void {
        self.detachActivity();
        self.activity_listener = try self.model.result.on_change.listen(self, onResultActivityChanged);
        self.activity_service = service;
        try self.updateActivity();
    }

    pub fn detachActivity(self: *SearchView) void {
        if (self.activity_listener) |id| self.model.result.on_change.unlisten(id);
        self.activity_listener = null;
        if (self.activity_service) |service| service.removeActivity("search", "search.results");
        self.activity_service = null;
    }

    fn onResultActivityChanged(_: ChangeEvent, self: *SearchView) !void {
        try self.updateActivity();
    }

    fn updateActivity(self: *SearchView) !void {
        const service = self.activity_service orelse return;
        const count = self.model.result.count();
        if (count == 0) {
            service.removeActivity("search", "search.results");
            return;
        }
        const text = try std.fmt.bufPrint(&self.badge_buf, "{d}", .{count});
        try service.setViewContainerActivity("search", .{
            .id = "search.results",
            .badge = .{ .description = text },
        });
    }

    /// Number of current search matches, used as the activity-bar badge
    /// source while a search is populated.
    pub fn matchCount(self: *const SearchView) usize {
        return self.controller.matchCount();
    }

    pub fn focus(self: *SearchView) void {
        self.panel_focused = true;
        self.setResultsFocused(false);
        self.focus_field = .search;
        self.widget.focusField(.search);
        self.widget.setFocused(true);
        self.controller.setPanelFocused(true);
        self.controller.focus = .search;
        self.controller.last_focus_input = true;
    }

    fn setResultsFocused(self: *SearchView, focused: bool) void {
        if (self.results_focused == focused) return;
        self.results_focused = focused;
        self.tree.setFocus(focused);
        self.list_focus.setFocused(focused);
        self.on_did_change_focus.fire({}) catch {};
    }

    pub fn focusReplace(self: *SearchView) void {
        self.panel_focused = true;
        self.setResultsFocused(false);
        self.setReplaceVisible(true);
        self.widget.focusField(.replace);
        self.widget.setFocused(true);
        self.focus_field = .replace;
        self.controller.setPanelFocused(true);
        self.controller.focus = .replace;
        self.controller.last_focus_input = true;
    }

    pub fn seedFromSelection(self: *SearchView) !void {
        try self.setWidgetValueFromSelection();
    }

    pub fn blur(self: *SearchView) void {
        self.panel_focused = false;
        self.setResultsFocused(false);
        self.widget.setFocused(false);
        self.controller.setPanelFocused(false);
    }

    pub fn registerList(self: *SearchView, service: *list_service.ListService) !void {
        const list = &self.tree.tree.view.widget;
        list.selection_context = self;
        list.on_selection = onListSelection;
        list.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .list_widget = list,
            .update_tree_options = applyTreeOptions,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .selection_navigation = true,
            .scroll_boundary = listScrollBoundary,
            .tree_element_state = treeElementState,
            .clear_selection = clearListSelection,
            .has_focus = hasListFocus,
            .sticky_scroll_focused = stickyScrollFocused,
            .on_did_change_sticky_scroll_focused = &self.tree.tree.view.on_did_change_sticky_scroll_focused,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .focus_parent = focusParentList,
            .collapse_all = collapseAllList,
            .collapse_all_to_focus = collapseAllToFocusList,
            .select_all = selectAllList,
            .sticky_scroll_collapse = stickyScrollCollapseList,
            .sticky_scroll_select = stickyScrollSelectList,
            .sticky_scroll_toggle_expand = stickyScrollToggleExpandList,
            .tree_find = self.tree.tree.view.treeFindAccess(),
        });
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree.OptionsUpdate) !void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.selectAll();
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *SearchView = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return list_service.scrollBoundaryFor(
            @floatFromInt(self.scroll),
            @floatFromInt(self.rows.items.len),
            @floatFromInt(self.visible_rows),
        );
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *SearchView = @ptrCast(@alignCast(context));
        return self.tree.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.tree.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        self.focusResults();
        if (operation == .toggle_expand) {
            const row = self.selectedRow() orelse return;
            if (row != .match) self.toggleRow(row);
            return;
        }
        var event = operation.keyboardEvent(false, null);
        _ = self.handleKey(&event);
    }

    pub fn focusResults(self: *SearchView) void {
        self.panel_focused = true;
        self.setResultsFocused(true);
        self.widget.setFocused(false);
        self.controller.setPanelFocused(true);
        self.controller.focus = .results;
        self.controller.last_focus_input = false;
    }

    pub fn isFocused(self: *const SearchView) bool {
        return self.panel_focused;
    }

    pub fn isSearchPending(self: *const SearchView) bool {
        return self.controller.isSearchPending();
    }

    pub fn dispatchSearch(context: *anyopaque, now: i64, progress: bool) bool {
        const self: *SearchView = @ptrCast(@alignCast(context));
        const changed = self.controller.dispatch(now, progress) catch false;
        if (changed) self.rebuildRows();
        return changed;
    }

    fn setWidgetValueFromSelection(self: *SearchView) !void {
        if (self.host.active_selection_text(self.host.context, self.allocator) catch null) |text| {
            defer self.allocator.free(text);
            if (text.len > 0) try self.widget.setValue(.search, text);
        }
    }

    fn onWidgetChange(context: ?*anyopaque, field: Field, value: []const u8) void {
        _ = value;
        const self: *SearchView = @ptrCast(@alignCast(context orelse return));
        if (field == .search) self.setReplaceAllActionState(false);
        defer self.updateTitleActions();
        self.controller.onQueryInputChanged(controllerField(field));
    }

    fn onWidgetSubmit(context: ?*anyopaque, field: Field) void {
        const self: *SearchView = @ptrCast(@alignCast(context orelse return));
        switch (field) {
            .search, .includes, .excludes => self.controller.submitQuery() catch {},
            .replace => {
                self.controller.debounce_at = null;
                self.controller.triggerQueryChange(true, false) catch {};
            },
        }
    }

    fn onWidgetEscape(context: ?*anyopaque, field: Field) void {
        _ = field;
        const self: *SearchView = @ptrCast(@alignCast(context orelse return));
        if (self.widget.replace_visible and self.focus_field == .replace and self.widget.focus_control == null) {
            self.setReplaceVisible(!self.widget.replace_visible);
            self.focus_field = .search;
            self.setControllerFocusFromField();
            return;
        }
        self.panel_focused = false;
        self.controller.setPanelFocused(false);
    }

    fn onWidgetToggle(context: ?*anyopaque, option: Option) void {
        const self: *SearchView = @ptrCast(@alignCast(context orelse return));
        self.toggleOption(option);
    }

    fn onWidgetToggleReplace(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.setReplaceVisible(!self.widget.replace_visible);
    }

    fn onWidgetToggleDetails(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.commandToggleDetails();
    }

    fn onWidgetUseExcludes(context: *anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.controller.debounce_at = null;
        self.controller.triggerQueryChange(true, false) catch {};
    }

    fn setReplaceVisible(self: *SearchView, visible: bool) void {
        self.widget.setReplaceVisible(visible);
        self.updateReplaceAllActionState();
    }

    fn updateReplaceAllActionState(self: *SearchView) void {
        const query = self.model.query orelse return self.setReplaceAllActionState(false);
        self.setReplaceAllActionState(self.model.result.count() > 0 and self.model.replacePattern() != null and
            std.mem.eql(u8, query.pattern, std.mem.trim(u8, self.widget.value(.search), " \t\r\n")));
    }

    fn setReplaceAllActionState(self: *SearchView, enabled: bool) void {
        self.widget.replace_all_enabled = enabled;
        self.model.replace_active = self.widget.replace_visible and enabled;
        self.render_generation +%= 1;
    }

    fn onWidgetReplaceAll(context: ?*anyopaque) void {
        const self: *SearchView = @ptrCast(@alignCast(context orelse return));
        self.commandReplaceAll();
    }

    fn ensureKeybindings(self: *SearchView) !void {
        if (self.keybindings != null) return;
        const service = try keybinding_service.KeybindingService.initWithOptions(self.allocator, .{
            .rules = &search_keybinding_rules,
            .executor = .{ .context = self, .execute = executeSearchCommand },
            .overrides = self.keybinding_removals,
        });
        self.keybindings = service;
    }

    /// Rebuilds the search shortcut host after the user keymap changed. The
    /// removals stay borrowed from the workbench's keymap owner.
    pub fn reloadKeybindings(
        self: *SearchView,
        overrides: []const *const resolved_keybinding_item.ResolvedKeybindingItem,
    ) void {
        if (self.keybindings) |service| {
            service.deinit();
            self.keybindings = null;
        }
        self.keybinding_removals = overrides;
    }

    fn executeSearchCommand(context: *anyopaque, command: []const u8) anyerror!void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        self.pending_action = self.runSearchCommand(command);
    }

    fn runSearchCommand(self: *SearchView, command: []const u8) ?Action {
        if (std.mem.eql(u8, command, "search.action.toggleReplace")) {
            self.setReplaceVisible(!self.widget.replace_visible);
            self.focus_field = if (self.widget.replace_visible) .replace else .search;
            self.widget.focusField(self.focus_field);
            self.setControllerFocusFromField();
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.toggleCaseSensitive")) {
            self.toggleOption(.match_case);
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.toggleWholeWord")) {
            self.toggleOption(.whole_word);
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.toggleRegex")) {
            self.toggleOption(.regex);
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.togglePreserveCase")) {
            self.toggleOption(.preserve_case);
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.replace")) {
            if (self.results_focused and self.model.isReplaceActive()) {
                self.replaceSelected();
            } else {
                self.openInEditor() catch self.controller.reportOpenInEditorError();
            }
            return .handled;
        }
        if (std.mem.eql(u8, command, "search.action.replaceAll")) {
            self.commandReplaceAll();
            return .handled;
        }
        return null;
    }

    fn toggleOption(self: *SearchView, option: Option) void {
        self.controller.toggleOption(controllerOption(option)) catch {};
    }

    pub fn startSearch(self: *SearchView) !void {
        self.clearReplaceConfirmation();
        // Enter submits the current value; it must cancel a pending
        // search-on-type debounce instead of letting it start a second query.
        self.controller.debounce_at = null;
        try self.controller.triggerQueryChange(false, false);
        self.rebuildRows();
    }

    pub fn setWorkspace(self: *SearchView, workspace: *WorkspaceContextService) void {
        self.workspace = workspace;
        self.controller.workspace = workspace;
    }

    pub fn attachConfiguration(self: *SearchView, service: *ConfigurationService) !void {
        self.detachConfiguration();
        self.configuration = service;
        self.controller.configuration = service;
        self.configuration_listener = try service.listenConfigurationChange(self, onConfigurationChanged);
        self.controller.onConfigurationChanged();
        self.rebuildRows();
    }

    pub fn detachConfiguration(self: *SearchView) void {
        if (self.configuration_listener) |id| self.configuration.unlistenConfigurationChange(id);
        self.configuration_listener = null;
    }

    fn onConfigurationChanged(change: configuration_mod.Change, self: *SearchView) !void {
        const config = @import("../../../../platform/configuration/common/configuration.zig");
        if (config.affectsConfiguration(change, "search") or
            config.affectsConfiguration(change, "files.exclude") or
            config.affectsConfiguration(change, "files.encoding"))
        {
            self.controller.onConfigurationChanged();
        } else if (config.affectsConfiguration(change, "workbench.tree")) {
            self.rebuildRows();
        }
    }

    fn clearHighlight(self: *SearchView) void {
        self.host.highlight_range(self.host.context, "", null);
    }

    fn setControllerFocusFromField(self: *SearchView) void {
        self.widget.focus_field = self.focus_field;
        self.controller.focus = switch (self.focus_field) {
            .search => .search,
            .replace => .replace,
            .includes => .includes,
            .excludes => .excludes,
        };
        self.controller.setPanelFocused(true);
        self.controller.last_focus_input = true;
    }

    fn syncFieldFromController(self: *SearchView) void {
        self.focus_field = switch (self.controller.focus) {
            .search => .search,
            .replace => .replace,
            .includes => .includes,
            .excludes => .excludes,
            .results => .search,
        };
        self.widget.focusField(self.focus_field);
        self.setResultsFocused(self.controller.focus == .results);
        if (self.results_focused) {
            self.panel_focused = true;
        }
    }

    fn selectedRow(self: *const SearchView) ?Row {
        if (self.selected >= self.rows.items.len) return null;
        return self.rows.items[self.selected];
    }

    fn rowId(row: Row) []const u8 {
        return row.id();
    }

    fn rowExpanded(self: *const SearchView, row: Row) bool {
        return !self.collapsed.contains(rowId(row));
    }

    fn toggleRow(self: *SearchView, row: Row) void {
        const id = rowId(row);
        if (self.collapsed.contains(id)) {
            _ = self.collapsed.remove(id);
        } else {
            self.collapsed.put(id);
        }
        self.rebuildRows();
    }

    pub fn attachTitleActions(self: *SearchView, pane: *PaneCompositePart) !void {
        if (self.title_listener) |listener| listener.dispose();
        self.title_listener = null;
        self.title_pane = pane;
        self.title_listener = try pane.on_did_pane_composite_open.listenSignal(self, onCompositeOpened);
        self.updateTitleActions();
    }

    fn onCompositeOpened(self: *SearchView) !void {
        self.updateTitleActions();
    }

    /// The Search view owns its title toolbar state. Input and result/tree
    /// events call this handler; rendering never recomputes command state.
    pub fn updateTitleActions(self: *SearchView) void {
        const pane = self.title_pane orelse return;
        if (!std.mem.eql(u8, pane.active_id orelse "", "search")) return;
        const tree_mode = self.controller.viewMode() == .tree;
        const expanded = self.hasExpandedResults();
        const has_results = self.matchCount() != 0;
        pane.setTitleActions(&.{
            .{ .id = SearchCommandIds.refresh_search_results, .label = "Refresh", .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻"), .enabled = self.widget.value(.search).len != 0 },
            .{ .id = SearchCommandIds.clear_search_results, .label = "Clear Search Results", .icon = icon_presentation.codicon(codicons.Codicon.clearAll, "×"), .enabled = has_results },
            if (tree_mode)
                .{ .id = SearchCommandIds.view_as_list, .label = "View as List", .icon = icon_presentation.codicon(codicons.Codicon.listFlat, "L") }
            else
                .{ .id = SearchCommandIds.view_as_tree, .label = "View as Tree", .icon = icon_presentation.codicon(codicons.Codicon.listTree, "T") },
            if (expanded or !has_results)
                .{ .id = SearchCommandIds.collapse_search_results, .label = "Collapse All", .icon = icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟"), .enabled = has_results }
            else
                .{ .id = SearchCommandIds.expand_search_results, .label = "Expand All", .icon = icon_presentation.codicon(codicons.Codicon.expandAll, "⊞") },
        }, &.{}) catch {};
    }

    fn rebuildRows(self: *SearchView) void {
        defer self.updateTitleActions();
        self.updateReplaceAllActionState();
        self.render_generation +%= 1;
        const previous_elements = self.tree_elements;
        self.tree_elements = std.AutoHashMap(Row, *SearchTreeElement).init(self.allocator);
        for (self.tree_child_slices.items) |slice| self.allocator.free(slice);
        self.tree_child_slices.clearRetainingCapacity();
        defer {
            var previous = previous_elements;
            var iterator = previous.valueIterator();
            while (iterator.next()) |element| self.allocator.destroy(element.*);
            previous.deinit();
        }
        _ = self.tree.setInput(self.model.result) catch {};
        // AsyncDataTree marks freshly created wrappers stale/collapsed until
        // their children are loaded. Re-expand the rows the view considers
        // open so the default-expanded result tree requested by the pinned
        // view (files and `alwaysExpand` folders) is actually loaded.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const data_source = results_view.SearchViewDataSource.init(self.model.result, searchViewState(self));
        if (data_source.visibleRows(arena.allocator(), .{
            .context = self,
            .is_collapsed = viewerIsCollapsed,
            .on_visit = visitCollapseNode,
        })) |visible| {
            for (visible) |row| {
                if (self.collapsed.contains(row.node.id())) continue;
                if (self.tree_elements.get(row.node)) |element| {
                    _ = self.tree.expand(element, false);
                    _ = self.tree.updateChildren(element, false, false) catch {};
                }
            }
        } else |_| {}
        self.rows.clearRetainingCapacity();
        self.depths.clearRetainingCapacity();
        const count = self.tree.count();
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const wrapper = self.tree.renderedItem(index) orelse continue;
            const row = wrapper.node;
            const rendered = self.tree.renderedRow(index) orelse continue;
            self.rows.append(row) catch break;
            self.depths.append(self.allocator, rendered.depth -| 1) catch break;
        }
        self.clampSelection();
        self.ensureSelectionVisible();
        self.syncTreeSelection();
    }

    fn treeElement(self: *SearchView, node: Row) !*SearchTreeElement {
        if (self.tree_elements.get(node)) |element| return element;
        const element = try self.allocator.create(SearchTreeElement);
        errdefer self.allocator.destroy(element);
        element.* = .{ .node = node };
        try self.tree_elements.put(node, element);
        return element;
    }

    fn visitCollapseNode(context: *anyopaque, node: Row) void {
        const self: *SearchView = @ptrCast(@alignCast(context));
        _ = self.applyDefaultCollapse(node);
    }

    /// Applies `search.collapseResults` the first time a node is seen. Later
    /// rebuilds preserve the user's explicit collapse state.
    fn applyDefaultCollapse(self: *SearchView, node: Row) bool {
        const id = rowId(node);
        if (self.collapse_seen.contains(id)) return self.collapsed.contains(id);
        self.collapse_seen.put(id);
        const collapse = switch (node) {
            .match, .heading => false,
            .folder => |folder| blk: {
                // Upstream always expands a folder whose only child is another
                // folder so the compressible tree can render the path.
                if (folder.files.items.len == 0 and folder.folders.items.len == 1) break :blk false;
                break :blk self.collapseAccordingToConfig(folder.recursiveMatchCount());
            },
            .file => |file| self.collapseAccordingToConfig(file.count()),
        };
        if (collapse) self.collapsed.put(id);
        return collapse;
    }

    fn collapseAccordingToConfig(self: *const SearchView, count: usize) bool {
        const value = self.configuration.getValue("search.collapseResults", .{}) orelse
            return false;
        const setting = switch (value.*) {
            .string => |text| text,
            else => "alwaysExpand",
        };
        if (std.mem.eql(u8, setting, "alwaysCollapse")) return true;
        if (std.mem.eql(u8, setting, "auto")) return count > 10;
        return false;
    }

    fn clampSelection(self: *SearchView) void {
        if (self.rows.items.len == 0) {
            self.selected = 0;
            self.scroll = 0;
        } else if (self.selected >= self.rows.items.len) {
            self.selected = self.rows.items.len - 1;
        }
    }

    fn selectRow(self: *SearchView, index: usize) void {
        if (index >= self.rows.items.len) return;
        self.selected = index;
        self.syncTreeSelection();
        self.ensureSelectionVisible();
        self.highlightSelected();
    }

    fn syncTreeSelection(self: *SearchView) void {
        const list = &self.tree.tree.view.widget;
        list.selectOnly(if (self.rows.items.len == 0)
            null
        else
            @min(self.selected, self.rows.items.len - 1));
    }

    fn syncTreeViewState(self: *SearchView) void {
        self.tree.setFocus(self.results_focused);
        self.syncTreeSelection();
        const list_view = &self.tree.tree.view.widget.view;
        list_view.hovered = self.hovered_row;
        list_view.mouse_inside = self.results_hovered;
    }

    fn detachTreeDom(self: *SearchView) void {
        const list_view = &self.tree.tree.view.widget.view;
        if (list_view.dom_host) |*host| {
            host.destroy();
            host.deinit();
            list_view.dom_host = null;
        }
    }

    fn maxScroll(self: *const SearchView) usize {
        return self.rows.items.len -| self.visible_rows;
    }

    fn clampScroll(self: *SearchView) void {
        self.scroll = @min(self.scroll, self.maxScroll());
    }

    fn ensureSelectionVisible(self: *SearchView) void {
        if (self.visible_rows == 0) return;
        if (self.selected < self.scroll) {
            self.scroll = self.selected;
        } else if (self.selected >= self.scroll + self.visible_rows) {
            self.scroll = self.selected - self.visible_rows + 1;
        }
        self.clampScroll();
    }

    fn highlightSelected(self: *SearchView) void {
        const row = self.selectedRow() orelse {
            self.clearHighlight();
            return;
        };
        switch (row) {
            .match => |match| self.host.highlight_range(self.host.context, match.parent_file.path, match.range()),
            else => self.clearHighlight(),
        }
    }

    fn activateSelected(self: *SearchView, preserve_focus: bool) void {
        const row = self.selectedRow() orelse return;
        switch (row) {
            .heading => self.toggleRow(row),
            .folder => self.toggleRow(row),
            .file => self.toggleRow(row),
            .match => {
                self.controller.openElement(row, preserve_focus) catch {};
                if (!preserve_focus) self.panel_focused = false;
            },
        }
    }

    fn moveSelection(self: *SearchView, delta: isize) void {
        if (self.rows.items.len == 0) return;
        const count: isize = @intCast(self.rows.items.len);
        const next = @mod(@as(isize, @intCast(self.selected)) + delta, count);
        self.selectRow(@intCast(next));
    }

    fn moveToNextMatch(self: *SearchView, direction: isize) void {
        if (self.rows.items.len == 0) return;
        var index = self.selected;
        var guard: usize = 0;
        while (guard < self.rows.items.len) : (guard += 1) {
            if (direction > 0) {
                index = (index + 1) % self.rows.items.len;
            } else {
                index = (index + self.rows.items.len - 1) % self.rows.items.len;
            }
            switch (self.rows.items[index]) {
                .match => {
                    self.selectRow(index);
                    return;
                },
                else => {},
            }
        }
    }

    fn dismissSelected(self: *SearchView) void {
        const row = self.selectedRow() orelse return;
        remove_replace.removeElement(
            self.allocator,
            viewerInterface(self),
            self.model.result,
            row,
        ) catch {};
        self.rebuildRows();
    }

    fn replaceSelected(self: *SearchView) void {
        if (!self.model.isReplaceActive()) return;
        const row = self.selectedRow() orelse return;
        self.controller.replaceElement(row) catch {
            self.controller.reportReplaceError();
            self.rebuildRows();
            return;
        };

        self.rebuildRows();
    }

    pub fn clearReplaceConfirmation(self: *SearchView) void {
        const request = self.replace_confirmation orelse return;
        self.allocator.free(request.confirmation);
        self.allocator.free(request.after);
        self.replace_confirmation = null;
    }

    pub fn confirmReplaceAll(self: *SearchView) void {
        const request = self.replace_confirmation orelse return;
        const current = request.occurrences == self.model.result.count() and request.file_count == self.model.result.fileCount();
        self.clearReplaceConfirmation();
        if (!current) {
            self.commandReplaceAll();
            return;
        }
        self.controller.executeReplaceAll() catch self.controller.reportReplaceError();
        self.rebuildRows();
    }

    pub fn handleKey(self: *SearchView, event: *const ui.KeyEvent) Action {
        if (event.mods.ctrl or event.mods.alt) {
            self.ensureKeybindings() catch {};
            if (self.keybindings) |service| {
                self.pending_action = null;
                if (service.dispatch(event.*)) {
                    if (self.pending_action) |action| return action;
                    return .handled;
                }
            }
        }

        if (event.key == .escape) {
            if (self.widget.replace_visible and self.focus_field == .replace and self.widget.focus_control == null) {
                self.setReplaceVisible(!self.widget.replace_visible);
                self.focus_field = .search;
                self.setControllerFocusFromField();
                return .handled;
            }
            if (self.controller.stateValue() != .idle) {
                _ = self.controller.cancelSearch();
                self.rebuildRows();
                return .handled;
            }
            self.panel_focused = false;
            self.controller.setPanelFocused(false);
            self.clearHighlight();
            return .focus_editor;
        }

        if (event.key == .tab or event.key == .backtab) {
            self.setResultsFocused(false);
            _ = self.widget.cycleFocus(event.key == .backtab);
            self.focus_field = self.widget.focus_field;
            self.setControllerFocusFromField();
            return .handled;
        }

        if (event.mods.ctrl and !event.mods.alt and (event.key == .down or event.key == .up)) {
            if (event.key == .down) {
                self.controller.focusNextInputBox();
            } else {
                self.controller.focusPreviousInputBox();
            }
            self.syncFieldFromController();
            return .handled;
        }

        if (event.mods.ctrl and !event.mods.alt) {
            if (event.key == .char) {
                const ch = event.key.char;
                if (ch == 'r' or ch == 'R') {
                    self.setReplaceVisible(!self.widget.replace_visible);
                    self.focus_field = if (self.widget.replace_visible) .replace else .search;
                    self.widget.focusField(self.focus_field);
                    self.setControllerFocusFromField();
                    return .handled;
                }
            }
        }
        if (event.mods.alt and !event.mods.ctrl and event.key == .char) {
            switch (event.key.char) {
                'c', 'C' => {
                    self.toggleOption(.match_case);
                    return .handled;
                },
                'w', 'W' => {
                    self.toggleOption(.whole_word);
                    return .handled;
                },
                'r', 'R' => {
                    self.toggleOption(.regex);
                    return .handled;
                },
                'p', 'P' => {
                    self.toggleOption(.preserve_case);
                    return .handled;
                },
                else => {},
            }
        }

        if (event.mods.alt and event.key == .enter and !event.mods.ctrl) {
            if (self.results_focused and self.model.isReplaceActive()) {
                self.replaceSelected();
            } else {
                self.openInEditor() catch self.controller.reportOpenInEditorError();
            }
            return .handled;
        }
        if (event.mods.alt and event.mods.ctrl and event.key == .enter) {
            self.commandReplaceAll();
            return .handled;
        }

        if (self.results_focused) {
            switch (event.key) {
                .up => {
                    if (event.mods.alt) self.moveToNextMatch(-1) else self.moveSelection(-1);
                    return .handled;
                },
                .down => {
                    if (event.mods.alt) self.moveToNextMatch(1) else self.moveSelection(1);
                    return .handled;
                },
                .left => {
                    const row = self.selectedRow() orelse return .handled;
                    // list.collapse moves to the parent when the row cannot collapse.
                    if (row != .match and self.rowExpanded(row)) {
                        self.toggleRow(row);
                    } else if (self.parentIndex(self.selected)) |parent| {
                        self.selectRow(parent);
                    }
                    return .handled;
                },
                .right => {
                    const row = self.selectedRow() orelse return .handled;
                    switch (row) {
                        .folder, .file, .heading => self.toggleRow(row),
                        .match => {},
                    }
                    return .handled;
                },
                .enter => {
                    self.activateSelected(event.selectionPreserveFocus() orelse false);
                    return .handled;
                },
                .delete => {
                    self.dismissSelected();
                    return .handled;
                },
                .page_up => {
                    self.moveSelection(-10);
                    return .handled;
                },
                .page_down => {
                    self.moveSelection(10);
                    return .handled;
                },
                .home => {
                    self.selectRow(0);
                    return .handled;
                },
                .end => {
                    if (self.rows.items.len > 0) self.selectRow(self.rows.items.len - 1);
                    return .handled;
                },
                // Let the workbench resolve list bindings for keys the tree doesn't own.
                else => return .unhandled,
            }
        }

        var local_event = event.*;
        if (self.widget.handleKey(&local_event)) {
            self.focus_field = self.widget.focus_field;
            return .handled;
        }
        switch (event.key) {
            .down, .up => {
                self.setResultsFocused(true);
                self.moveSelection(if (event.key == .down) 1 else -1);
                return .handled;
            },
            .enter => {
                if (self.focus_field == .search or self.focus_field == .includes or self.focus_field == .excludes) {
                    self.startSearch() catch {};
                    return .handled;
                }
            },
            else => {},
        }
        return .unhandled;
    }

    pub fn handleMouse(self: *SearchView, event: *const ui.MouseEvent) bool {
        const rect = self.last_rect;
        const x0 = rect.x.snap();
        const y0 = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (event.x < x0 or event.x >= x0 + width or event.y < y0 or event.y >= y0 + height) return false;
        const local_x = event.x - x0;
        const local_y = event.y - y0;
        if (self.replace_confirmation != null) return true;
        if (local_y < self.header_rows) return true;

        const input_top = self.header_rows;
        const input_bottom = input_top + self.widget.layout.height;
        self.open_in_editor_hovered = pointInRect(self.open_in_editor_rect, event.x, event.y);
        self.results_hovered = local_y >= self.results_y;
        if (local_y < input_bottom) {
            self.hovered_row = null;
            const activating = (event.kind == .down or event.kind == .click) and event.button != .right and event.button != .middle;
            var local = event.*;
            local.x = local_x;
            local.y = local_y - input_top;
            if (self.widget.handleMouse(local.x, local.y, &local) and activating) {
                self.panel_focused = true;
                self.setResultsFocused(false);
                self.widget.setFocused(true);
                self.focus_field = self.widget.focus_field;
                self.setControllerFocusFromField();
            }
            return true;
        }

        self.widget.clearHover();
        const results_top = self.results_y;
        if (local_y < results_top) {
            self.hovered_row = null;
            if (self.open_in_editor_hovered and (event.kind == .down or event.kind == .click) and event.button == .left) {
                self.openInEditor() catch self.controller.reportOpenInEditorError();
            }
            return true;
        }
        const has_scrollbar = width > 1 and self.rows.items.len > self.visible_rows and self.visible_rows > 0;
        if (has_scrollbar and local_x == width - 1) {
            const track_y = local_y - results_top;
            const max_scroll = self.maxScroll();
            const thumb_height = @min(
                self.visible_rows,
                @max(@as(usize, 1), (self.visible_rows * self.visible_rows) / self.rows.items.len),
            );
            if (self.visible_rows > thumb_height) {
                const thumb_top = if (max_scroll == 0)
                    0
                else
                    (self.scroll * (self.visible_rows - thumb_height)) / max_scroll;
                if (self.tree.tree.view.widget.view.scroll_by_page and
                    (event.kind == .down or event.kind == .click) and
                    event.button == .left and
                    track_y < self.visible_rows and
                    (track_y < thumb_top or track_y >= thumb_top + thumb_height))
                {
                    if (track_y < thumb_top) {
                        self.scroll -|= self.visible_rows;
                    } else {
                        self.scroll = @min(max_scroll, self.scroll + self.visible_rows);
                    }
                    self.scrollbar_drag = false;
                    self.list_focus.notifyScrollChanged();
                    return true;
                }
            }
            switch (event.kind) {
                .down, .click => self.scrollbar_drag = true,
                .up => {
                    self.scrollbar_drag = false;
                    return true;
                },
                .move => if (!self.scrollbar_drag) return true,
                else => {},
            }
            if (track_y < self.visible_rows) {
                if (self.visible_rows > thumb_height) {
                    self.scroll = @min(
                        max_scroll,
                        (track_y * max_scroll) / (self.visible_rows - thumb_height),
                    );
                    self.list_focus.notifyScrollChanged();
                }
            }
            return true;
        }
        if (event.kind == .down or event.kind == .click) self.scrollbar_drag = false;
        if (event.kind == .wheel) {
            if (event.delta_y > 0) {
                self.scroll = @min(self.maxScroll(), self.scroll + 3);
            } else if (event.delta_y < 0) {
                self.scroll -|= 3;
            }
            self.list_focus.notifyScrollChanged();
            return true;
        }
        const row = if (event.target != null) dom_list.getRowIndexFromEventTarget(event) orelse self.rows.items.len else local_y - results_top + self.scroll;
        if (row >= self.rows.items.len) {
            self.hovered_row = null;
            return true;
        }
        if (event.kind == .up or event.button == .right or event.button == .middle) return true;
        const action = if (self.showRowActions(row)) self.rowAction(row, local_x, width) else null;
        self.hovered_row = row;
        if (event.kind == .move) return true;
        self.focusResults();
        self.selectRow(row);
        if (event.kind == .click or event.kind == .down) {
            if (action) |value| {
                switch (value) {
                    .replace => self.replaceSelected(),
                    .remove => self.dismissSelected(),
                }
                return true;
            }
            switch (self.rows.items[row]) {
                .folder, .file, .heading => self.toggleRow(self.rows.items[row]),
                .match => self.activateSelected(false),
            }
        }
        return true;
    }

    pub fn clearHover(self: *SearchView) void {
        self.hovered_row = null;
        self.results_hovered = false;
        self.open_in_editor_hovered = false;
        self.widget.clearHover();
    }

    pub fn pointerAt(self: *SearchView, x: usize, y: usize) ui.Pointer {
        if (pointInRect(self.open_in_editor_rect, x, y)) return .pointer;
        const local_x = x -| self.last_rect.x.snap();
        const local_y = y -| self.last_rect.y.snap();
        const input_end = self.header_rows + self.widget.layout.height;
        if (local_y >= self.header_rows and local_y < input_end) {
            return self.widget.pointerAt(local_x, local_y - self.header_rows);
        }
        if (self.hovered_row) |row| {
            if (self.rowAction(row, local_x, self.last_rect.w.snap()) != null) return .pointer;
        }
        return .default;
    }

    fn iconText(self: *const SearchView, value: icon_presentation.Icon) []const u8 {
        return if (self.theme) |palette| palette.icon(value) else value.fallback;
    }

    pub fn setThemeColors(self: *SearchView, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.render_generation +%= 1;
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *SearchView = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        const action = self.handleKey(event);
        // Let Escape bubble to the enclosing part after clearing search
        // focus. Cancellation and closing the replace input stay local.
        if (action != .handled) return;
        event.preventDefault();
        event.stopPropagation();
    }

    fn onMouseLeave(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.target != event.current_target) return;
        const self: *SearchView = @ptrCast(@alignCast(ctx.?));
        self.clearHover();
    }

    fn onMouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SearchView = @ptrCast(@alignCast(ctx.?));
        const handled = self.handleMouse(event);
        if (event.kind == .move) {
            if (event.current_target.?.ownerDocument().defaultView()) |window| window.pointer = self.pointerAt(event.x, event.y);
        }
        if (handled) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn bindContext(self: *SearchView, service: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService, container: *ui.Node) !void {
        if (self.scope) |scope| return scope.attachTarget(container);
        const scope = try service.createScoped(container);
        scope.setValue(@import("../common/constants.zig").SearchContext.search_view_focused, .{ .boolean = true });
        self.scope = scope;
    }

    pub fn mount(self: *SearchView, parent: *ui.Node, rect: ui.Rect, show_header: bool) !void {
        self.header_rows = @intFromBool(show_header);
        const listener = ui.Listener{ .context = self, .key_down = onKeyDown, .mouse_down = onMouse, .mouse_move = onMouse, .mouse_leave = onMouseLeave, .mouse_up = onMouse, .click = onMouse, .wheel = onMouse };
        try self.body.mountWithListener(parent, listener);
        const create = self.widget.element == null;
        if (parent.ownerDocument().defaultView()) |window| try window.ensureLayout();
        const origin = parent.boundingRect();
        try self.widget.render(parent, rect.x.snap() -| origin.x.snap(), rect.y.snap() + self.header_rows -| origin.y.snap(), rect.w.snap(), rect.h.snap() -| self.header_rows);
        if (create) {
            var form_listener = listener;
            form_listener.capture = true;
            try self.widget.element.?.addEventListener(form_listener);
        }
    }

    pub fn render(self: *SearchView, parent: *ui.Node, rect: ui.Rect, options: RenderOptions) !void {
        self.last_rect = rect;
        self.open_in_editor_rect = .{};
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        var background = base_background;
        var foreground = base_foreground;
        var dim = base_dim;
        var header_background = base_header_background;
        var selected_background = base_selected_background;
        if (self.theme) |palette| {
            background = palette.colorOr("sideBar.background", base_background);
            foreground = palette.colorOr("sideBar.foreground", base_foreground);
            dim = palette.colorOr("descriptionForeground", base_dim);
            header_background = palette.colorOr("sideBarSectionHeader.background", base_header_background);
            selected_background = palette.colorOr("list.activeSelectionBackground", base_selected_background);
        }

        self.widget.setFocused(self.panel_focused and !self.results_focused);
        self.widget.cell_borders = options.cell_borders;
        self.widget.colors = resolveWidgetColors(self.theme, background, foreground);
        self.widget.colors.icons = if (self.theme) |palette| palette.icons else null;
        try self.mount(parent, rect, options.show_header);

        const root = try self.body.layout(x, y, width, height, background);
        const doc = root.ownerDocument();
        _ = try doc.registerSheet(css.sheet);

        if (self.header_rows > 0) {
            const header = try self.ensureChromeNode(&self.header_element, doc, root);
            try header.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = 1 },
                .display = .block,
                .background = header_background,
            });
            header.clearChildren();
            _ = try appendCellText(doc, header, 1, 0, width -| 1, if (self.panel_focused) " SEARCH " else " Search ", .{ .fg = foreground });
        } else if (self.header_element) |header| {
            header.clearChildren();
            try header.setStyle(.{ .display = .none });
        }

        var status_buffer: [240]u8 = undefined;
        var status = self.controller.messageText(&status_buffer);
        if (status.len == 0) {
            if (self.controller.isSearchPending()) {
                status = "Searching...";
            } else if (self.model.result.count() == 0 and self.workspace.getWorkspace().folders.items.len == 0) {
                status = "No workspace folder";
            }
        }
        var is_error = false;
        for (self.controller.messages.items) |message| {
            switch (message.kind) {
                .err => is_error = true,
                else => {},
            }
        }
        const status_paint = DomTextStyle{
            .fg = if (is_error) ui.Color{ .r = 240, .g = 120, .b = 120 } else dim,
        };
        const status_y = self.header_rows + self.widget.layout.height;
        var top = status_y + 1;
        const message_width = width -| 2;
        if (status_y < height) {
            const status_node = try self.ensureChromeNode(&self.status_element, doc, root);
            try status_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(status_y) },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(@min(@as(usize, 2), height - status_y)) },
                .display = .block,
                .overflow = .hidden,
            });
            status_node.clearChildren();
            _ = try appendEllipsisText(
                doc,
                status_node,
                1,
                0,
                message_width,
                &.{.{ .text = status, .paint = status_paint }},
                status_paint,
            );
            if (self.matchCount() > 0 and !is_error and message_width > 0) {
                const link = "Open in editor";
                const status_width = textWidth(status);
                const inline_link = status_width + " - ".len + link.len <= message_width;
                const link_y = status_y + @intFromBool(!inline_link);
                if (link_y < height) {
                    const local_link_y = link_y - status_y;
                    var link_x: usize = 1;
                    if (inline_link) {
                        link_x += status_width;
                        link_x += try appendCellText(doc, status_node, link_x, local_link_y, " - ".len, " - ", status_paint);
                    }
                    const link_paint = DomTextStyle{
                        .fg = self.color(if (self.open_in_editor_hovered) "textLink.activeForeground" else "textLink.foreground", .{ .r = 83, .g = 168, .b = 215 }),
                        .underline = self.open_in_editor_hovered,
                    };
                    const link_width = @min(link.len, width -| 1 -| link_x);
                    _ = try appendEllipsisText(
                        doc,
                        status_node,
                        link_x,
                        local_link_y,
                        link_width,
                        &.{.{ .text = link, .paint = link_paint }},
                        link_paint,
                    );
                    self.open_in_editor_rect = ui.Rect.fromFloats(@floatFromInt(x + link_x), @floatFromInt(y + link_y), @floatFromInt(link_width), 1);
                    top = link_y + 1;
                }
            }
        } else if (self.status_element) |node| {
            node.clearChildren();
            try node.setStyle(.{ .display = .none });
        }
        self.results_y = top;
        const rows = height -| top;
        self.visible_rows = rows;
        self.clampScroll();

        const guides = self.tree.tree.view.options.render_indent_guides;
        const show_inactive = guides == .always or (guides == .on_hover and self.results_hovered);
        const active_guide = if (guides != .none and self.results_focused) self.activeGuide() else null;
        self.render_background = background;
        self.render_foreground = foreground;
        self.render_selected_background = selected_background;
        self.render_hover_background = self.color("list.hoverBackground", base_hover_background);
        self.render_show_inactive_guides = show_inactive;
        self.render_active_guide = active_guide;
        self.render_native_center = options.cell_borders and options.border_capabilities.has(.center);
        self.render_row_width = width - @intFromBool(width > 1 and self.rows.items.len > rows);

        if (rows > 0) {
            const results_rect = ui.Rect.fromFloats(
                @floatFromInt(x),
                @floatFromInt(y + top),
                @floatFromInt(width),
                @floatFromInt(rows),
            );
            const tree_view = self.tree.tree.view;
            tree_view.widget.prepareRender(results_rect);
            self.syncTreeViewState();
            tree_view.widget.view.setScrollTop(@floatFromInt(self.scroll));
            try self.tree.renderDom(doc, root, results_rect, background);
            self.scroll = @intFromFloat(@max(0, @round(tree_view.widget.view.scroll_top)));
        } else {
            self.detachTreeDom();
        }

        if (parent.ownerDocument().defaultView()) |window| try window.ensureLayout();
    }

    fn ensureChromeNode(
        self: *SearchView,
        slot: *?*ui.Node,
        doc: *ui.Document,
        root: *ui.Node,
    ) !*ui.Node {
        _ = self;
        if (slot.*) |node| {
            if (node.parent != root) _ = try root.appendChild(node);
            return node;
        }
        const node = try doc.createElement(.div);
        _ = try root.appendChild(node);
        slot.* = node;
        return node;
    }

    const ActiveGuide = struct { depth: usize, first: usize, end: usize };

    fn parentIndex(self: *const SearchView, index: usize) ?usize {
        const depth = self.depths.items[index];
        if (depth == 0) return null;
        var parent = index;
        while (parent > 0) {
            parent -= 1;
            if (self.depths.items[parent] < depth) return parent;
        }
        return null;
    }

    fn indentCells(self: *const SearchView, depth: usize) usize {
        return depth * self.tree.tree.view.options.indent;
    }

    fn activeGuide(self: *const SearchView) ?ActiveGuide {
        const row = self.selectedRow() orelse return null;
        var parent = self.selected;
        if (row == .match or !self.rowExpanded(row) or
            parent + 1 >= self.depths.items.len or self.depths.items[parent + 1] <= self.depths.items[parent])
        {
            parent = self.parentIndex(parent) orelse return null;
        }

        const depth = self.depths.items[parent];
        var end = parent + 1;
        while (end < self.depths.items.len and self.depths.items[end] > depth) : (end += 1) {}
        return .{ .depth = depth, .first = parent + 1, .end = end };
    }

    fn appendIndentGuidesDom(
        self: *const SearchView,
        doc: *ui.Document,
        row_node: *ui.Node,
        index: usize,
        width: usize,
        show_inactive: bool,
        active: ?ActiveGuide,
        native_center: bool,
    ) !void {
        for (0..self.depths.items[index]) |level| {
            const col = self.indentCells(level);
            if (col >= width) break;
            const is_active = if (active) |guide|
                guide.depth == level and index >= guide.first and index < guide.end
            else
                false;
            if (!show_inactive and !is_active) continue;
            const stroke = if (is_active)
                self.color("tree.indentGuidesStroke", .{ .r = 88, .g = 88, .b = 88 })
            else
                self.color("tree.inactiveIndentGuidesStroke", .{ .r = 57, .g = 57, .b = 57 });
            if (native_center) {
                const line = try row_node.appendChild(try doc.createElement(.div));
                try line.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(col) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = 1 },
                    .height = .{ .cells = 1 },
                });
                try line.setDecoration(.{ .stroke = .{ .mask = ui.cell_border.Segment.vertical, .color = stroke } });
            } else _ = try appendCellText(doc, row_node, col, 0, 1, "│", .{ .fg = stroke });
        }
    }

    const RowAction = enum { replace, remove };

    fn showRowActions(self: *const SearchView, index: usize) bool {
        return index == self.hovered_row or (self.results_focused and index == self.selected);
    }

    fn rowAction(self: *const SearchView, index: usize, x: usize, width: usize) ?RowAction {
        if (index >= self.rows.items.len or self.rows.items[index] == .heading) return null;
        const row_width = width -| @intFromBool(width > 1 and self.rows.items.len > self.visible_rows);
        const end = row_width -| css.action_bar_padding_right;
        const remove_x = end -| css.action_bar_item_spacing;
        if (x >= remove_x and x < end and end > 0) return .remove;
        const replace_x = remove_x -| css.action_bar_item_spacing;
        if (self.model.isReplaceActive() and x >= replace_x and x < remove_x) return .replace;
        return null;
    }

    fn color(self: *const SearchView, id: []const u8, fallback: ui.Color) ui.Color {
        return if (self.theme) |theme| theme.colorOr(id, fallback) else fallback;
    }

    fn renderRowDom(
        self: *SearchView,
        doc: *ui.Document,
        row_node: *ui.Node,
        index: usize,
        width: usize,
        fg: ui.Color,
        show_inactive: bool,
        active: ?ActiveGuide,
        native_center: bool,
        label_override: ?[]const u8,
    ) !void {
        const row = self.rows.items[index];
        const depth = self.depths.items[index];
        const base = DomTextStyle{ .fg = fg };
        const dim = DomTextStyle{ .fg = self.color("descriptionForeground", base_dim) };
        const data = results_view.rowData(row, .{
            .mode = self.controller.viewMode(),
            .show_line_numbers = self.controller.showLineNumbers(),
        });
        const label = label_override orelse data.label;
        const actions = self.showRowActions(index) and row != .heading;
        const end: usize = if (actions) blk: {
            const right = width -| css.action_bar_padding_right;
            const remove = right -| css.action_bar_item_spacing;
            if (right > 0) _ = try appendCellText(doc, row_node, remove, 0, right - remove, self.iconText(icon_presentation.codicon(codicons.Codicon.close, "×")), base);
            const replace = remove -| css.action_bar_item_spacing;
            if (self.model.isReplaceActive()) {
                const replace_text = if (row == .match)
                    self.iconText(icon_presentation.codicon(codicons.Codicon.replace, "→"))
                else
                    self.iconText(icon_presentation.codicon(codicons.Codicon.replaceAll, "⇄"));
                _ = try appendCellText(doc, row_node, replace, 0, remove - replace, replace_text, base);
                break :blk replace;
            }
            break :blk remove;
        } else width -| css.count_badge_margin_right;

        switch (row) {
            .heading => _ = try appendCellText(doc, row_node, 1, 0, end -| 1, label, .{ .fg = fg, .bold = true }),
            .folder, .file => {
                const expanded = self.rowExpanded(row);
                const indent = self.indentCells(depth);
                var col = indent;
                if (data.collapsible) {
                    _ = try appendCellText(doc, row_node, col, 0, end -| col, theme_colors_mod.treeTwistie(self.theme, expanded), base);
                }
                col += 2;
                const icon = switch (row) {
                    .folder => |folder| self.file_icons.forFolder(std.fs.path.basename(folder.path), expanded),
                    .file => |file| self.file_icons.forFile(file.name, null),
                    else => unreachable,
                };
                if (icon) |resolved| {
                    var icon_buf: [4]u8 = undefined;
                    const icon_len = std.unicode.utf8Encode(resolved.glyph, &icon_buf) catch 0;
                    if (col < end and icon_len > 0) {
                        _ = try appendCellText(doc, row_node, col, 0, 1, icon_buf[0..icon_len], .{ .fg = resolved.color });
                    }
                    col += 2;
                }

                var count_buf: [32]u8 = undefined;
                const count = std.fmt.bufPrint(&count_buf, " {d} ", .{data.count}) catch "";
                var label_end = end;
                if (!actions and end -| col > count.len) {
                    label_end = end - count.len - 1;
                    _ = try appendCellText(doc, row_node, end - count.len, 0, count.len, count, .{
                        .fg = self.color("badge.foreground", fg),
                        .bg = self.color("badge.background", base_badge_background),
                    });
                }
                const label_runs = [_]DomTextRun{
                    .{ .text = label, .paint = base },
                    .{ .text = if (data.description.len > 0) " " else "", .paint = base },
                    .{ .text = data.description, .paint = dim },
                };
                _ = try appendEllipsisText(doc, row_node, col, 0, label_end -| col, &label_runs, base);
            },
            .match => |match| {
                var replacement: ?[]u8 = null;
                defer if (replacement) |value| self.allocator.free(value);
                if (self.model.isReplaceActive() and self.model.replaceString().len > 0) {
                    if (self.model.replacePattern()) |pattern| {
                        replacement = match.replaceString(self.allocator, pattern, self.model.preserve_case) catch null;
                    }
                }
                const removed = replacement != null;
                const match_paint = DomTextStyle{
                    .fg = fg,
                    .bg = if (removed)
                        self.color("diffEditor.removedTextBackground", base_removed_background)
                    else
                        self.color("editor.findMatchHighlightBackground", base_match_background),
                    .strikethrough = removed,
                };
                const replace_paint = DomTextStyle{
                    .fg = fg,
                    .bg = self.color("diffEditor.insertedTextBackground", base_replace_background),
                };

                const content = try doc.createElement(.div);
                try content.addClass(css.Class.line_match_text);
                try content.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(width) },
                    .height = .{ .cells = 1 },
                    .overflow = .hidden,
                });
                _ = try row_node.appendChild(content);

                var col = self.indentCells(depth) + 1;
                var line_buffer: [48]u8 = undefined;
                const line = data.lineLabel(&line_buffer);
                if (line.len > 0) col += (try appendCellText(doc, content, col, 0, end -| col, line, dim)) + 1;
                const room = end -| col;
                const prefix_room = room -| @min(textWidth(data.inside) + @intFromBool(data.after.len != 0), room);
                const before_width = textWidth(data.before);
                const leading = (data.before_truncated or before_width > prefix_room) and prefix_room > 0;
                const before = trimLeftToFit(data.before, prefix_room -| @intFromBool(leading));
                const runs = [_]DomTextRun{
                    .{ .text = if (leading) "…" else "", .paint = base },
                    .{ .text = before, .paint = base },
                    .{ .text = data.inside, .paint = match_paint },
                    .{ .text = replacement orelse "", .paint = replace_paint },
                    .{ .text = data.after, .paint = base },
                };
                _ = try appendEllipsisText(doc, content, col, 0, room, &runs, base);
            },
        }

        try self.appendIndentGuidesDom(doc, row_node, index, width, show_inactive, active, native_center);
    }

    pub fn openInEditor(self: *SearchView) !void {
        const query = self.model.query orelse return;
        if (self.matchCount() == 0) return;
        const snapshot = try search_editor.serializeSearchResultForEditor(self.allocator, self.model.result, self.controller.sortOrder(), self.model.current_limit_hit);
        defer snapshot.deinit(self.allocator);
        try self.host.open_results(self.host.context, .{
            .query = query.pattern,
            .includes = self.widget.value(.includes),
            .excludes = self.widget.value(.excludes),
            .match_case = self.widget.match_case,
            .whole_word = self.widget.whole_word,
            .regex = self.widget.regex,
            .use_excludes = self.widget.use_excludes,
            .show_details = self.widget.details_visible,
        }, snapshot);
    }

    pub fn commandToggle(self: *SearchView, option: Option) void {
        self.toggleOption(option);
    }

    pub fn commandFocusNext(self: *SearchView) void {
        self.setResultsFocused(true);
        self.moveToNextMatch(1);
    }

    pub fn commandFocusPrevious(self: *SearchView) void {
        self.setResultsFocused(true);
        self.moveToNextMatch(-1);
    }

    pub fn commandRemove(self: *SearchView) void {
        self.dismissSelected();
    }

    pub fn commandReplace(self: *SearchView) void {
        self.replaceSelected();
    }

    pub fn commandReplaceAll(self: *SearchView) void {
        if (!self.model.isReplaceActive() or self.replace_confirmation != null) return;
        const request = (self.controller.requestReplaceAll() catch null) orelse return;
        self.replace_confirmation = request;
        self.host.confirm_replace_all(self.host.context, request.confirmation) catch self.clearReplaceConfirmation();
    }

    pub fn commandRefresh(self: *SearchView) !void {
        try top_bar.refreshSearch(self.controller);
    }

    pub fn commandViewAsTree(self: *SearchView, tree_view: bool) void {
        self.controller.setTreeView(tree_view);
    }

    pub fn hasExpandedResults(self: *SearchView) bool {
        for (self.rows.items) |row| {
            if (row != .match and self.rowExpanded(row)) return true;
        }
        return false;
    }

    pub fn commandSetExpanded(self: *SearchView, expanded: bool) void {
        if (expanded) top_bar.expandAll(viewerInterface(self)) else top_bar.collapseAll(viewerInterface(self));
    }

    pub fn commandClear(self: *SearchView) void {
        defer self.updateTitleActions();
        self.clearReplaceConfirmation();
        self.controller.clearResults(true);
        self.updateReplaceAllActionState();
        self.rows.clearRetainingCapacity();
        self.depths.clearRetainingCapacity();
        self.selected = 0;
        self.scroll = 0;
        self.clearHighlight();
    }

    pub fn commandToggleDetails(self: *SearchView) void {
        self.controller.toggleQueryDetails(null);
        self.widget.focusField(if (self.widget.details_visible) .includes else .search);
        self.focus_field = self.widget.focus_field;
        self.widget.input(self.focus_field).selectAll();
        self.setResultsFocused(false);
        self.panel_focused = true;
        self.setControllerFocusFromField();
    }
};

pub fn resolveWidgetColors(palette: ?*const theme_colors_mod.ThemeColors, background: ui.Color, foreground: ui.Color) widget_mod.Colors {
    var colors: widget_mod.Colors = .{ .background = background, .foreground = foreground };
    if (palette) |theme| {
        colors.input_background = theme.colorOr("input.background", colors.input_background);
        colors.input_foreground = theme.colorOr("input.foreground", foreground);
        colors.placeholder = theme.colorOr("input.placeholderForeground", colors.placeholder);
        colors.border = theme.colorOr("input.border", colors.border);
        colors.focus_border = theme.colorOr("focusBorder", colors.focus_border);
        colors.hover = theme.colorOr("toolbar.hoverBackground", colors.hover);
        colors.option_hover = theme.colorOr("inputOption.hoverBackground", colors.option_hover);
        colors.option_active = theme.colorOr("inputOption.activeBackground", colors.option_active);
        colors.option_foreground = theme.colorOr("inputOption.activeForeground", foreground);
        colors.disabled = theme.colorOr("disabledForeground", colors.disabled);
    }
    return colors;
}

fn controllerField(field: Field) ControllerField {
    return switch (field) {
        .search => .search,
        .replace => .replace,
        .includes => .includes,
        .excludes => .excludes,
    };
}

fn tuiField(field: ControllerField) Field {
    return switch (field) {
        .search => .search,
        .replace => .replace,
        .includes => .includes,
        .excludes => .excludes,
    };
}

fn controllerOption(option: Option) ControllerOption {
    return switch (option) {
        .match_case => .match_case,
        .whole_word => .whole_word,
        .regex => .regex,
        .preserve_case => .preserve_case,
    };
}

fn widgetValue(context: *anyopaque, field: ControllerField) []const u8 {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.widget.value(tuiField(field));
}

fn widgetSetValue(context: *anyopaque, field: ControllerField, value: []const u8) anyerror!void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    try self.widget.setValue(tuiField(field), value);
}

fn widgetClear(context: *anyopaque, field: ControllerField) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.widget.setValue(tuiField(field), "") catch {};
}

fn widgetOption(context: *anyopaque, option: ControllerOption) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return switch (option) {
        .match_case => self.widget.match_case,
        .whole_word => self.widget.whole_word,
        .regex => self.widget.regex,
        .preserve_case => self.widget.preserve_case,
    };
}

fn widgetSetOption(context: *anyopaque, option: ControllerOption, value: bool) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    switch (option) {
        .match_case => self.widget.match_case = value,
        .whole_word => self.widget.whole_word = value,
        .regex => self.widget.regex = value,
        .preserve_case => self.widget.preserve_case = value,
    }
}

fn widgetReplaceVisible(context: *anyopaque) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.widget.replace_visible;
}

fn widgetSetReplaceVisible(context: *anyopaque, visible: bool) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.setReplaceVisible(visible);
}

fn widgetDetailsVisible(context: *anyopaque) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.widget.details_visible;
}

fn widgetSetDetailsVisible(context: *anyopaque, visible: bool) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.widget.setDetailsVisible(visible);
}

fn widgetUseExcludes(context: *anyopaque) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.widget.use_excludes;
}

fn widgetFocus(context: *anyopaque, field: ControllerField) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.widget.focusField(tuiField(field));
}

fn widgetCycleFocus(context: *anyopaque, backwards: bool) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    _ = self.widget.cycleFocus(backwards);
}

fn searchViewState(self: *const SearchView) results_view.ViewState {
    return .{
        .mode = self.controller.viewMode(),
        .sort_order = self.controller.sortOrder(),
        .show_line_numbers = self.controller.showLineNumbers(),
    };
}

fn initSearchTree(self: *SearchView) !*SearchTree {
    const tree_settings = list_service.WorkbenchTreeSettings.read(self.configuration.interface());
    const search_tree = try SearchTree.init(
        self.allocator,
        "SearchView",
        .{
            .context = self,
            .has_children = searchTreeHasChildren,
            .get_children = searchTreeGetChildren,
        },
        .{
            .compression_enabled = true,
            .indent = tree_settings.indent,
            .render_indent_guides = tree_settings.render_indent_guides,
            .expand_only_on_twistie_click = tree_settings.expand_only_on_twistie_click,
            .enable_sticky_scroll = tree_settings.enable_sticky_scroll,
        },
    );
    errdefer search_tree.deinit();
    search_tree.setCompressionDelegate(.{
        .context = self,
        .is_incompressible = searchTreeIsIncompressible,
    });
    search_tree.setCollapseByDefault(.{
        .context = self,
        .callback = searchTreeDefaultCollapsed,
    });
    search_tree.setDomRenderer(searchTreeDomRenderer(self));
    search_tree.tree.view.setFindLabelProvider(self, searchTreeFindLabel);
    return search_tree;
}

fn searchTreeFindLabel(context: *anyopaque, element: *const anyopaque) []const u8 {
    const self: *SearchView = @ptrCast(@alignCast(context));
    const item: *const SearchTreeElement = @ptrCast(@alignCast(element));
    return results_view.rowData(item.node, searchViewState(self)).label;
}

fn searchTreeHasChildren(context: *anyopaque, element: *SearchTreeElement) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    const data_source = results_view.SearchViewDataSource.init(self.model.result, searchViewState(self));
    return data_source.hasChildren(element.node);
}

fn searchTreeGetChildren(
    context: *anyopaque,
    element: async_tree.DataElement(*SearchResult, *SearchTreeElement),
) async_tree.Children(*SearchTreeElement) {
    const self: *SearchView = @ptrCast(@alignCast(context));
    const data_source = results_view.SearchViewDataSource.init(self.model.result, searchViewState(self));
    const nodes = switch (element) {
        .input => |result| blk: {
            const input_source = results_view.SearchViewDataSource.init(result, searchViewState(self));
            break :blk input_source.getRootChildren(self.allocator);
        },
        .item => |tree_element| data_source.getChildren(self.allocator, tree_element.node),
    } catch return .{ .items = &.{} };
    defer self.allocator.free(nodes);
    const wrapped = self.allocator.alloc(*SearchTreeElement, nodes.len) catch return .{ .items = &.{} };
    for (nodes, wrapped) |node, *slot| {
        slot.* = self.treeElement(node) catch {
            self.allocator.free(wrapped);
            return .{ .items = &.{} };
        };
    }
    self.tree_child_slices.append(self.allocator, wrapped) catch {
        self.allocator.free(wrapped);
        return .{ .items = &.{} };
    };
    return .{ .items = wrapped };
}

fn searchTreeIsIncompressible(_: *anyopaque, element: *SearchTreeElement) bool {
    const node = element.node;
    if (node == .folder) {
        if (node.folder.parent_folder) |parent| {
            if (!parent.is_workspace_root and !parent.is_other) return false;
        }
    }
    return true;
}

fn searchTreeDefaultCollapsed(context: *anyopaque, element: *SearchTreeElement) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.applyDefaultCollapse(element.node);
}

fn searchTreeDomRenderer(self: *SearchView) ui.RowRenderer {
    return .{
        .context = self,
        .template_id = 0,
        .render_template = searchRowTemplate,
        .render_element = searchRowElement,
        .dispose_template = disposeSearchRowTemplate,
    };
}

fn searchRowTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const doc = container.ownerDocument();
    const template = try doc.allocator.create(SearchRowTemplate);
    errdefer doc.allocator.destroy(template);
    const surface = try doc.createElement(.div);
    try surface.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    });
    _ = try container.appendChild(surface);
    template.* = .{ .surface = surface };
    return @ptrCast(template);
}

fn disposeSearchRowTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
    const template: *SearchRowTemplate = @ptrCast(@alignCast(template_ptr));
    template.surface.ownerDocument().allocator.destroy(template);
}

fn searchRowElement(
    context: *anyopaque,
    element: dom_list.Element,
    index: usize,
    template_ptr: *anyopaque,
    details: ui.RowDetails,
) anyerror!void {
    _ = element;
    const self: *SearchView = @ptrCast(@alignCast(context));
    const template: *SearchRowTemplate = @ptrCast(@alignCast(template_ptr));
    if (index >= self.rows.items.len) return;
    const rendered = self.tree.renderedRow(index) orelse return;
    const elements = rendered.elements;
    if (elements.len == 0) return;
    const row = self.rows.items[index];
    const selected = self.results_focused and index == self.selected;
    const hovered = index == self.hovered_row;
    const row_bg = if (details.find_match)
        self.color(if (details.find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground", .{ .r = 63, .g = 56, .b = 24 })
    else if (selected)
        self.render_selected_background
    else if (hovered)
        self.render_hover_background
    else
        self.render_background;
    const row_fg = if (selected)
        self.color("list.activeSelectionForeground", self.render_foreground)
    else
        self.render_foreground;

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&self.render_generation));
    hasher.update(std.mem.asBytes(&self.render_row_width));
    hasher.update(&[_]u8{
        @intFromBool(self.render_native_center),
        @intFromBool(self.render_show_inactive_guides),
        @intFromBool(self.results_focused),
        @intFromBool(selected),
        @intFromBool(hovered),
        @intFromBool(details.find_match),
        @intFromBool(details.find_current),
    });
    hasher.update(row.id());
    hasher.update(std.mem.asBytes(&index));
    hasher.update(std.mem.asBytes(&row_bg));
    hasher.update(std.mem.asBytes(&row_fg));
    hasher.update(std.mem.asBytes(&self.selected));
    hasher.update(std.mem.asBytes(&self.hovered_row));
    hasher.update(std.mem.asBytes(&self.model.replace_active));
    hasher.update(self.model.replaceString());
    if (self.render_active_guide) |guide| {
        hasher.update(std.mem.asBytes(&guide));
    } else {
        hasher.update(&[_]u8{0});
    }
    const signature = hasher.final();
    if (template.signature == signature) return;
    template.signature = null;
    template.surface.clearChildren();
    const class: css.Class = switch (row) {
        .heading => .text_search_result,
        .folder => .folder_match,
        .file => .file_match,
        .match => .line_match,
    };
    try template.surface.setClasses(&.{class});
    try template.surface.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
        .background = row_bg,
        .color = row_fg,
    });

    var label_buffer: std.ArrayList(u8) = .empty;
    defer label_buffer.deinit(self.allocator);
    var label_override: ?[]const u8 = null;
    if (row == .folder and elements.len > 1) {
        for (elements) |part| {
            const part_row = (part.element orelse continue).node;
            if (part_row != .folder) continue;
            if (label_buffer.items.len > 0) try label_buffer.append(self.allocator, '/');
            try label_buffer.appendSlice(self.allocator, part_row.folder.name);
        }
        if (label_buffer.items.len > 0) label_override = label_buffer.items;
    }
    try self.renderRowDom(
        template.surface.ownerDocument(),
        template.surface,
        index,
        self.render_row_width,
        row_fg,
        self.render_show_inactive_guides,
        self.render_active_guide,
        self.render_native_center,
        label_override,
    );
    template.signature = signature;
}

fn viewerInterface(self: *SearchView) actions_base.Viewer {
    return .{
        .context = self,
        .row_count = viewerRowCount,
        .row_at = viewerRowAt,
        .index_of = viewerIndexOf,
        .last_visible = viewerLastVisible,
        .is_collapsed = viewerIsCollapsed,
        .expand = viewerExpand,
        .collapse = viewerCollapse,
        .collapse_all = viewerCollapseAll,
        .expand_all = viewerExpandAll,
        .selected = viewerSelected,
        .set_selected = viewerSetSelected,
        .focus = viewerFocus,
        .refresh = viewerRefresh,
    };
}

fn viewerRowCount(context: *anyopaque) usize {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.rows.items.len;
}

fn viewerRowAt(context: *anyopaque, index: usize) ?Row {
    const self: *SearchView = @ptrCast(@alignCast(context));
    if (index >= self.rows.items.len) return null;
    return self.rows.items[index];
}

fn viewerIndexOf(context: *anyopaque, node: Row) ?usize {
    const self: *SearchView = @ptrCast(@alignCast(context));
    for (self.rows.items, 0..) |row, index| {
        if (tree.nodeEql(row, node)) return index;
    }
    return null;
}

fn viewerLastVisible(context: *anyopaque) ?Row {
    const self: *SearchView = @ptrCast(@alignCast(context));
    if (self.rows.items.len == 0) return null;
    return self.rows.items[self.rows.items.len - 1];
}

fn viewerIsCollapsed(context: *anyopaque, node: Row) bool {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.collapsed.contains(node.id());
}

fn viewerExpand(context: *anyopaque, node: Row, recursive: bool) bool {
    _ = recursive;
    const self: *SearchView = @ptrCast(@alignCast(context));
    const changed = self.collapsed.remove(node.id());
    if (changed) self.rebuildRows();
    return changed;
}

fn viewerCollapse(context: *anyopaque, node: Row, recursive: bool) bool {
    _ = recursive;
    const self: *SearchView = @ptrCast(@alignCast(context));
    if (self.collapsed.contains(node.id())) return false;
    self.collapsed.put(node.id());
    self.rebuildRows();
    return true;
}

fn viewerCollapseAll(context: *anyopaque) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    for (self.rows.items) |row| {
        if (row != .match) self.collapsed.put(row.id());
    }
    self.rebuildRows();
}

fn viewerExpandAll(context: *anyopaque) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.collapsed.clear();
    self.rebuildRows();
}

fn viewerSelected(context: *anyopaque) ?Row {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.selectedRow();
}

fn viewerSetSelected(context: *anyopaque, node: ?Row) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    if (node) |value| {
        if (viewerIndexOf(context, value)) |index| {
            self.selectRow(index);
            return;
        }
    }
    self.selected = 0;
}

fn viewerFocus(context: *anyopaque) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.panel_focused = true;
    self.setResultsFocused(true);
}

fn viewerRefresh(context: *anyopaque) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.rebuildRows();
}

fn hostOpenMatch(context: *anyopaque, path: []const u8, range: ?Range, preserve_focus: bool, side_by_side: bool) anyerror!void {
    _ = side_by_side;
    const self: *SearchView = @ptrCast(@alignCast(context));
    try self.host.open_match(self.host.context, path, range);
    _ = preserve_focus;
}

fn hostHighlightRange(context: *anyopaque, path: []const u8, range: ?Range) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.host.highlight_range(self.host.context, path, range);
}

fn hostActiveSelectionText(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.host.active_selection_text(self.host.context, allocator);
}

fn hostExtraFiles(context: *anyopaque, allocator: Allocator) anyerror![][]u8 {
    const self: *SearchView = @ptrCast(@alignCast(context));
    return self.host.extra_files(self.host.context, allocator);
}

fn hostFreePaths(context: *anyopaque, allocator: Allocator, paths: [][]u8) void {
    const self: *SearchView = @ptrCast(@alignCast(context));
    self.host.free_paths(self.host.context, allocator, paths);
}

fn pointInRect(rect: ui.Rect, x: usize, y: usize) bool {
    return x >= rect.x.snap() and x < rect.right().snap() and
        y >= rect.y.snap() and y < rect.bottom().snap();
}

/// One styled run of cells for the DOM body. Colors and attributes are end
/// states computed by this view (theme values and focus/selection state); the
/// terminal has no CSS custom-property engine.
const DomTextStyle = struct {
    fg: ui.Color,
    bg: ?ui.Color = null,
    bold: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
};

const DomTextRun = struct { text: []const u8, paint: DomTextStyle };

/// Appends one absolutely positioned text span and returns the cells it used.
/// Layout and truncation stay in this view (the DOM has no CSS measure pass);
/// the span is clipped to the cells that `trimRightToFit` accepted.
fn appendCellText(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    text: []const u8,
    paint: DomTextStyle,
) !usize {
    const clipped = trimRightToFit(text, width);
    const used = textWidth(clipped);
    if (used == 0) return 0;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(used) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .background = paint.bg,
    });
    const node = try doc.createText(clipped);
    try node.setStyle(.{
        .color = paint.fg,
        .bold = paint.bold,
        .underline = paint.underline,
        .strikethrough = paint.strikethrough,
    });
    _ = try span.appendChild(node);
    _ = try parent.appendChild(span);
    return used;
}

/// Port of `drawTextEllipsis` for DOM text: reserves the last cell for `…`
/// when the runs overflow, exactly like the previous cell painter.
/// One inline line of result runs clipped to `width` cells. The browser's
/// `.line-match` content is a single text line; the shared text ellipsis
/// trims it at the row edge and takes the line's base paint.
fn appendEllipsisText(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    runs: []const DomTextRun,
    base: DomTextStyle,
) !usize {
    if (width == 0) return 0;
    const line = try doc.createElement(.div);
    try line.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = base.fg,
        .background = base.bg,
    });
    _ = try parent.appendChild(line);
    var used: usize = 0;
    for (runs) |run| {
        if (run.text.len == 0) continue;
        const node = try doc.createText(run.text);
        try node.setStyle(.{
            .color = run.paint.fg,
            .background = run.paint.bg,
            .bold = run.paint.bold,
            .underline = run.paint.underline,
            .strikethrough = run.paint.strikethrough,
        });
        _ = try line.appendChild(node);
        used += textWidth(run.text);
    }
    return @min(used, width);
}

/// Width measurement for the DOM body. Private-use codepoints (file/folder
/// icons) occupy one cell even when the terminal database reports no width;
/// the cell renderer used an explicit one-cell put for the same glyphs.
fn searchMeasureWidth(cp: u21) u2 {
    const measured = ui.dom.defaultMeasureWidth(cp);
    if (measured == 0 and isPrivateUse(cp)) return 1;
    return measured;
}

fn isPrivateUse(cp: u21) bool {
    return (cp >= 0xE000 and cp <= 0xF8FF) or
        (cp >= 0xF0000 and cp <= 0xFFFFD) or
        (cp >= 0x100000 and cp <= 0x10FFFD);
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += searchMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}

fn trimLeftToFit(text: []const u8, width: usize) []const u8 {
    var remaining = textWidth(text);
    var offset: usize = 0;
    while (remaining > width and offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        remaining -= searchMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return text[offset..];
}

fn trimRightToFit(text: []const u8, width: usize) []const u8 {
    var remaining = width;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        const cells = searchMeasureWidth(decoded.cp);
        if (cells > remaining) break;
        remaining -= cells;
        offset += decoded.len;
    }
    return text[0..offset];
}

const search_keybinding_rules = [_]keybinding_registry.IKeybindingRule{
    .{
        .id = "search.action.toggleReplace",
        .weight = 200,
        .bindings = .{
            .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyR),
            .secondary = &.{key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyR)},
        },
    },
    .{
        .id = "search.action.toggleCaseSensitive",
        .weight = 200,
        .bindings = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyC),
            .secondary = &.{key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyC)},
        },
    },
    .{
        .id = "search.action.toggleWholeWord",
        .weight = 200,
        .bindings = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyW),
            .secondary = &.{key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyW)},
        },
    },
    .{
        .id = "search.action.toggleRegex",
        .weight = 200,
        .bindings = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyR),
            .secondary = &.{key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyR)},
        },
    },
    .{
        .id = "search.action.togglePreserveCase",
        .weight = 200,
        .bindings = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyP),
            .secondary = &.{key_codes.KeyMod.Alt | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyP)},
        },
    },
    .{ .id = "search.action.replace", .weight = 200, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Enter) } },
    .{
        .id = "search.action.replaceAll",
        .weight = 200,
        .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Enter) },
    },
};

const NativeSearchService = @import("../../../services/search/common/searchService.zig").SearchService;
const NativeTab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const NativeGroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*NativeTab);
const NativeEditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(NativeGroupView);
const EditorService = @import("../../../services/editor/browser/editorService.zig").EditorService;
const EditorOpening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const SearchEditorFactory = @import("../../searchEditor/browser/searchEditor.contribution.zig").SearchEditorFactory;
const NativeDialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const DialogService = @import("../../../services/dialogs/common/dialogService.zig").DialogService;
const NativeEditorBrowser = @import("../../../../editor/browser/editorBrowser.zig");

/// Native Search contribution lifetime. The workbench supplies only window
/// focus/layout/configuration dependencies; the Search view owns its service,
/// editor factory, activity registration and editor/file query adapters.
pub const SearchWindow = struct {
    context_keys: *const @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService,
    bulk_edit: BulkEditService,
    working_copies: *WorkingCopyService,
    lists: *list_service.ListService,
    allocator: Allocator,
    io: std.Io,
    part: *NativeEditorPart,
    workspace: *WorkspaceContextService,
    configuration: *const ?*ConfigurationService,
    editor_opening: *EditorOpening,
    activity_service: *ActivityService,
    title_pane: *PaneCompositePart,
    dialog_service: *DialogService,
    window: *@import("../../../../base/common/windowDispatch.zig").Queue,
    host: struct {
        context: *anyopaque,
        ensure_configuration: *const fn (*anyopaque) anyerror!void,
        configure_tab: *const fn (*anyopaque, *NativeTab) void,
        update_focus: *const fn (*anyopaque) anyerror!void,
        layout: *const fn (*anyopaque) void,
        focus_editor: *const fn (*anyopaque) void,
        focus_result: *const fn (*anyopaque) void,
    },
    service: ?*NativeSearchService = null,
    view: ?*SearchView = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    file_icons: *const file_icon.FileIconThemeData = &.{},
    factory: SearchEditorFactory = undefined,

    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    pub fn compositeBody(self: *SearchWindow) composite.CompositeBody {
        return .{ .context = self, .has_view = hasView, .layout = layoutBody, .focus = focusBody, .unmount = blurBody };
    }

    fn hasView(context: *anyopaque) bool {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        return self.view != null;
    }

    fn layoutBody(context: *anyopaque, parent: *ui.Node, options: composite.CompositeLayout) !bool {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        const view = self.view orelse return false;
        try view.bindContext(self.context_keys.*, parent);
        try view.render(parent, options.content, .{
            .show_header = false,
            .cell_borders = options.cell_borders,
            .border_capabilities = options.border_capabilities,
        });
        return true;
    }

    fn focusBody(context: *anyopaque) void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        if (self.view) |view| view.focus();
    }

    fn blurBody(context: *anyopaque) void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        if (self.view) |view| view.blur();
    }

    pub fn setThemeColors(self: *SearchWindow, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        if (self.view) |view| view.setThemeColors(palette);
    }

    /// The CLI can replace the workspace context service when it switches
    /// folders. Both the view's next search and existing Search Editor
    /// inputs must resolve the replacement, not retain the disposed service.
    pub fn setWorkspace(self: *SearchWindow, workspace: *WorkspaceContextService) void {
        self.workspace = workspace;
        self.factory.workspace = workspace;
    }

    pub fn bindEditorFactory(self: *SearchWindow) void {
        self.factory = .{
            .allocator = self.allocator,
            .io = self.io,
            .part = self.part,
            .workspace = self.workspace,
            .configuration = self.configuration,
            .window = self.window,
            .host = .{
                .context = self,
                .start_search = startSearchEditorJob,
                .extra_files = searchExtraFiles,
                .ensure_configuration = struct {
                    fn run(context: *anyopaque) !void {
                        const window: *SearchWindow = @ptrCast(@alignCast(context));
                        try window.host.ensure_configuration(window.host.context);
                    }
                }.run,
                .configure_tab = struct {
                    fn run(context: *anyopaque, tab: *NativeTab) void {
                        const window: *SearchWindow = @ptrCast(@alignCast(context));
                        window.host.configure_tab(window.host.context, tab);
                    }
                }.run,
                .update_focus = struct {
                    fn run(context: *anyopaque) !void {
                        const window: *SearchWindow = @ptrCast(@alignCast(context));
                        try window.host.update_focus(window.host.context);
                    }
                }.run,
                .layout = struct {
                    fn run(context: *anyopaque) void {
                        const window: *SearchWindow = @ptrCast(@alignCast(context));
                        window.host.layout(window.host.context);
                    }
                }.run,
                .focus_editor = struct {
                    fn run(context: *anyopaque) void {
                        const window: *SearchWindow = @ptrCast(@alignCast(context));
                        window.host.focus_editor(window.host.context);
                    }
                }.run,
                .open_match = searchOpenMatch,
            },
        };
    }

    fn activeTab(self: *SearchWindow) ?*NativeTab {
        const pane = self.part.activeView() orelse return null;
        return pane.activeTab();
    }

    fn startSearchEditorJob(context: *anyopaque, query: *const search.TextQuery) !search.ISearchJob {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        if (self.service == null) try self.initFromWorkspace();
        return self.service.?.startTextSearch(query);
    }

    fn searchOpenResults(context: *anyopaque, config: search_editor_view.Config, snapshot: search_editor.Snapshot) !void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        try self.factory.openResults(config, snapshot);
    }

    pub fn initFromWorkspace(self: *SearchWindow) !void {
        self.destroy();
        const service = try self.allocator.create(NativeSearchService);
        errdefer self.allocator.destroy(service);
        service.* = NativeSearchService.init(self.allocator, self.io, self.workspace, .{
            .context = self,
            .read = searchReadFile,
            .extra_files = searchExtraFiles,
            .open_files = searchOpenFiles,
            .free_paths = searchFreePaths,
        });
        const view = try SearchView.init(
            self.allocator,
            self.window.io,
            self.workspace,
            self.configuration.*.?,
            service.interface(),
            .{
                .context = self,
                .replace_service = .{
                    .io = self.io,
                    .allocator = self.allocator,
                    .bulk_edit = self.bulk_edit,
                    .working_copies = self.working_copies,
                    .version_context = self,
                    .model_version = searchModelVersion,
                },
                .open_match = searchOpenMatch,
                .open_results = searchOpenResults,
                .highlight_range = searchHighlightRange,
                .read_file = searchReadFile,
                .extra_files = searchExtraFiles,
                .free_paths = searchFreePaths,
                .active_selection_text = searchActiveSelectionText,
                .confirm_replace_all = searchConfirmReplaceAll,
            },
        );
        errdefer view.deinit();
        view.widget.setCopySupport(self.editor_opening.copy_support);
        view.setThemeColors(self.theme);
        view.file_icons = self.file_icons;
        try view.registerList(self.lists);
        try view.attachActivity(self.activity_service);
        try view.attachTitleActions(self.title_pane);
        view.model.result.model_host = .{ .context = self, .get = searchTextModel, .queue = self.window };
        _ = try view.on_did_change_focus.listenSignal(self, onSearchFocusChanged);
        self.service = service;
        view.model.delivery.attach(self.window, view, SearchView.dispatchSearch);
        self.view = view;
    }

    fn onSearchFocusChanged(self: *SearchWindow) !void {
        try self.host.update_focus(self.host.context);
    }

    pub fn destroy(self: *SearchWindow) void {
        if (self.view) |view| view.deinit();
        self.view = null;
        if (self.service) |service| self.allocator.destroy(service);
        self.service = null;
    }

    fn searchOpenMatch(context: *anyopaque, path: []const u8, range: ?Range) anyerror!void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        try self.editor_opening.openPathWithOptions(path, .{});
        self.host.focus_result(self.host.context);
        if (self.activeTab()) |tab| {
            if (range) |value| try tab.editor.setSelection(value);
            tab.focusEditor();
        }
    }

    fn searchHighlightRange(context: *anyopaque, path: []const u8, range: ?Range) void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (range != null and std.mem.eql(u8, tab.editor.path, path)) {
                    const decorations = [_]NativeEditorBrowser.Decoration{.{ .range = range.?, .kind = .search_range_highlight }};
                    tab.view.setSearchHighlights(&decorations) catch {};
                } else {
                    tab.view.setSearchHighlights(&.{}) catch {};
                }
            }
        }
    }

    fn searchReadFile(context: *anyopaque, allocator: Allocator, path: []const u8) anyerror!?[]u8 {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (!std.mem.eql(u8, tab.editor.path, path)) continue;
                var value = try tab.editor.model.getValue(null, false);
                defer value.deinit();
                return try allocator.dupe(u8, value.items);
            }
        }
        return null;
    }

    fn searchOpenFiles(context: *anyopaque, allocator: Allocator) anyerror![][]u8 {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| allocator.free(path);
            paths.deinit(allocator);
        }
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.text_editor_header != null) continue;
                var duplicate = false;
                for (paths.items) |existing| {
                    if (std.mem.eql(u8, existing, tab.editor.path)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try paths.append(allocator, try allocator.dupe(u8, tab.editor.path));
            }
        }
        return try paths.toOwnedSlice(allocator);
    }

    fn searchExtraFiles(context: *anyopaque, allocator: Allocator) anyerror![][]u8 {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| allocator.free(path);
            paths.deinit(allocator);
        }
        for (self.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.text_editor_header != null) continue;
                if (self.workspace.isInsideWorkspace(tab.editor.path)) continue;
                var duplicate = false;
                for (paths.items) |existing| {
                    if (std.mem.eql(u8, existing, tab.editor.path)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try paths.append(allocator, try allocator.dupe(u8, tab.editor.path));
            }
        }
        return try paths.toOwnedSlice(allocator);
    }

    fn searchFreePaths(_: *anyopaque, allocator: Allocator, paths: [][]u8) void {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    fn searchActiveSelectionText(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        const tab = self.activeTab() orelse return null;
        const selections = try tab.editor.getSelections();
        defer self.allocator.free(selections);
        for (selections) |selection| {
            if (selection.isEmpty()) continue;
            var value = try tab.editor.model.getValueInRange(Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            ), null);
            defer value.deinit();
            return try allocator.dupe(u8, value.items);
        }
        return null;
    }

    fn searchConfirmReplaceAll(context: *anyopaque, message: []const u8) !void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        if (self.dialog_service.hasDialog()) return error.DialogAlreadyOpen;
        _ = try self.dialog_service.confirm(.{ .message = message, .primary_button = "Replace" }, .{ .context = self, .complete = onSearchReplaceAllConfirmed });
    }

    fn onSearchReplaceAllConfirmed(context: *anyopaque, result: NativeDialogs.IConfirmationResult) void {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        if (self.view) |view| {
            if (result.confirmed) view.confirmReplaceAll() else view.clearReplaceConfirmation();
        }
    }

    fn searchModelVersion(context: *anyopaque, path: []const u8) ?u32 {
        return if (searchTextModel(context, path)) |model| model.getVersionId() else null;
    }

    fn searchTextModel(context: *anyopaque, path: []const u8) ?*@import("../../../../editor/common/model/textModel.zig").TextModel {
        const self: *SearchWindow = @ptrCast(@alignCast(context));
        const input = (EditorService{ .part = self.part }).findOpenFileInput(self.io, path) orelse return null;
        return input.document.model;
    }
};
