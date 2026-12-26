// Port of `src/vs/workbench/contrib/outline/browser/outlinePane.ts` on the
// ported workbench tree stack.
//
// The pane follows the active editor, creates an outline through the ported
// `IOutlineService`, and renders the provider tree through the ported
// `DataTree` (`WorkbenchDataTree` upstream), the same workbench tree component
// the Explorer uses. Expansion/collapse, selection,
// keyboard/mouse navigation, wheel scrolling and indent guides therefore come
// from the ported tree rather than a parallel row list. The pane listens to the
// editor's `ViewCursorStateChanged` / `ViewLinesChanged` view events for cursor
// following and content rebuilds, matching upstream's editor event flow.
//
// The visible rows are `ui` DOM nodes painted by `domViewSurface.BodySurface`
// inside a `ui.ScrollView`, the same adaptation the Explorer uses: only the
// visible window (plus any sticky rows) is materialized, and the tree still
// owns the range map, selection, hover, wheel and hit testing. The tree keeps
// a renderer only because its contract requires one; this pane never invokes
// the cell paint path.
//
// The workspace stores Outline preferences. Per-document tree expansion
// and selection are still transient. In the terminal the find
// widget's separate input row is replaced by typed filter text in the pane; and
// `Loading document symbols...` is not shown because outline creation is
// synchronous. Filtering and sorting are applied by the ported tree's data
// source.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const languages = @import("../../../../editor/common/languages.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const views = @import("../../../common/views.zig");
const outline_mod = @import("../../../services/outline/browser/outline.zig");
const outline_service_mod = @import("../../../services/outline/browser/outlineService.zig");
const OutlineService = outline_service_mod.OutlineService;
const OutlineEditor = outline_mod.OutlineEditor;
const IOutline = outline_mod.IOutline;
const TreeElement = outline_mod.TreeElement;
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const data_tree_mod = @import("../../../../base/browser/ui/tree/dataTree.zig");
const abstract_tree_mod = @import("../../../../base/browser/ui/tree/abstractTree.zig");
const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const view_state_mod = @import("./outline.zig");
const OutlineViewState = view_state_mod.OutlineViewState;
const OutlineSortOrder = view_state_mod.OutlineSortOrder;
const goto_symbol = @import("../../codeEditor/browser/quickaccess/gotoSymbolQuickAccess.zig");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const view_events = @import("../../../../editor/common/viewEvents.zig");
const view_handler_mod = @import("../../../../editor/common/viewEventHandler.zig");
const ViewEventHandler = view_handler_mod.ViewEventHandler;
const markerSeverity = @import("../../../../platform/markers/common/markers.zig").MarkerSeverity;

pub const Services = struct {
    window: ?*ui.Window = null,
    storage: ?*const @import("../../../../platform/storage/common/storage.zig").IStorageService = null,
    menus: ?*@import("../../../browser/parts/sidebar/sidebarPart.zig").SidebarViewMenus = null,
    layout: ?*const @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService = null,
};

const SortContext = struct {
    pane: *OutlinePane,
    order: OutlineSortOrder,
};

const OutlineTree = data_tree_mod.DataTree(*const TreeElement);

