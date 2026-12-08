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
// Terminal adaptations (documented in README/docs/terminal-ui.md): there is no
// workspace view-state storage, so tree state is not persisted; the find
// widget's separate input row is replaced by typed filter text in the pane; and
// `Loading document symbols...` is not shown because outline creation is
// synchronous. Filtering and sorting are applied by the ported tree's data
// source.

const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const languages = @import("../../../../editor/common/languages.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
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
const domViewSurface = @import("../../../../base/browser/ui/domViewSurface.zig");
const view_state_mod = @import("./outline.zig");
const OutlineViewState = view_state_mod.OutlineViewState;
const OutlineSortOrder = view_state_mod.OutlineSortOrder;
const goto_symbol = @import("../../codeEditor/browser/quickaccess/gotoSymbolQuickAccess.zig");
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const view_events = @import("../../../../editor/common/viewEvents.zig");
const view_handler_mod = @import("../../../../editor/common/viewEventHandler.zig");
const ViewEventHandler = view_handler_mod.ViewEventHandler;
const markerSeverity = @import("../../../../platform/markers/common/markers.zig").MarkerSeverity;

pub const Host = struct {
    context: *anyopaque,
    active_editor: *const fn (context: *anyopaque) ?OutlineEditor,
    active_resource: *const fn (context: *anyopaque) ?[]const u8,
    current_position: *const fn (context: *anyopaque) ?@import("../../../../editor/common/core/position.zig").Position,
    request_render: *const fn (context: *anyopaque) void,
    title_actions_changed: ?*const fn (context: *anyopaque) void = null,
    focus_editor: *const fn (context: *anyopaque) void,
    is_symbol_visible: *const fn (context: *anyopaque, kind: u32) bool,
};

const SortContext = struct {
    pane: *OutlinePane,
    order: OutlineSortOrder,
};

const OutlineTree = data_tree_mod.DataTree(*const TreeElement);

const list_service = @import("../../../../platform/list/browser/listService.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;

pub const OutlinePane = struct {
    pub const ID = @import("outline.zig").outline_id;
    allocator: Allocator,
    host: Host,
    outline_service: *OutlineService,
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
    active_editor_listener: ?SignalSubscription = null,
    visible_editor_listener: ?SignalSubscription = null,
    outline_service_listener: ?SignalSubscription = null,
    marker_service: ?*MarkerService = null,
    marker_listener: ?SignalSubscription = null,
    view_handler: ViewEventHandler = .{},
    handler_attached: bool = false,
    filter_text: std.ArrayList(u8),
    message: ?[]const u8 = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    focused: bool = false,
    list_focus: list_service.ListFocus,
    border: bool = false,
    /// Retained DOM surface for the visible tree rows. The tree keeps the row
    /// model, range map and input; this only replaces cell-row painting.
    dom_body: ?domViewSurface.BodySurface = null,
    list_scroll_view: ui.ScrollView = undefined,
    action_buf: [2]views.TitleAction = undefined,

    pub fn init(
        allocator: Allocator,
        host: Host,
        outline_service: *OutlineService,
    ) !*OutlinePane {
        const self = try allocator.create(OutlinePane);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .host = host,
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
        self.root = .{ .element = @ptrCast(self), .label = "" };
        self.tree = try OutlineTree.init(allocator, "OutlinePane", .{
            .context = @ptrCast(self),
            .render = skipCellRow,
        }, .{
            .context = @ptrCast(self),
            .get_children = outlineGetChildren,
            .has_children = outlineHasChildren,
        }, false, .{
            .indent = 2,
        });
        self.tree.tree.view.setActivateHandler(self, activate);
        return self;
    }

    pub fn deinit(self: *OutlinePane) void {
        self.detachBodyListeners();
        self.list_focus.deinit();
        self.detachEditor();
        self.disposeOutline();
        self.tree.deinit();
        if (self.dom_body) |*body| body.deinit();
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
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .type_navigation = .{
                .context = self,
                .count = typeNavigationCount,
                .label = typeNavigationLabel,
                .selected_index = typeNavigationSelected,
                .select_index = typeNavigationSelect,
            },
        });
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
        self.setFocused(true);
        defer self.setFocused(self.list_focus.focused);
        _ = try self.handleKey(&.{ .key = operation.key() });
    }

    pub fn setFocused(self: *OutlinePane, focused: bool) void {
        self.focused = focused;
        self.tree.setFocus(focused);
        if (!focused) self.tree.tree.view.clearHover();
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
        self.active_editor_listener = try editors.on_did_active_editor_change.listenSignal(self, handleEditorChanged);
        self.visible_editor_listener = try editors.on_did_visible_editors_change.listenSignal(self, handleEditorChanged);
        self.outline_service_listener = try self.outline_service.on_did_change.listenSignal(self, handleOutlineServiceChanged);
        if (self.marker_service) |markers| self.marker_listener = try markers.on_marker_changed.listenSignal(self, handleOutlineServiceChanged);
        try self.handleEditorChanged();
        if (self.editor == null) try self.refresh();
    }

    pub fn attachMarkerService(self: *OutlinePane, service: ?*MarkerService) !void {
        if (self.marker_listener) |listener| listener.dispose();
        self.marker_listener = null;
        self.marker_service = service;
        if (self.body_visible) if (service) |markers| {
            self.marker_listener = try markers.on_marker_changed.listenSignal(self, handleOutlineServiceChanged);
        };
    }

    fn detachBodyListeners(self: *OutlinePane) void {
        if (self.active_editor_listener) |listener| listener.dispose();
        if (self.visible_editor_listener) |listener| listener.dispose();
        if (self.outline_service_listener) |listener| listener.dispose();
        if (self.marker_listener) |listener| listener.dispose();
        self.active_editor_listener = null;
        self.visible_editor_listener = null;
        self.outline_service_listener = null;
        self.marker_listener = null;
    }

    fn handleEditorChanged(self: *OutlinePane) !void {
        const pane = self.host.active_editor(self.host.context);
        try self.setEditor(if (pane) |value| value.control else null);
        self.host.request_render(self.host.context);
    }

    fn handleOutlineServiceChanged(self: *OutlinePane) !void {
        const previous = self.editor;
        try self.handleEditorChanged();
        if (self.editor == previous) try self.refresh();
        self.host.request_render(self.host.context);
    }

    /// A disposed native editor cannot retain view-event listeners, even if
    /// its group is being merged without changing the logical active input.
    pub fn detachDisposedEditor(self: *OutlinePane, editor: *Editor) void {
        if (self.editor != editor) return;
        self.detachEditor();
        self.disposeOutline();
    }

    /// Rebinds the pane in response to the active/mounted-editor event;
    /// the editor's view events then drive cursor
    /// following and content rebuilds.
    pub fn setEditor(self: *OutlinePane, editor: ?*Editor) !void {
        if (self.editor == editor) return;
        self.detachEditor();
        self.editor = editor;
        if (editor) |value| {
            value.addViewEventHandler(&self.view_handler);
            self.handler_attached = true;
        }
        try self.refresh();
    }

    fn detachEditor(self: *OutlinePane) void {
        if (self.handler_attached) {
            if (self.editor) |editor| editor.removeViewEventHandler(&self.view_handler);
        }
        self.handler_attached = false;
        self.editor = null;
    }

    /// Recreates the outline for the current editor, matching upstream's
    /// `createOutline` hand-off; provider results arrive through onDidChange.
    pub fn refresh(self: *OutlinePane) !void {
        self.disposeOutline();
        self.message = null;

        const editor = self.host.active_editor(self.host.context);
        if (editor == null or self.editor == null) {
            self.message = "The active editor cannot provide outline information.";
            try self.rebuildInput();
            return;
        }
        if (!self.outline_service.canCreateOutline(editor.?)) {
            self.message = "The active editor cannot provide outline information.";
            try self.rebuildInput();
            return;
        }

        const outline = self.outline_service.createOutline(editor.?, .OutlinePane) catch null;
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
        self.host.request_render(self.host.context);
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
        if (changed) self.host.request_render(self.host.context);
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
        self.host.request_render(self.host.context);
        return true;
    }

    pub fn setFollowCursor(self: *OutlinePane, value: bool) !void {
        try self.view_state.setFollowCursor(value);
        if (value) _ = self.revealActiveElement();
        if (self.host.title_actions_changed) |changed| changed(self.host.context);
        self.host.request_render(self.host.context);
    }

    pub fn setFilterOnType(self: *OutlinePane, value: bool) !void {
        try self.view_state.setFilterOnType(value);
        if (!value) {
            self.filter_text.clearRetainingCapacity();
            try self.rebuildInput();
        }
        if (self.host.title_actions_changed) |changed| changed(self.host.context);
        self.host.request_render(self.host.context);
    }

    pub fn setSortBy(self: *OutlinePane, order: OutlineSortOrder) !void {
        try self.view_state.setSortBy(order);
        try self.rebuildInput();
        if (self.host.title_actions_changed) |changed| changed(self.host.context);
        self.host.request_render(self.host.context);
    }

    pub fn collapseAll(self: *OutlinePane) void {
        _ = self.tree.tree.setCollapsed(null, true, true) catch {};
        if (self.host.title_actions_changed) |changed| changed(self.host.context);
        self.host.request_render(self.host.context);
    }

    pub fn expandAll(self: *OutlinePane) void {
        _ = self.tree.tree.setCollapsed(null, false, true) catch {};
        if (self.host.title_actions_changed) |changed| changed(self.host.context);
        self.host.request_render(self.host.context);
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

    pub fn render(self: *OutlinePane, grid: *ui.CellGrid, rect: ui.Rect, focused: bool) !void {
        self.setFocused(focused);
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        try self.renderDomBody(grid, x, y, width, height, rect);
    }

    fn bodySurface(self: *OutlinePane) *domViewSurface.BodySurface {
        if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    /// Builds the visible row window as absolute `ui` nodes under a
    /// `ScrollView`, paints the surface and blits it into the host grid.
    /// Selection, hover, indent guides and sticky rows come from the tree;
    /// this method only replaces the cell-row painter.
    fn renderDomBody(
        self: *OutlinePane,
        grid: *ui.CellGrid,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        rect: ui.Rect,
    ) !void {
        const background_color = self.background();
        const doc = (try self.bodySurface().begin(width, height, background_color)) orelse return;
        const root = doc.root.?;

        if (self.message) |message| {
            try self.appendMessage(doc, root, width, message);
            try self.bodySurface().finish(grid, x, y, width, height);
            return;
        }
        const total = self.tree.count();
        if (total == 0) {
            try self.appendMessage(doc, root, width, "No symbols found in the active document.");
            try self.bodySurface().finish(grid, x, y, width, height);
            return;
        }

        self.tree.tree.view.prepareRender(rect);
        const view = self.tree.tree.view;
        const viewport = &view.widget.view;
        try self.list_scroll_view.init(doc, root, .{
            .width = width,
            .height = height,
            .content_height = total,
            .initial_scroll = @min(ui.cell.snap(viewport.scroll_top), total),
            .scrollbar = false,
            .background = background_color,
        });
        const content_width = self.list_scroll_view.viewportWidth();
        const start = self.list_scroll_view.scrollTop();
        const end = @min(start + height, total);
        const selected = view.widget.selection();
        const hovered = viewport.hovered;
        const guides = switch (view.options.render_indent_guides) {
            .none => false,
            .always => true,
            .on_hover => viewport.mouse_inside,
        };
        var index = start;
        while (index < end) : (index += 1) {
            if (index >= view.rendered.items.len) break;
            const node = view.rendered.items[index];
            const row_selected = selected != null and selected.? == index;
            try self.appendTreeRow(doc, self.list_scroll_view.contentNode(), node, content_width, index, 1, .{
                .selected = row_selected,
                .focused_selection = row_selected and viewport.focused,
                .hovered = hovered != null and hovered.? == index,
                .render_indent_guides = guides,
            });
        }

        try self.appendStickyRows(doc, root, content_width, height);

        try self.bodySurface().finish(grid, x, y, width, height);
    }

    const TreeRowDetails = struct {
        selected: bool = false,
        focused_selection: bool = false,
        hovered: bool = false,
        render_indent_guides: bool = false,
    };

    fn appendMessage(self: *OutlinePane, doc: *ui.Document, root: *ui.Node, width: usize, message: []const u8) !void {
        const max_width = width -| 1;
        const fitted = try fitText(self.allocator, message, max_width, true);
        defer self.allocator.free(fitted);
        try appendCellText(doc, root, 1, 0, max_width, fitted, self.foreground(), false, true, null);
    }

    /// Port of the terminal list-row painter as DOM nodes: prefix padding,
    /// indent guides, twistie, symbol glyph, label and the right-aligned marker
    /// badge, all at absolute cell coordinates.
    fn appendTreeRow(
        self: *OutlinePane,
        doc: *ui.Document,
        parent: *ui.Node,
        node: *const OutlineTree.Node,
        width: usize,
        top: usize,
        height: usize,
        details: TreeRowDetails,
    ) !void {
        const item = node.element orelse return;
        if (width == 0 or height == 0) return;
        const paint = rowColors(self.theme, details.selected, details.focused_selection, details.hovered);
        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(top) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
            .background = paint.bg,
            .color = paint.fg,
            .pointer = .pointer,
        });
        _ = try parent.appendChild(row);

        var col: usize = @min(2, width);
        const indent_width = (node.depth -| 1) * 2;
        if (col < width and indent_width > 0) {
            const indent_cells = @min(indent_width, width - col);
            var indent_text: std.ArrayList(u8) = .empty;
            defer indent_text.deinit(self.allocator);
            try indent_text.ensureTotalCapacity(self.allocator, indent_cells * 3);
            for (0..indent_cells) |cell| {
                if (details.render_indent_guides and cell % 2 == 0) {
                    try indent_text.appendSlice(self.allocator, "\u{2502}");
                } else {
                    try indent_text.append(self.allocator, ' ');
                }
            }
            const indent_color = if (details.render_indent_guides) self.guideColor() else paint.fg;
            try appendCellText(doc, row, col, 0, indent_cells, indent_text.items, indent_color, false, false, null);
            col += indent_cells;
        }
        if (col < width) {
            const twistie: []const u8 = if (node.collapsible)
                theme_colors_mod.treeTwistie(self.theme, !node.collapsed)
            else
                " ";
            try appendCellText(doc, row, col, 0, 1, twistie, paint.fg, false, false, null);
            col += 1;
            if (col < width) col += 1;
        }
        if (col < width) {
            const glyph = languages.SymbolKinds.terminalGlyphWith(item.symbol_kind orelse 0, if (self.theme) |palette| palette.icons else null);
            const fitted = try fitText(self.allocator, glyph, width - col, true);
            defer self.allocator.free(fitted);
            const drawn = ui.text.width(fitted);
            try appendCellText(doc, row, col, 0, @max(drawn, 1), fitted, paint.fg, false, false, null);
            col += drawn;
            if (col < width) col += 1;
        }
        if (col < width) {
            const fitted = try fitText(self.allocator, item.label, width - col, true);
            defer self.allocator.free(fitted);
            const drawn = ui.text.width(fitted);
            try appendCellText(doc, row, col, 0, @max(drawn, 1), fitted, paint.fg, false, false, null);
        }
        if (item.marker_severity) |severity| {
            var buffer: [8]u8 = undefined;
            const badge = if (item.marker_count > 0)
                std.fmt.bufPrint(&buffer, "{d}", .{@min(item.marker_count, 9)}) catch "+"
            else
                "\u{25CF}";
            const badge_width = ui.text.width(badge);
            if (width > badge_width + 1) {
                const badge_col = width -| badge_width -| 1;
                const max_width = width -| badge_col;
                const fitted = try fitText(self.allocator, badge, max_width, true);
                defer self.allocator.free(fitted);
                const drawn = ui.text.width(fitted);
                try appendCellText(doc, row, badge_col, 0, @max(drawn, 1), fitted, self.markerColor(severity), false, false, null);
            }
        }
    }

    /// Sticky ancestor rows are a separate overlay above the scrolling rows,
    /// clipped to whole cells exactly like the tree's cell painter.
    fn appendStickyRows(self: *OutlinePane, doc: *ui.Document, root: *ui.Node, content_width: usize, height: usize) !void {
        const view = self.tree.tree.view;
        const sticky = view.stickyScrollNodes();
        if (sticky.len == 0 or content_width == 0 or height == 0) return;
        const overlay = try doc.createElement(.div);
        try overlay.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(content_width) },
            .height = .{ .cells = @floatFromInt(height) },
        });
        _ = try root.appendChild(overlay);

        const hovered_index = view.stickyScrollHovered();
        const guides = switch (view.options.render_indent_guides) {
            .none => false,
            .always => true,
            .on_hover => hovered_index != null,
        };
        for (sticky, 0..) |entry, sticky_index| {
            const visible_top = @ceil(entry.position);
            const visible_bottom = @floor(entry.position + entry.height);
            if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
            const clipped_top = @max(visible_top, 0);
            const clipped_bottom = @min(visible_bottom, @as(f64, @floatFromInt(height)));
            if (clipped_bottom <= clipped_top) continue;
            const row_top: usize = @intFromFloat(clipped_top);
            const row_height: usize = @intFromFloat(clipped_bottom - clipped_top);
            try self.appendTreeRow(doc, overlay, entry.node, content_width, row_top, row_height, .{
                .hovered = hovered_index != null and hovered_index.? == sticky_index,
                .render_indent_guides = guides,
            });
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

    pub fn handleKey(self: *OutlinePane, event: *const ui.KeyEvent) !bool {
        if (self.tree.handleKey(event)) return true;
        switch (event.key) {
            .escape => {
                if (self.filter_text.items.len > 0) {
                    self.filter_text.clearRetainingCapacity();
                    try self.rebuildInput();
                } else {
                    self.host.focus_editor(self.host.context);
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
        const inside = event.x >= ui.cell.snap(rect.x) and event.x < ui.cell.snap(rect.right()) and
            event.y >= ui.cell.snap(rect.y) and event.y < ui.cell.snap(rect.bottom());
        if (!inside) {
            self.tree.tree.view.clearHover();
            return false;
        }
        const handled = self.tree.handleMouse(event);
        if ((event.kind == .down or event.kind == .click) and handled) {
            const element = self.selectionElement() orelse return true;
            const node = self.selectionNode() orelse return true;
            const twistie_x = ui.cell.snap(rect.x) + 2 + node.depth * 2;
            if (element.children.len > 0 and event.x == twistie_x) {
                _ = self.tree.tree.setCollapsed(element, !self.tree.tree.isCollapsed(element), false) catch {};
            } else if (element.children.len == 0 or event.x != twistie_x) {
                if (self.outline) |outline| {
                    outline.reveal(element.element, .{ .select = false }) catch {};
                    self.host.focus_editor(self.host.context);
                }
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
            std.mem.sort(*const TreeElement, pointers, context, struct {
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
    var result = std.array_list.Managed(*const TreeElement).init(arena);
    for (pointers) |element| {
        if (self.includeElement(element)) result.append(element) catch continue;
    }
    return result.toOwnedSlice();
}

fn includeElementImpl(self: *OutlinePane, element: *const TreeElement) bool {
    if (matchesFilter(self.filter_text.items, element.label)) return true;
    for (element.children) |*child| {
        if (self.includeElement(child)) return true;
    }
    return false;
}

/// The tree's retained cell renderer is part of the `DataTree` contract, but
/// this pane paints its rows as DOM nodes in `renderDomBody`; the tree is only
/// asked to prepare viewport geometry and the sticky projection.
fn skipCellRow(_: *anyopaque, _: *const list_mod.Row, _: *const OutlineTree.Node) void {}

fn activate(context: ?*anyopaque, element: *const TreeElement) void {
    const self: *OutlinePane = @ptrCast(@alignCast(context orelse return));
    const outline = self.outline orelse return;
    outline.reveal(element.element, .{ .select = false }) catch {};
    self.host.focus_editor(self.host.context);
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
    return .{ .fg = fg, .bg = bg };
}

/// Appends one positioned text run. Truncation is computed by the caller (the
/// DOM clips, but the cell painter appends an ellipsis at the last fitting
/// cell), and the text node carries the paint style so the run composes over
/// the row background when no background is passed.
fn appendCellText(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    text: []const u8,
    color: ui.Color,
    bold: bool,
    dim: bool,
    background: ?ui.Color,
) !void {
    if (width == 0 or text.len == 0) return;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    const text_node = try doc.createText(text);
    try text_node.setStyle(.{ .color = color, .bold = bold, .dim = dim, .background = background });
    _ = try span.appendChild(text_node);
    _ = try parent.appendChild(span);
}

/// Port of the old `drawTextClipped`: emit clusters until the next one would
/// cross `max_width`, then append an ellipsis when the text was cut short.
fn fitText(allocator: Allocator, text: []const u8, max_width: usize, ellipsis: bool) ![]u8 {
    if (max_width == 0) return allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len and width < max_width) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        const cell_width = ui.dom.defaultMeasureWidth(decoded.cp);
        if (width + cell_width > max_width) break;
        try out.appendSlice(allocator, text[offset .. offset + decoded.len]);
        width += cell_width;
        offset += decoded.len;
    }
    if (ellipsis and offset < text.len and width < max_width) try out.appendSlice(allocator, "\u{2026}");
    return out.toOwnedSlice(allocator);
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
    var path = std.array_list.Managed(*const TreeElement).init(allocator);
    errdefer path.deinit();
    for (roots) |*root| {
        if (try appendPath(&path, root, id)) return path.toOwnedSlice();
    }
    return path.toOwnedSlice();
}

fn appendPath(path: *std.array_list.Managed(*const TreeElement), element: *const TreeElement, id: []const u8) !bool {
    try path.append(element);
    if (std.mem.eql(u8, element.id, id)) return true;
    for (element.children) |*child| {
        if (try appendPath(path, child, id)) return true;
    }
    _ = path.pop();
    return false;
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
    const pane = try OutlinePane.init(allocator, .{
        .context = @ptrCast(&service),
        .active_editor = fakeNoEditor,
        .active_resource = fakeNoResource,
        .current_position = fakeNoPosition,
        .request_render = fakeRequestRender,
        .focus_editor = fakeFocusEditor,
        .is_symbol_visible = fakeSymbolVisible,
    }, &service);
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
    var grid = try ui.CellGrid.init(allocator, 20, 5);
    defer grid.deinit();
    pane.tree.tree.view.options.render_indent_guides = .always;
    try pane.render(&grid, .{ .x = 0, .y = 0, .w = 20, .h = 5 }, true);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(2, 1)]);
    try std.testing.expect(grid.cluster[grid.index(1, 1)] != 0x2502);
    const child_text = try grid.rowText(allocator, 1);
    defer allocator.free(child_text);
    try std.testing.expect(std.mem.indexOf(u8, child_text, "zeta") != null);

    // The visible window is a DOM row per rendered node under the scroll
    // view's content; only the three visible rows are materialized.
    const doc = pane.dom_body.?.document().?;
    try std.testing.expectEqual(@as(usize, 20), doc.cols);
    try std.testing.expectEqual(@as(usize, 5), doc.rows);
    const body_text = try doc.root.?.textContentAlloc(allocator);
    defer allocator.free(body_text);
    try std.testing.expect(std.mem.indexOf(u8, body_text, "Root") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_text, "zeta") != null);
    const scroll_root = doc.root.?.first_child.?;
    const content = scroll_root.first_child.?.first_child.?;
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
    try std.testing.expect(pane.handleMouse(&.{ .kind = .move, .x = 4, .y = 1, .button = .left }, .{ .x = 0, .y = 0, .w = 20, .h = 5 }));
    try pane.render(&grid, .{ .x = 0, .y = 0, .w = 20, .h = 5 }, true);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), grid.bg[grid.index(6, 1)]);
    try std.testing.expectEqual(ui.Pointer.pointer, (try pane.dom_body.?.surface.?.pointerAt(6, 1)).?);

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

    pane.outline = null;
}

fn fakeNoEditor(_: *anyopaque) ?OutlineEditor {
    return null;
}
fn fakeNoResource(_: *anyopaque) ?[]const u8 {
    return null;
}
fn fakeNoPosition(_: *anyopaque) ?@import("../../../../editor/common/core/position.zig").Position {
    return null;
}
fn fakeRequestRender(_: *anyopaque) void {}
fn fakeFocusEditor(_: *anyopaque) void {}
fn fakeSymbolVisible(_: *anyopaque, _: u32) bool {
    return true;
}
fn fakeBreadcrumbs(_: *anyopaque) []const outline_mod.BreadcrumbsOutlineElement {
    return &.{};
}