const list_service = @import("../../../../platform/list/browser/listService.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const editor_service = @import("../../../services/editor/common/editorService.zig");

pub const OutlinePane = struct {
    pub const ID = @import("outline.zig").outline_id;
    allocator: Allocator,
    services: Services,
    outline_service: outline_mod.IOutlineService,
    view_state: OutlineViewState,
    outline: ?*IOutline = null,
    outline_listener: ?usize = null,
    tree: *OutlineTree,
    /// Synthetic root passed to the data tree. The rendered tree starts at
    /// `root.children`, matching upstream's outline input.
    root: TreeElement = undefined,
    tree_arena: std.heap.ArenaAllocator,
    editor: ?*Editor = null,
    body_visible: bool = false,
    editors: ?editor_service.IEditorService = null,
    active_pane: ?*@import("../../../browser/parts/editor/editorPane.zig").Tab = null,
    control_listener: ?SignalSubscription = null,
    pane_dispose: ?SignalSubscription = null,
    active_editor_listener: ?SignalSubscription = null,
    visible_editor_listener: ?SignalSubscription = null,
    outline_service_listener: ?SignalSubscription = null,
    view_handler: ViewEventHandler = .{},
    editor_dispose: ?SignalSubscription = null,
    filter_text: std.ArrayList(u8),
    message: ?[]const u8 = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    color_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    focused: bool = false,
    list_focus: list_service.ListFocus,
    border: bool = false,
    /// Retained DOM surface for the visible tree rows. The tree keeps the row
    /// model, range map and input; this only replaces cell-row painting.
    body: ViewBody = .{},
    dom_width: usize = 0,
    message_node: ?*ui.Node = null,
    action_buf: [2]views.TitleAction = undefined,

    pub fn init(
        allocator: Allocator,
        services: Services,
        outline_service: outline_mod.IOutlineService,
    ) !*OutlinePane {
        const self = try allocator.create(OutlinePane);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .services = services,
            .outline_service = outline_service,
            .view_state = OutlineViewState.init(allocator),
            .tree = undefined,
            .list_focus = .init(allocator),
            .tree_arena = std.heap.ArenaAllocator.init(allocator),
            .view_handler = ViewEventHandler.init(self, .{
                .onCursorStateChanged = onCursorStateChanged,
                .onLinesChanged = onLinesChanged,
                .onLinesInserted = onLinesInserted,
                .onLinesDeleted = onLinesDeleted,
                .onFlushed = onFlushed,
            }),
            .filter_text = .empty,
        };
        errdefer self.list_focus.deinit();
        errdefer self.view_state.deinit();
        if (services.storage) |storage| try self.view_state.restore(allocator, storage.*);
        _ = try self.view_state.on_did_change.listen(self, onViewStateChanged);
        self.root = .{ .element = @ptrCast(self), .label = "" };
        self.tree = try OutlineTree.init(allocator, "OutlinePane", .{
            .context = @ptrCast(self),
            .get_children = outlineGetChildren,
            .has_children = outlineHasChildren,
        }, false, .{
            .indent = 2,
            .multiple_selection_support = false,
            .expand_only_on_twistie_click = true,
        });
        self.tree.tree.view.setActivateHandler(self, activate);
        self.tree.tree.view.setFindLabelProvider(self, outlineFindLabel);
        self.tree.setDomRenderer(outlineDomRenderer(self));
        return self;
    }

    fn requestPresentation(self: *OutlinePane) void {
        if (self.services.window) |window| window.requestPresentation();
    }

    pub fn deinit(self: *OutlinePane) void {
        if (self.color_listener) |listener| listener.dispose();
        self.detachBodyListeners();
        self.list_focus.deinit();
        self.detachEditor();
        self.disposeOutline();
        self.tree.deinit();
        self.body.deinit();
        self.view_state.deinit();
        self.tree_arena.deinit();
        self.filter_text.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub const more_actions_id = "outline.moreActions";
    pub const empty_title_actions: []const views.TitleAction = &.{
        .{ .id = "outline.collapse", .label = "Collapse All", .icon = icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟") },
        .{ .id = more_actions_id, .label = "More Actions", .icon = icon_presentation.codicon(codicons.Codicon.ellipsis, "…") },
    };

    pub fn titleActions(self: *OutlinePane) []const views.TitleAction {
        const all_collapsed = self.isAllCollapsed();
        // Navigation stays in the toolbar. The config and sort groups are
        // secondary actions in the pinned VS Code Outline title menu.
        self.action_buf = .{
            .{
                .id = if (all_collapsed) "outline.expand" else "outline.collapse",
                .label = if (all_collapsed) "Expand All" else "Collapse All",
                .icon = if (all_collapsed)
                    icon_presentation.codicon(codicons.Codicon.expandAll, "⊞")
                else
                    icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟"),
            },
            .{ .id = more_actions_id, .label = "More Actions", .icon = icon_presentation.codicon(codicons.Codicon.ellipsis, "…") },
        };
        return &self.action_buf;
    }

    pub fn setThemeColors(self: *OutlinePane, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
    }

    pub fn setBorderRendering(self: *OutlinePane, enabled: bool) void {
        self.border = enabled;
    }

    pub fn isFocused(self: *const OutlinePane) bool {
        return self.focused;
    }

    pub fn registerList(self: *OutlinePane, service: *list_service.ListService) !void {
        const list = &self.tree.tree.view.widget;
        list.selection_context = self;
        list.on_selection = onListSelection;
        list.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .update_tree_options = applyTreeOptions,
            .tree_options_overrides = .{ .expand_only_on_twistie_click = true },
            .selection_count = listSelectionCount,
            .multiple_selection_support = false,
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
            .scroll_top = scrollTopValue,
            .set_scroll_top = setScrollTopValue,
            .scroll_left = scrollLeftValue,
            .set_scroll_left = setScrollLeftValue,
            .sticky_scroll_collapse = stickyScrollCollapseList,
            .sticky_scroll_select = stickyScrollSelectList,
            .sticky_scroll_toggle_expand = stickyScrollToggleExpandList,
            .tree_find = self.tree.tree.view.treeFindAccess(),
            .type_navigation = .{
                .context = self,
                .count = typeNavigationCount,
                .label = typeNavigationLabel,
                .selected_index = typeNavigationSelected,
                .select_index = typeNavigationSelect,
            },
        });
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree_mod.OptionsUpdate) !void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.selectAll();
    }

    fn scrollTopValue(context: *anyopaque) f64 {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.scrollTop();
    }

    fn setScrollTopValue(context: *anyopaque, value: f64) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.widget.setScrollTop(value);
    }

    fn scrollLeftValue(context: *anyopaque) usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.scrollLeft();
    }

    fn setScrollLeftValue(context: *anyopaque, value: usize) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.widget.setScrollLeft(value);
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn outlineFindLabel(_: *anyopaque, element: *const anyopaque) []const u8 {
        const item: *const TreeElement = @ptrCast(@alignCast(element));
        return item.label;
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        const view = &self.tree.tree.view.widget.view;
        return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.tree.tree.view.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        self.tree.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }

    fn typeNavigationCount(context: *anyopaque) usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.rowCount();
    }

    fn typeNavigationLabel(context: *anyopaque, index: usize) ?[]const u8 {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        return self.rowLabel(index);
    }

    fn typeNavigationSelected(context: *anyopaque) ?usize {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        const selected = self.selectionElement() orelse return null;
        for (0..self.rowCount()) |index| {
            if (self.renderedElement(index) == selected) return index;
        }
        return null;
    }

    fn typeNavigationSelect(context: *anyopaque, index: usize) void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        const element = self.renderedElement(index) orelse return;
        self.setSelectionElement(element);
    }

    pub fn setPaneFocused(self: *OutlinePane, focused: bool) void {
        self.setFocused(focused);
        self.list_focus.setFocused(focused);
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        self.setFocused(true);
        defer self.setFocused(self.list_focus.focused);
        if (operation == .select_preserve_focus) {
            const element = self.selectionElement() orelse return;
            const outline = self.outline orelse return;
            outline.reveal(element.element, .{ .select = false }) catch {};
            return;
        }
        _ = try self.handleKey(&.{ .key = operation.key() });
    }

    pub fn setFocused(self: *OutlinePane, focused: bool) void {
        self.focused = focused;
        self.tree.setFocus(focused);
    }

    /// Upstream onDidChangeBodyVisibility suspends editor and outline service
    /// subscriptions while the body is hidden. The mounted-pane event is the
    /// terminal counterpart of onDidChangeControl for a newly opened input.
    pub fn setBodyVisible(self: *OutlinePane, visible: bool, editors: editor_service.IEditorService) !void {
        if (self.body_visible == visible) return;
        self.body_visible = visible;
        if (!visible) {
            self.detachBodyListeners();
            self.detachEditor();
            self.disposeOutline();
            return;
        }
        errdefer {
            self.body_visible = false;
            self.detachBodyListeners();
            self.detachEditor();
            self.disposeOutline();
        }
        self.editors = editors;
        self.active_editor_listener = try editors.on_did_active_editor_change.listenSignal(self, handleEditorChanged);
        self.visible_editor_listener = try editors.on_did_visible_editors_change.listenSignal(self, handleEditorChanged);
        self.outline_service_listener = try self.outline_service.on_did_change.listenSignal(self, handleOutlineServiceChanged);
        try self.handleEditorChanged();
        if (self.editor == null) try self.refresh();
    }

    fn detachBodyListeners(self: *OutlinePane) void {
        self.detachPane();
        self.editors = null;
        if (self.active_editor_listener) |listener| listener.dispose();
        if (self.visible_editor_listener) |listener| listener.dispose();
        if (self.outline_service_listener) |listener| listener.dispose();
        self.active_editor_listener = null;
        self.visible_editor_listener = null;
        self.outline_service_listener = null;
    }

    fn detachPane(self: *OutlinePane) void {
        if (self.control_listener) |listener| listener.dispose();
        self.control_listener = null;
        if (self.pane_dispose) |listener| listener.dispose();
        self.pane_dispose = null;
        self.active_pane = null;
    }

    fn onPaneDisposed(self: *OutlinePane) !void {
        self.detachPane();
        try self.onEditorDisposed();
    }

    fn handleEditorChanged(self: *OutlinePane) !void {
        const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
        const active = self.editors.?.activeEditorPane();
        const pane = if (active) |value| Tab.fromInterface(value) else null;
        if (self.active_pane != pane) {
            self.detachPane();
            if (pane != null) {
                errdefer self.detachPane();
                self.pane_dispose = try active.?.on_will_dispose.?.listenSignal(self, onPaneDisposed);
                self.control_listener = try active.?.on_did_change_control.?.listenSignal(self, handleEditorControlChanged);
                self.active_pane = pane;
            }
        }
        try self.handleEditorControlChanged();
    }

    fn handleEditorControlChanged(self: *OutlinePane) !void {
        try self.setEditor(self.codeEditor());
        self.requestPresentation();
    }

    // The document symbol creator accepts a text or diff control. A
    // composite Multi Diff is a separate pane even when a child has focus.
    fn codeEditor(self: *OutlinePane) ?*Editor {
        const pane = self.active_pane orelse return null;
        if (pane.isMultiDiff() or pane.isImage() or pane.markdown_panel != null) return null;
        return pane.codeEditorControl();
    }

    fn handleOutlineServiceChanged(self: *OutlinePane) !void {
        const previous = self.editor;
        try self.handleEditorChanged();
        if (self.editor == previous) try self.refresh();
        self.requestPresentation();
    }

    // Terminal controls can be destroyed before the active input changes
    // (group transfer or a materialized diff item being released).
    fn onEditorDisposed(self: *OutlinePane) !void {
        self.detachEditor();
        self.disposeOutline();
    }

    /// Rebinds the pane in response to the active/mounted-editor event;
    /// the editor's view events then drive cursor
    /// following and content rebuilds.
    pub fn setEditor(self: *OutlinePane, editor: ?*Editor) !void {
        if (self.editor == editor) return;
        self.detachEditor();
        self.disposeOutline();
        errdefer self.detachEditor();
        if (editor) |value| {
            self.editor_dispose = try value.on_will_dispose.listenSignal(self, onEditorDisposed);
            self.editor = value;
            value.addViewEventHandler(&self.view_handler);
        }
        errdefer self.disposeOutline();
        try self.refresh();
    }

    fn detachEditor(self: *OutlinePane) void {
        if (self.editor_dispose) |listener| listener.dispose();
        self.editor_dispose = null;
        if (self.editor) |editor| editor.removeViewEventHandler(&self.view_handler);
        self.editor = null;
    }

    /// Recreates the outline for the current editor, matching upstream's
    /// `createOutline` hand-off; provider results arrive through onDidChange.
    pub fn refresh(self: *OutlinePane) !void {
        self.disposeOutline();
        self.message = null;

        if (self.active_pane == null or self.editor == null) {
            self.message = "The active editor cannot provide outline information.";
            try self.rebuildInput();
            return;
        }
        const control = self.editor.?;
        const editor = OutlineEditor{
            .context = self.active_pane.?,
            .control = control,
            .resource = control.path,
            .language_id = control.languageId(),
        };
        if (!self.outline_service.canCreateOutline(editor)) {
            self.message = "The active editor cannot provide outline information.";
            try self.rebuildInput();
            return;
        }

        const outline = self.outline_service.createOutline(editor, .OutlinePane) catch null;
        if (outline == null) {
            self.message = "The active editor cannot provide outline information.";
            try self.rebuildInput();
            return;
        }
        self.outline = outline;
        if (outline.?.on_did_change) |emitter| self.outline_listener = try emitter.listen(self, onOutlineChanged);
        try self.updateOutline();
    }

    fn onOutlineChanged(_: outline_mod.OutlineChangeEvent, self: *OutlinePane) !void {
        try self.updateOutline();
        self.requestPresentation();
    }

    fn updateOutline(self: *OutlinePane) !void {
        const outline = self.outline;
        self.message = null;
        try self.rebuildInput();
        if (outline.?.is_empty) {
            self.message = "No symbols found in the active document.";
        } else if (self.view_state.follow_cursor) {
            _ = self.revealActiveElement();
        }
    }

    fn disposeOutline(self: *OutlinePane) void {
        if (self.outline) |outline| {
            self.tree.setInput(null) catch {};
            if (self.outline_listener) |id| outline.on_did_change.?.unlisten(id);
            self.outline_listener = null;
            outline.dispose();
            self.outline = null;
        }
    }

    fn onCursorStateChanged(context: *anyopaque, _: *const view_events.ViewCursorStateChangedEvent) bool {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        if (!self.view_state.follow_cursor) return false;
        const changed = self.revealActiveElement();
        if (changed) self.requestPresentation();
        return changed;
    }

    fn onLinesChanged(context: *anyopaque, _: *const view_events.ViewLinesChangedEvent) bool {
        return rebuildNow(context);
    }

    fn onLinesInserted(context: *anyopaque, _: *const view_events.ViewLinesInsertedEvent) bool {
        return rebuildNow(context);
    }

    fn onLinesDeleted(context: *anyopaque, _: *const view_events.ViewLinesDeletedEvent) bool {
        return rebuildNow(context);
    }

    fn onFlushed(context: *anyopaque, _: *const view_events.ViewFlushedEvent) bool {
        return rebuildNow(context);
    }

    /// Upstream `DocumentSymbolsOutline` debounces this through a
    /// `TimeoutTimer`; the terminal has no timer service, so the outline is
    /// rebuilt directly from the editor's line-change event rather than by a
    /// workbench polling loop.
    fn rebuildNow(context: *anyopaque) bool {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        if (self.outline_listener != null) return false;
        self.refresh() catch {
            self.message = "The outline could not be created.";
        };
        self.requestPresentation();
        return true;
    }

    fn onViewStateChanged(change: OutlineViewState.Change, self: *OutlinePane) !void {
        if (self.services.storage) |storage| self.view_state.persist(storage.*) catch {};
        switch (change) {
            .follow_cursor => _ = self.revealActiveElement(),
            .filter_on_type => if (!self.view_state.filter_on_type) {
                self.filter_text.clearRetainingCapacity();
                try self.rebuildInput();
            },
            .sort_by => try self.rebuildInput(),
        }
        if (self.services.menus) |menus| menus.sidebar.updateTitleArea();
        self.requestPresentation();
    }

    pub fn setFollowCursor(self: *OutlinePane, value: bool) !void {
        try self.view_state.setFollowCursor(value);
    }

    pub fn setFilterOnType(self: *OutlinePane, value: bool) !void {
        try self.view_state.setFilterOnType(value);
    }

    pub fn setSortBy(self: *OutlinePane, order: OutlineSortOrder) !void {
        try self.view_state.setSortBy(order);
    }

    pub fn collapseAll(self: *OutlinePane) void {
        _ = self.tree.tree.setCollapsed(null, true, true) catch {};
        if (self.services.menus) |menus| menus.sidebar.updateTitleArea();
        self.requestPresentation();
    }

    pub fn expandAll(self: *OutlinePane) void {
        _ = self.tree.tree.setCollapsed(null, false, true) catch {};
        if (self.services.menus) |menus| menus.sidebar.updateTitleArea();
        self.requestPresentation();
    }

    pub fn isAllCollapsed(self: *const OutlinePane) bool {
        const outline = self.outline orelse return false;
        const source = outline.config.tree_data_source orelse return false;
        var found = false;
        for (source.get_roots(source.context)) |*element| {
            if (element.children.len == 0) continue;
            found = true;
            if (!self.tree.tree.isCollapsed(element)) return false;
        }
        return found;
    }

    pub fn hasHoveredRow(self: *const OutlinePane) bool {
        return self.tree.tree.view.hasHoveredRow();
    }

    pub fn clearHover(self: *OutlinePane) void {
        self.tree.tree.view.clearHover();
    }

    fn rebuildInput(self: *OutlinePane) !void {
        _ = self.tree_arena.reset(.retain_capacity);
        const selected = self.selectionElement();
        if (self.outline) |outline| {
            if (outline.config.tree_data_source) |source| {
                self.root.children = source.get_roots(source.context);
            } else {
                self.root.children = &.{};
            }
            try self.tree.setInput(&self.root);
            if (outline.config.collapse_by_default) {
                _ = self.tree.tree.setCollapsed(null, true, true) catch {};
            }
            if (selected) |element| self.setSelectionElement(element);
        } else {
            self.root.children = &.{};
            try self.tree.setInput(null);
        }
    }

    fn revealActiveElement(self: *OutlinePane) bool {
        const outline = self.outline orelse return false;
        const source = outline.config.tree_data_source orelse return false;
        const roots = source.get_roots(source.context);
        const active = outline.activeElement() orelse return false;
        const target = findElementInTree(roots, active) orelse return false;
        const target_element = findTreeElementById(roots, target.id) orelse return false;
        if (self.selectionElement()) |selected| {
            if (selected == target_element) return false;
        }
        const path = outlinePath(self.allocator, roots, target.id) catch return false;
        defer self.allocator.free(path);
        for (path[0..path.len -| 1]) |ancestor| {
            _ = self.tree.tree.setCollapsed(ancestor, false, false) catch {};
        }
        self.setSelectionElement(target_element);
        return true;
    }

    pub fn render(self: *OutlinePane, rect: ui.Rect, focused: bool) !void {
        self.setFocused(focused);
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        try self.renderDomBody(x, y, width, height, rect);
    }

    /// Mounts the tree's visible rows through the shared row host. The tree
    /// owns virtualization, sticky projection and row template reuse; this
    /// pane only supplies the visible row DOM template.
    fn renderDomBody(
        self: *OutlinePane,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        rect: ui.Rect,
    ) !void {
        const background_color = self.background();
        const root = try self.body.layout(x, y, width, height, background_color);
        self.dom_width = width;
        const message: ?[]const u8 = self.message orelse
            if (self.tree.count() == 0) "No symbols found in the active document." else null;
        if (message) |text| {
            // Upstream toggles `.outline-pane.message`, whose CSS hides the
            // tree container while leaving the tree DOM and host intact.
            try self.setTreeDomHidden(true);
            self.clearMessageNode();
            self.message_node = try self.appendMessage(root.ownerDocument(), root, width, text);
            return;
        }
        try self.setTreeDomHidden(false);
        self.clearMessageNode();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        self.tree.tree.view.widget.view.setScrollbarStyle(scrollbar.track, scrollbar.thumb, scrollbar.hover, scrollbar.active);
        try self.tree.renderDom(root.ownerDocument(), root, rect, background_color);
    }

    fn setTreeDomHidden(self: *OutlinePane, hidden: bool) !void {
        const tree_root = self.tree.tree.view.widget.view.domRoot() orelse return;
        var tree_style = tree_root.style();
        const wanted: ?ui.Display = if (hidden) .none else null;
        if (tree_style.display == wanted) return;
        tree_style.display = wanted;
        try tree_root.setStyle(tree_style);
    }

    fn clearMessageNode(self: *OutlinePane) void {
        const node = self.message_node orelse return;
        self.message_node = null;
        node.remove();
    }

    fn appendMessage(self: *OutlinePane, doc: *ui.Document, root: *ui.Node, width: usize, message: []const u8) !*ui.Node {
        _ = width;
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .padding = .{ .left = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = self.foreground(),
            .dim = true,
        });
        if (message.len > 0) _ = try node.appendChild(try doc.createText(message));
        _ = try root.appendChild(node);
        return node;
    }

    const OutlineDomTemplate = struct {
        surface: *ui.Node,
        indent: *ui.Node,
        twistie: *ui.Node,
        glyph: *ui.Node,
        label: *ui.Node,
        badge: *ui.Node,
    };

    fn outlineDomRenderer(self: *OutlinePane) list_mod.DomRenderer {
        return .{
            .context = self,
            .render_template = outlineDomTemplate,
            .render_element = outlineDomElement,
            .dispose_template = disposeOutlineTemplate,
        };
    }

    fn disposeOutlineTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *OutlineDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn outlineDomTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(OutlineDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try container.appendChild(try doc.createElement(.div));
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .padding = .{ .left = 2 },
            .overflow = .hidden,
        });
        const indent = try createDomRun(doc, surface);
        const twistie = try createDomRun(doc, surface);
        const glyph = try createDomRun(doc, surface);
        const label = try createDomRun(doc, surface);
        const badge = try createDomRun(doc, surface);
        try hideDomRun(indent);
        try hideDomRun(twistie);
        try hideDomRun(glyph);
        try hideDomRun(label);
        try hideDomRun(badge);
        template.* = .{
            .surface = surface,
            .indent = indent,
            .twistie = twistie,
            .glyph = glyph,
            .label = label,
            .badge = badge,
        };
        return @ptrCast(template);
    }

    fn outlineDomElement(
        context: *anyopaque,
        element: list_mod.Element,
        _: usize,
        template_ptr: *anyopaque,
        details: list_mod.DomRowDetails,
    ) anyerror!void {
        const self: *OutlinePane = @ptrCast(@alignCast(context));
        const template: *OutlineDomTemplate = @ptrCast(@alignCast(template_ptr));
        const node: *const OutlineTree.Node = @ptrCast(@alignCast(element));
        const item = node.element orelse return;
        const width = self.dom_width;
        if (width == 0) return;

        const paint = rowColors(self.theme, details.selected, details.selected and details.focused, details.hovered, details.find_match, details.find_current);
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .padding = .{ .left = 2 },
            .overflow = .hidden,
            .background = paint.bg,
            .color = paint.fg,
            .pointer = .pointer,
        });

        const tree_indent = self.tree.tree.view.options.indent;
        const indent_width = (node.depth -| 1) * tree_indent;
        if (indent_width > 0) {
            var indent_text: std.ArrayList(u8) = .empty;
            defer indent_text.deinit(self.allocator);
            try indent_text.ensureTotalCapacity(self.allocator, indent_width * 3);
            for (0..indent_width) |cell| {
                if (details.render_indent_guides and cell % tree_indent == 0) {
                    try indent_text.appendSlice(self.allocator, "\u{2502}");
                } else {
                    try indent_text.append(self.allocator, ' ');
                }
            }
            const indent_color = if (details.render_indent_guides) self.guideColor() else paint.fg;
            try setFlexRun(template.indent, indent_width, 0, indent_text.items, indent_color);
        } else {
            try hideDomRun(template.indent);
        }

        const twistie: []const u8 = if (node.collapsible)
            theme_colors_mod.treeTwistie(self.theme, !node.collapsed)
        else
            " ";
        try setFlexRun(template.twistie, 2, 0, twistie, paint.fg);

        const icon = languages.SymbolKinds.terminalIcon(item.symbol_kind orelse 0);
        const glyph = if (self.theme) |palette| palette.icon(icon) else icon.fallback;
        var glyph_color = paint.fg;
        if (self.theme) |palette| {
            if (languages.SymbolIconColors.foregroundForIcon(icon.theme_icon)) |color_id| {
                glyph_color = palette.colorOr(color_id, paint.fg);
            }
        }
        try setFlexRun(template.glyph, null, 1, glyph, glyph_color);

        try template.label.setStyle(.{
            .flex_grow = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .color = paint.fg,
        });
        try template.label.firstChild().?.setTextContent(item.label);

        if (item.marker_severity) |severity| {
            var buffer: [8]u8 = undefined;
            const badge = if (item.marker_count > 0)
                std.fmt.bufPrint(&buffer, "{d}", .{@min(item.marker_count, 9)}) catch "+"
            else
                "\u{25CF}";
            try template.badge.setStyle(.{
                .flex_shrink = 0,
                .padding = .{ .left = 1 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .color = self.markerColor(severity),
            });
            try template.badge.firstChild().?.setTextContent(badge);
        } else {
            try hideDomRun(template.badge);
        }
    }

    fn guideColor(self: *const OutlinePane) ui.Color {
        return if (self.theme) |theme|
            theme.color("tree.indentGuidesStroke", .{ 80, 80, 80 })
        else
            ui.Color{ .r = 80, .g = 80, .b = 80 };
    }

    fn markerColor(self: *const OutlinePane, severity: u32) ui.Color {
        if (severity == markerSeverity.Error) {
            return if (self.theme) |theme|
                theme.color("list.errorForeground", .{ 244, 135, 113 })
            else
                ui.Color{ .r = 244, .g = 135, .b = 113 };
        }
        return if (self.theme) |theme|
            theme.color("list.warningForeground", .{ 204, 167, 0 })
        else
            ui.Color{ .r = 204, .g = 167, .b = 0 };
    }

    pub fn handleBodyKey(self: *OutlinePane, event: *ui.KeyEvent) !bool {
        return self.handleKey(event);
    }

    pub fn onBodyMouse(self: *OutlinePane, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        return self.handleMouse(event, rect);
    }

    pub fn bodyPointer(self: *OutlinePane, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        _ = event;
        _ = rect;
        return if (self.hasHoveredRow()) .pointer else .default;
    }

    pub fn handleKey(self: *OutlinePane, event: *const ui.KeyEvent) !bool {
        if (self.tree.handleKey(event)) return true;
        switch (event.key) {
            .escape => {
                if (self.filter_text.items.len > 0) {
                    self.filter_text.clearRetainingCapacity();
                    try self.rebuildInput();
                } else {
                    if (self.services.layout) |layout| layout.focusPart(.editor);
                }
                return true;
            },
            .backspace => {
                if (self.filter_text.items.len > 0) {
                    _ = self.filter_text.pop();
                    try self.rebuildInput();
                }
                return true;
            },
            .char => |ch| {
                if (self.view_state.filter_on_type and !event.mods.ctrl and !event.mods.alt and ch >= 0x20 and ch != 0x7f) {
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(ch, &buf) catch 0;
                    if (len > 0) {
                        try self.filter_text.appendSlice(self.allocator, buf[0..len]);
                        try self.rebuildInput();
                    }
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    pub fn handleMouse(self: *OutlinePane, event: *const ui.MouseEvent, rect: ui.Rect) bool {
        const inside = event.x >= rect.x.snap() and event.x < rect.right().snap() and
            event.y >= rect.y.snap() and event.y < rect.bottom().snap();
        if (!inside) {
            self.tree.tree.view.clearHover();
            return false;
        }
        const handled = self.tree.handleMouse(event);
        if ((event.kind == .down or event.kind == .click) and handled) {
            const element = self.selectionElement() orelse return true;
            const node = self.selectionNode() orelse return true;
            const twistie_x = rect.x.snap() + 2 + (node.depth -| 1) * self.tree.tree.view.options.indent;
            const on_twistie = event.x == twistie_x or event.x == twistie_x + 1;
            if (node.collapsible and on_twistie) {
                _ = self.tree.tree.setCollapsed(element, !self.tree.tree.isCollapsed(element), false) catch {};
            } else {
                const preserve_focus = event.detail < 2;
                if (self.outline) |outline| {
                    outline.reveal(element.element, .{ .preserve_focus = preserve_focus, .select = false }) catch {};
                }
                if (!preserve_focus) if (self.services.layout) |layout| layout.focusPart(.editor);
            }
        }
        return true;
    }

    fn prepareElements(self: *OutlinePane, elements: []const TreeElement) ![]const *const TreeElement {
        return prepareElementsImpl(self, elements);
    }

    fn includeElement(self: *OutlinePane, element: *const TreeElement) bool {
        return includeElementImpl(self, element);
    }

    pub fn selectedIndex(self: *const OutlinePane) ?usize {
        const selected = self.selectionElement() orelse return null;
        for (0..self.tree.count()) |index| {
            const element = self.renderedElement(index) orelse continue;
            if (element == selected) return index;
        }
        return null;
    }

    fn selectionNode(self: *const OutlinePane) ?*OutlineTree.Node {
        return self.tree.tree.selection();
    }

    fn selectionElement(self: *const OutlinePane) ?*const TreeElement {
        const node = self.tree.tree.selection() orelse return null;
        return node.element;
    }

    fn renderedElement(self: *const OutlinePane, index: usize) ?*const TreeElement {
        const node = self.renderedNode(index) orelse return null;
        return node.element;
    }

    fn renderedNode(self: *const OutlinePane, index: usize) ?*OutlineTree.Node {
        if (index >= self.tree.tree.view.rendered.items.len) return null;
        return self.tree.tree.view.rendered.items[index];
    }

    fn setSelectionElement(self: *OutlinePane, element: *const TreeElement) void {
        const node = self.tree.tree.model.getNode(element) catch return;
        self.tree.tree.view.setSelectionNode(node);
    }

    pub fn rowCount(self: *const OutlinePane) usize {
        return self.tree.count();
    }

    pub fn rowLabel(self: *const OutlinePane, index: usize) ?[]const u8 {
        const element = self.renderedElement(index) orelse return null;
        return element.label;
    }

    pub fn rowDepth(self: *const OutlinePane, index: usize) ?usize {
        const node = self.renderedNode(index) orelse return null;
        return node.depth;
    }

    pub fn rowCollapsed(self: *const OutlinePane, index: usize) ?bool {
        const element = self.renderedElement(index) orelse return null;
        return self.tree.tree.isCollapsed(element);
    }

    pub fn selectRow(self: *OutlinePane, index: usize) void {
        const element = self.renderedElement(index) orelse return;
        self.setSelectionElement(element);
    }

    pub fn toggleRow(self: *OutlinePane, index: usize) !void {
        const element = self.renderedElement(index) orelse return;
        const collapsed = self.tree.tree.isCollapsed(element);
        _ = try self.tree.tree.setCollapsed(element, !collapsed, false);
    }

    fn background(self: *const OutlinePane) ui.Color {
        const palette = self.theme orelse return .{ .r = 30, .g = 30, .b = 33 };
        return palette.color("sideBar.background", .{ 30, 30, 33 });
    }

    fn foreground(self: *const OutlinePane) ui.Color {
        const palette = self.theme orelse return .{ .r = 204, .g = 204, .b = 204 };
        return palette.color("sidebar.foreground", .{ 204, 204, 204 });
    }
};

fn outlineHasChildren(_: *anyopaque, node: *const TreeElement) bool {
    return node.children.len > 0;
}

fn outlineGetChildren(context: *anyopaque, element: *const TreeElement) []const *const TreeElement {
    const self: *OutlinePane = @ptrCast(@alignCast(context));
    return self.prepareElements(element.children) catch &.{};
}

fn prepareElementsImpl(self: *OutlinePane, elements: []const TreeElement) ![]const *const TreeElement {
    const arena = self.tree_arena.allocator();
    const pointers = try arena.alloc(*const TreeElement, elements.len);
    for (elements, 0..) |*element, index| pointers[index] = element;
    if (self.outline) |outline| {
        if (outline.config.comparator) |_| {
            const context = SortContext{ .pane = self, .order = self.view_state.sort_by };
            support_sort.stable(*const TreeElement, pointers, context, struct {
                fn lessThan(ctx: SortContext, a: *const TreeElement, b: *const TreeElement) bool {
                    const comparator = ctx.pane.outline.?.config.comparator.?;
                    const order = switch (ctx.order) {
                        .ByPosition => comparator.compare_by_position(comparator.context, @ptrCast(a.element), @ptrCast(b.element)),
                        .ByName => comparator.compare_by_name(comparator.context, @ptrCast(a.element), @ptrCast(b.element)),
                        .ByKind => comparator.compare_by_type(comparator.context, @ptrCast(a.element), @ptrCast(b.element)),
                    };
                    return order == .lt;
                }
            }.lessThan);
        }
    }
    if (self.filter_text.items.len == 0) return pointers;
    var result: std.ArrayList(*const TreeElement) = .empty;
    for (pointers) |element| {
        if (self.includeElement(element)) result.append(arena, element) catch continue;
    }
    return result.toOwnedSlice(arena);
}

fn includeElementImpl(self: *OutlinePane, element: *const TreeElement) bool {
    if (matchesFilter(self.filter_text.items, element.label)) return true;
    for (element.children) |*child| {
        if (self.includeElement(child)) return true;
    }
    return false;
}

fn activate(context: ?*anyopaque, element: *const TreeElement) void {
    const self: *OutlinePane = @ptrCast(@alignCast(context orelse return));
    const outline = self.outline orelse return;
    outline.reveal(element.element, .{ .select = false }) catch {};
    if (self.services.layout) |layout| layout.focusPart(.editor);
}

const OutlineRowColors = struct {
    fg: ui.Color,
    bg: ui.Color,
};

fn rowColors(
    theme: ?*const theme_colors_mod.ThemeColors,
    selected: bool,
    focused_selection: bool,
    hovered: bool,
    find_match: bool,
    find_current: bool,
) OutlineRowColors {
    var bg = if (theme) |palette| palette.color("sideBar.background", .{ 30, 30, 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
    var fg = if (theme) |palette| palette.color("sideBar.foreground", .{ 204, 204, 204 }) else ui.Color{ .r = 204, .g = 204, .b = 204 };
    if (selected) {
        if (focused_selection) {
            bg = if (theme) |palette| palette.color("list.activeSelectionBackground", .{ 4, 57, 94 }) else ui.Color{ .r = 4, .g = 57, .b = 94 };
            fg = .{ .r = 255, .g = 255, .b = 255 };
        } else {
            bg = if (theme) |palette| palette.color("list.inactiveSelectionBackground", .{ 55, 55, 61 }) else ui.Color{ .r = 55, .g = 55, .b = 61 };
        }
    } else if (hovered) {
        bg = if (theme) |palette| palette.color("list.hoverBackground", .{ 42, 45, 46 }) else ui.Color{ .r = 42, .g = 45, .b = 46 };
        fg = if (theme) |palette| palette.color("list.hoverForeground", .{ 255, 255, 255 }) else ui.Color{ .r = 255, .g = 255, .b = 255 };
    }
    if (find_match) {
        const color_key = if (find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground";
        bg = if (theme) |palette| palette.color(color_key, .{ 63, 56, 24 }) else ui.Color{ .r = 63, .g = 56, .b = 24 };
    }
    return .{ .fg = fg, .bg = bg };
}

/// Appends one positioned text run. Truncation is computed by the caller (the
/// DOM clips, but the cell painter appends an ellipsis at the last fitting
/// cell), and the text node carries the paint style so the run composes over
/// the row background when no background is passed.
fn createDomRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn hideDomRun(span: *ui.Node) !void {
    try span.setStyle(.{ .display = .none });
}

fn setFlexRun(span: *ui.Node, width: ?usize, pad_right: usize, text: []const u8, color: ui.Color) !void {
    if (text.len == 0) return hideDomRun(span);
    try span.setStyle(.{
        .flex_shrink = 0,
        .width = if (width) |w| .{ .cells = @floatFromInt(w) } else null,
        .padding = if (pad_right > 0) .{ .right = @floatFromInt(pad_right) } else null,
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .color = color,
    });
    try span.firstChild().?.setTextContent(text);
}

fn matchesFilter(filter: []const u8, label: []const u8) bool {
    if (filter.len == 0) return true;
    if (filter.len > label.len) return false;
    var index: usize = 0;
    while (index + filter.len <= label.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(filter, label[index .. index + filter.len])) return true;
    }
    return false;
}

fn findElementInTree(roots: []const TreeElement, element: *anyopaque) ?TreeElement {
    for (roots) |root| {
        if (root.element == element) return root;
        if (findElementInTree(root.children, element)) |found| return found;
    }
    return null;
}

fn findTreeElementById(roots: []const TreeElement, id: []const u8) ?*const TreeElement {
    for (roots) |*root| {
        if (std.mem.eql(u8, root.id, id)) return root;
        if (findTreeElementById(root.children, id)) |found| return found;
    }
    return null;
}

fn outlinePath(allocator: Allocator, roots: []const TreeElement, id: []const u8) ![]const *const TreeElement {
    var path: std.ArrayList(*const TreeElement) = .empty;
    errdefer path.deinit(allocator);
    for (roots) |*root| {
        if (try appendPath(allocator, &path, root, id)) return path.toOwnedSlice(allocator);
    }
    return path.toOwnedSlice(allocator);
}

fn appendPath(allocator: std.mem.Allocator, path: *std.ArrayList(*const TreeElement), element: *const TreeElement, id: []const u8) !bool {
    try path.append(allocator, element);
    if (std.mem.eql(u8, element.id, id)) return true;
    for (element.children) |*child| {
        if (try appendPath(allocator, path, child, id)) return true;
    }
    _ = path.pop();
    return false;
}

test "OutlinePane: detach on control disposal even without an active editor event" {
    const allocator = std.testing.allocator;
    var service = OutlineService.init(allocator);
    defer service.deinit();
    const pane = try OutlinePane.init(allocator, .{}, service.interface());
    defer pane.deinit();

    {
        const second = try Editor.createFromText(allocator, std.testing.io, "second", "second.ts", 40, 8);
        defer allocator.destroy(second);
        defer second.deinit();
        {
            const first = try Editor.createFromText(allocator, std.testing.io, "first", "first.ts", 40, 8);
            defer allocator.destroy(first);
            defer first.deinit();
            try pane.setEditor(first);
            try pane.setEditor(second);
        }
        try std.testing.expect(pane.editor == second);
    }
    try std.testing.expect(pane.editor == null and pane.editor_dispose == null);
}

test "OutlinePane: tree rows, collapsing, filtering and sorting" {
    const allocator = std.testing.allocator;
    const Fixture = struct {
        const leaf_a = TreeElement{ .element = @ptrFromInt(0x10), .label = "zeta", .symbol_kind = 12, .id = "a" };
        const leaf_b = TreeElement{ .element = @ptrFromInt(0x20), .label = "alpha", .symbol_kind = 6, .id = "b" };
        const children = [_]TreeElement{ leaf_a, leaf_b };
        const root = TreeElement{
            .element = @ptrFromInt(0x30),
            .label = "Root",
            .symbol_kind = 5,
            .id = "root",
            .collapsible = true,
            .children = children[0..],
        };
        const roots = [_]TreeElement{root};

        fn getRoots(_: *anyopaque) []const TreeElement {
            return &roots;
        }
        fn comparePosition(_: *anyopaque, a: *anyopaque, b: *anyopaque) std.math.Order {
            return if (@intFromPtr(a) < @intFromPtr(b)) .lt else .gt;
        }
        fn compareType(_: *anyopaque, a: *anyopaque, b: *anyopaque) std.math.Order {
            _ = a;
            _ = b;
            return .eq;
        }
        fn compareName(_: *anyopaque, a: *anyopaque, b: *anyopaque) std.math.Order {
            const left = if (@intFromPtr(a) == 0x10) "zeta" else if (@intFromPtr(a) == 0x20) "alpha" else "Root";
            const right = if (@intFromPtr(b) == 0x10) "zeta" else if (@intFromPtr(b) == 0x20) "alpha" else "Root";
            return std.mem.order(u8, left, right);
        }
        fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {}
        fn dispose(_: *anyopaque) void {}
    };
    var service = OutlineService.init(allocator);
    defer service.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 20, .rows = 5 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const pane = try OutlinePane.init(allocator, .{}, service.interface());
    defer pane.deinit();

    var fake_outline = IOutline{
        .context = @ptrCast(&service),
        .uri = null,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&service), .get_breadcrumb_elements = fakeBreadcrumbs },
            .tree_data_source = .{ .context = @ptrCast(&service), .get_roots = Fixture.getRoots },
            .comparator = .{
                .context = @ptrCast(&service),
                .compare_by_position = Fixture.comparePosition,
                .compare_by_type = Fixture.compareType,
                .compare_by_name = Fixture.compareName,
            },
        },
        .revealFn = Fixture.reveal,
        .disposeFn = Fixture.dispose,
    };
    pane.outline = &fake_outline;
    try pane.rebuildInput();
    try std.testing.expectEqual(@as(usize, 3), pane.rowCount());
    try std.testing.expectEqualStrings("Root", pane.rowLabel(0).?);
    try std.testing.expectEqual(@as(usize, 2), pane.rowDepth(1).?);
    try std.testing.expectEqualStrings("zeta", pane.rowLabel(1).?);

    // Indent guides sit under the parent's twistie column: the child row has
    // a guide at the second cell, matching the Explorer renderer.
    pane.tree.tree.view.options.render_indent_guides = .always;
    try pane.body.mount(parent);
    try pane.render(ui.Rect.fromFloats(0, 0, 20, 5), true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(@as(u32, 0x2502), ui_window.grid().cluster[ui_window.grid().index(2, 1)]);
    try std.testing.expect(ui_window.grid().cluster[ui_window.grid().index(1, 1)] != 0x2502);
    const child_text = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(child_text);
    try std.testing.expect(std.mem.indexOf(u8, child_text, "zeta") != null);

    // The visible window is a DOM row per rendered node under the scroll
    // view's content; only the three visible rows are materialized.
    const doc = parent.ownerDocument();
    try std.testing.expectEqual(@as(usize, 20), doc.cols);
    try std.testing.expectEqual(@as(usize, 5), doc.rows);
    const body_text = try doc.root.?.textContentAlloc(allocator);
    defer allocator.free(body_text);
    try std.testing.expect(std.mem.indexOf(u8, body_text, "Root") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_text, "zeta") != null);
    const host_root = pane.body.element.?.firstChild().?;
    const scroll_root = host_root.firstChild().?;
    const content = scroll_root.firstChild().?.firstChild().?;
    var visible_rows: usize = 0;
    var rows = ui.dom.children(content);
    while (rows.next()) |row| {
        try std.testing.expectEqual(ui.Position.absolute, row.style().position.?);
        try std.testing.expectEqual(@as(f64, 1), row.style().height.?.cells);
        visible_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), visible_rows);

    // Hover repaints the row with the list hover background and the row node
    // reports the clickable pointer shape through the surface hit test.
    try std.testing.expect(pane.handleMouse(&.{ .kind = .move, .x = 4, .y = 1, .button = .left }, ui.Rect.fromFloats(0, 0, 20, 5)));
    try pane.render(ui.Rect.fromFloats(0, 0, 20, 5), true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), ui_window.grid().bg[ui_window.grid().index(6, 1)]);
    try std.testing.expectEqual(ui.Pointer.pointer, (try ui_window.pointerAt(6, 1)).?);

    try pane.toggleRow(0);
    try std.testing.expectEqual(@as(usize, 1), pane.rowCount());
    try std.testing.expect(pane.rowCollapsed(0).?);
    try std.testing.expect(pane.isAllCollapsed());
    pane.expandAll();
    try std.testing.expectEqual(@as(usize, 3), pane.rowCount());

    try pane.setSortBy(.ByName);
    try std.testing.expectEqualStrings("alpha", pane.rowLabel(1).?);
    try std.testing.expectEqualStrings("zeta", pane.rowLabel(2).?);

    try pane.filter_text.appendSlice(pane.allocator, "zet");
    try pane.rebuildInput();
    try std.testing.expectEqual(@as(usize, 2), pane.rowCount());
    try std.testing.expectEqualStrings("Root", pane.rowLabel(0).?);
    try std.testing.expectEqualStrings("zeta", pane.rowLabel(1).?);

    // A row that cannot fit its label keeps the full text in the DOM and clips
    // with the shared text ellipsis at the row edge.
    try ui_window.resize(10, 5);
    try pane.render(ui.Rect.fromFloats(0, 0, 10, 5), true);
    try ui_window.paintFrame();
    const narrow_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(narrow_row);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "\u{2026}") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow_row, "zeta") == null);

    // Showing the pane message hides the retained tree DOM, like upstream's
    // `.outline-pane.message .outline-tree { display: none }`. Removing the
    // row-host root instead leaves stale host/row pointers that a later layout
    // rebuild frees and the next frame removes again.
    const list_view = &pane.tree.tree.view.widget.view;
    const tree_root = list_view.domRoot().?;
    pane.message = "No symbols found in the active document.";
    try pane.render(ui.Rect.fromFloats(0, 0, 10, 5), true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(tree_root, list_view.domRoot().?);
    try std.testing.expectEqual(@as(?ui.Display, .none), tree_root.style().display);
    // The clipped message ends in the shared text ellipsis, and the ellipsis
    // inherits the message's dim text style instead of the pane's foreground.
    const message_grid = ui_window.grid();
    const message_row = try message_grid.rowText(allocator, 0);
    defer allocator.free(message_row);
    try std.testing.expect(std.mem.indexOf(u8, message_row, "\u{2026}") != null);
    var ellipsis_col: ?usize = null;
    for (0..10) |col| {
        if (message_grid.cluster[message_grid.index(col, 0)] == 0x2026) {
            ellipsis_col = col;
            break;
        }
    }
    const ellipsis_index = message_grid.index(ellipsis_col orelse return error.MissingEllipsis, 0);
    const text_index = message_grid.index(1, 0);
    try std.testing.expectEqual(message_grid.fg[text_index], message_grid.fg[ellipsis_index]);
    try std.testing.expectEqual(
        message_grid.attrs[text_index] & ui.cell.Attr.dim,
        message_grid.attrs[ellipsis_index] & ui.cell.Attr.dim,
    );
    try std.testing.expect((message_grid.attrs[ellipsis_index] & ui.cell.Attr.dim) != 0);
    try pane.render(ui.Rect.fromFloats(0, 0, 10, 5), true);
    try ui_window.paintFrame();

    // Returning to symbol rows shows the same retained host and tree again.
    pane.message = null;
    try ui_window.resize(20, 5);
    try pane.render(ui.Rect.fromFloats(0, 0, 20, 5), true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(tree_root, list_view.domRoot().?);
    try std.testing.expect(tree_root.style().display != .none);
    const restored_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(restored_row);
    try std.testing.expect(std.mem.indexOf(u8, restored_row, "zeta") != null);

    pane.outline = null;
}

test "OutlinePane: symbol kind icons use their symbol colors" {
    const allocator = std.testing.allocator;
    const color_utils = @import("../../../../platform/theme/common/colorUtils.zig");
    const color_theme = @import("../../../services/themes/common/colorThemeData.zig");
    const symbol_icons = @import("../../../../editor/contrib/symbolIcons/browser/symbolIcons.zig");

    const Fixture = struct {
        const labels = [_][]const u8{ "class", "method", "field", "property" };
        const kinds = [_]u32{ 4, 5, 7, 6 };
        var nodes: [4]u8 = .{ 1, 2, 3, 4 };
        var elements: [4]TreeElement = undefined;

        fn getRoots(_: *anyopaque) []const TreeElement {
            return elements[0..];
        }
        fn breadcrumbs(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
            return &.{};
        }
        fn reveal(_: *anyopaque, _: *anyopaque, _: outline_mod.RevealOptions) !void {}
        fn dispose(_: *anyopaque) void {}
    };
    for (Fixture.labels, Fixture.kinds, 0..) |label, kind, index| {
        Fixture.elements[index] = .{
            .element = @ptrCast(&Fixture.nodes[index]),
            .label = label,
            .symbol_kind = kind,
            .id = label,
        };
    }

    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    try symbol_icons.register(&registry);
    _ = try registry.registerColor("foreground", .{
        .dark = .{ .string = "#CCCCCC" },
        .light = .{ .string = "#616161" },
        .hc_dark = .{ .string = "#FFFFFF" },
        .hc_light = .{ .string = "#292929" },
    }, null, "Overall foreground color", false);
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "editor.background", "#1e1e1e" },
        .{ "editor.foreground", "#cccccc" },
        .{ "sideBar.background", "#181818" },
        .{ "sideBar.foreground", "#cccccc" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    var service = OutlineService.init(allocator);
    defer service.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 24, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const pane = try OutlinePane.init(allocator, .{}, service.interface());
    defer pane.deinit();
    pane.setThemeColors(&palette);

    var fake_outline = IOutline{
        .context = @ptrCast(&service),
        .uri = null,
        .outline_kind = "test",
        .config = .{
            .breadcrumbs_data_source = .{ .context = @ptrCast(&service), .get_breadcrumb_elements = Fixture.breadcrumbs },
            .tree_data_source = .{ .context = @ptrCast(&service), .get_roots = Fixture.getRoots },
        },
        .revealFn = Fixture.reveal,
        .disposeFn = Fixture.dispose,
    };
    pane.outline = &fake_outline;
    try pane.rebuildInput();
    try pane.body.mount(parent);
    try pane.render(ui.Rect.fromFloats(0, 0, 24, 6), true);
    try ui_window.paintFrame();

    const expected_colors = [_]ui.Color{
        .{ .r = 0xEE, .g = 0x9D, .b = 0x28 }, // class
        .{ .r = 0xB1, .g = 0x80, .b = 0xD7 }, // method
        .{ .r = 0x75, .g = 0xBE, .b = 0xFF }, // field
        .{ .r = 0xCC, .g = 0xCC, .b = 0xCC }, // property (foreground alias)
    };
    const glyphs = [_]u32{ 0x25C7, 0x192, 0xB7, 0xB7 };
    const grid = ui_window.grid();
    for (expected_colors, glyphs, 0..) |expected, glyph, row| {
        var found = false;
        for (0..24) |col| {
            const index = grid.index(col, row);
            if (grid.cluster[index] != glyph) continue;
            try std.testing.expectEqual(ui.cell.packColor(expected), grid.fg[index]);
            found = true;
            break;
        }
        try std.testing.expect(found);
    }

    // A later theme, including a user override, repaints the same rows with
    // its own symbol colors.
    const light_theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-light", &.{
        .{ "editor.background", "#ffffff" },
        .{ "editor.foreground", "#333333" },
        .{ "sideBar.background", "#f3f3f3" },
        .{ "sideBar.foreground", "#616161" },
        .{ "symbolIcon.classForeground", "#123456" },
    });
    defer light_theme.deinit();
    const light_palette = theme_colors_mod.ThemeColors.init(light_theme);
    pane.setThemeColors(&light_palette);
    try pane.render(ui.Rect.fromFloats(0, 0, 24, 6), true);
    try ui_window.paintFrame();
    const light_grid = ui_window.grid();
    var found_override = false;
    for (0..24) |col| {
        const index = light_grid.index(col, 0);
        if (light_grid.cluster[index] != glyphs[0]) continue;
        try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }), light_grid.fg[index]);
        found_override = true;
        break;
    }
    try std.testing.expect(found_override);
    // The light theme's registered defaults apply to the other kinds.
    try std.testing.expectEqual(ui.Color{ .r = 0x65, .g = 0x2D, .b = 0x90 }, light_palette.color(symbol_icons.method_foreground, .{ 0, 0, 0 }));
    try std.testing.expectEqual(ui.Color{ .r = 0x00, .g = 0x7A, .b = 0xCC }, light_palette.color(symbol_icons.field_foreground, .{ 0, 0, 0 }));

    pane.outline = null;
}

fn fakeBreadcrumbs(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
    return &.{};
}

/// Own the lazy pane and its visibility subscriptions independently of
/// whichever container currently presents the Outline descriptor.
pub const OutlineView = struct {
    const Pane = @import("../../../browser/parts/views/viewPaneContainer.zig").Pane;
    const Menu = @import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
    allocator: Allocator,
    view: ?*OutlinePane = null,
    services: Services,
    outlines: outline_mod.OutlineServiceRef,
    editors: *const editor_service.IEditorService,
    lists: *list_service.ListService,
    palette: *const ?*theme_colors_mod.ThemeColors,
    color_changes: *theme_colors_mod.ColorChanges,
    cell_borders: *const bool,

    fn ensureView(self: *@This()) !*OutlinePane {
        if (self.view) |view| return view;
        const view = try OutlinePane.init(self.allocator, self.services, (try self.outlines.get()).*);
        errdefer view.deinit();
        try view.registerList(self.lists);
        view.color_listener = try theme_colors_mod.bind(self.color_changes, self.palette.*, view);
        view.setBorderRendering(self.cell_borders.*);
        self.view = view;
        return view;
    }

    pub fn deinit(self: *@This()) void {
        if (self.view) |view| view.deinit();
        self.view = null;
    }

    const Input = Pane.Input(OutlinePane, get);
    fn get(context: *anyopaque) ?*OutlinePane {
        return fromContext(context).view;
    }

    fn fromContext(context: *anyopaque) *@This() {
        return @ptrCast(@alignCast(context));
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        if (fromContext(context).services.menus) |menus| menus.runTitleAction(id, null);
    }

    pub fn pane(self: *@This()) Pane {
        return .{
            .run_title_action = runTitleAction,
            .id = "outline",
            .title = "Outline",
            .context = self,
            .mount = outlinePaneMount,
            .render_body = outlinePaneRenderBody,
            .get_view = Input.getView,
            .handle_key = Input.key,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const host = fromContext(context);
                    if (host.view) |mounted| mounted.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = Input.mouse,
            .pointer_at = Input.pointer,
            .clear_hover = Input.clear,
            .title_actions = outlinePaneTitleActions,
            .overflow_action_id = OutlinePane.more_actions_id,
            .set_visible = outlinePaneViewVisible,
            .set_body_visible = outlinePaneBodyVisible,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *@import("../../../../platform/actions/common/menuService.zig").MenuService, keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContext) !void {
                    const host = fromContext(context);
                    if (host.view) |view| try @import("outlineActions.zig").appendSecondary(menu, service, keys, &view.view_state);
                }
            }.run,
        };
    }
    fn outlinePaneMount(context: *anyopaque, parent: *ui.Node) !void {
        const self = fromContext(context);
        if (self.view) |view| try view.body.mount(parent);
    }

    fn outlinePaneRenderBody(context: *anyopaque, rect: ui.Rect, focused: bool) !void {
        const self = fromContext(context);
        if (self.view) |view| try view.render(rect, focused);
    }

    fn outlinePaneTitleActions(context: *anyopaque) []const views.TitleAction {
        const self = fromContext(context);
        if (self.view) |view| return view.titleActions();
        return OutlinePane.empty_title_actions;
    }

    fn outlinePaneViewVisible(context: *anyopaque, visible: bool) void {
        if (!visible) return;
        const self = fromContext(context);
        _ = self.ensureView() catch return;
    }

    fn outlinePaneBodyVisible(context: *anyopaque, visible: bool) void {
        const self = fromContext(context);
        const view = if (visible) self.ensureView() catch return else self.view orelse return;
        view.setBodyVisible(visible, self.editors.*) catch {};
    }
};
