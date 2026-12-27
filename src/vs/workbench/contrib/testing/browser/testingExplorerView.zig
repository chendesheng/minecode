// Port of the Test Explorer tree and run/refresh interactions from
// src/vs/workbench/contrib/testing/browser/testingExplorerView.ts.
// The shared ObjectTree supplies selection, collapse, scrolling and pointer
// behavior. Rows are mounted as reusable DOM templates through the shared
// tree row host. The terminal uses a one-row FilterWidget with history
// instead of the browser suggestion editor. Profile dropdowns occupy separate
// cells and state icons do not animate. Continuous runs, test exclusions,
// rich discovery error rendering and persisted filter/view state are not ported.
const css = @import("media/testing_css.zig");
const test_actions = @import("testExplorerActions.zig");
const OverlayContext = @import("../../../../platform/contextkey/browser/contextKeyService.zig").OverlayContext;
const menus = @import("../../../../platform/actions/common/menuService.zig");
const menu_ids = @import("../../../../platform/actions/common/actions.zig").menu_ids;
const context_menu = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const Group = types.TestRunProfileBitset;
const FilterWidget = @import("../../../browser/parts/views/viewFilter.zig").FilterWidget;
const filter_state = @import("../common/testExplorerFilterState.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const IEditorService = @import("../../../services/editor/common/editorService.zig").IEditorService;
const EditorResourceAccessor = @import("../../../common/editor.zig").EditorResourceAccessor;
const resources = @import("../../../../base/common/stdUri.zig");
const Visibility = @import("../../../../base/browser/ui/tree/tree.zig").TreeVisibility;
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const std = @import("std");
const ui = @import("ui");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const types = @import("../common/testTypes.zig");
const test_id = @import("../common/testId.zig");
const TestService = @import("../common/testServiceImpl.zig").TestService;
const projection = @import("explorerProjections/treeProjection.zig");
const Pane = @import("../../../browser/parts/views/viewPaneContainer.zig").Pane;
const list = @import("../../../../base/browser/ui/list/list.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const views = @import("../../../common/views.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const Allocator = std.mem.Allocator;
const Value = types.Value;
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const TestProfileService = @import("../common/testProfileService.zig").TestProfileService;
const Profile = TestProfileService.Profile;
const list_service = @import("../../../../platform/list/browser/listService.zig");
const abstract_tree_mod = @import("../../../../base/browser/ui/tree/abstractTree.zig");

const row_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const focused_selection_background = ui.Color{ .r = 4, .g = 57, .b = 94 };
const unfocused_selection_background = ui.Color{ .r = 55, .g = 55, .b = 61 };
const hover_background = ui.Color{ .r = 42, .g = 45, .b = 46 };
const text_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const passed_foreground = ui.Color{ .r = 89, .g = 196, .b = 102 };
const failed_foreground = ui.Color{ .r = 242, .g = 109, .b = 109 };
const pending_foreground = ui.Color{ .r = 170, .g = 170, .b = 170 };

const CommandRegistry = @import("../../../../platform/commands/common/commands.zig").CommandRegistry;
pub const RevealTestRequest = struct {
    id: []const u8,
    preserve_focus: bool = false,
    open_to_side: bool = false,
};

pub const TestingExplorerView = struct {
    pub const ID = "workbench.view.testing";
    allocator: Allocator,
    service: *TestService,
    window: *Window,
    surface: *ui.Window,
    commands: *CommandRegistry,
    tree: *projection.Tree,
    list_focus: list_service.ListFocus,
    projection: projection.TreeProjection,
    sorting: Sorting = .location,
    filter: filter_state.TestExplorerFilterState,
    widget: ?FilterWidget = null,
    last_focus: enum { input, tree } = .input,
    editors: ?IEditorService = null,
    palette: ?*const ?*ThemeColors = null,
    active_listener: ?Subscription = null,
    visible_listener: ?Subscription = null,
    close_listener: ?Subscription = null,
    documents: std.ArrayList(std.Uri) = .empty,
    document_arena: std.heap.ArenaAllocator,
    tree_body: ViewBody = .{},
    title_actions: [9]views.TitleAction = undefined,
    body_visible: bool = false,
    collection_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    quick_input_service: ?quick_input.IQuickInputService = null,
    profile_picker: ?*ProfilePicker = null,
    show_output: ?struct { context: *anyopaque, run: *const fn (*anyopaque) anyerror!void } = null,
    /// Retained body surface for the virtualized tree body.
    body: ViewBody = .{},
    icons: ?icon_presentation.IIconPresenter = null,

    pub fn setIconPresenter(self: *TestingExplorerView, icons: ?icon_presentation.IIconPresenter) void {
        self.icons = icons;
    }

    fn iconText(self: *const TestingExplorerView, value: icon_presentation.Icon) []const u8 {
        return if (self.icons) |icons| icons.resolveIcon(value) else value.fallback;
    }

    pub fn create(a: Allocator, service: *TestService, window: *Window, surface: *ui.Window, commands: *CommandRegistry) !*TestingExplorerView {
        const self = try a.create(TestingExplorerView);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .service = service, .window = window, .surface = surface, .commands = commands, .tree = undefined, .filter = .init(a), .document_arena = .init(a), .list_focus = .init(a), .projection = .{ .allocator = a } };
        errdefer self.list_focus.deinit();
        self.tree = try projection.Tree.init(a, ID, false, .{
            .sorter = .{ .context = self, .compare = compare },
            .identity_provider = .{ .context = &self.projection, .get_id = projection.TreeProjection.identity },
        });
        errdefer {
            self.tree.deinit();
            self.projection.deinit();
        }
        try self.tree.setFilter(.{ .context = self, .filter = filterItem });
        _ = try self.tree.model.onDidChangeCollapseState().listen(self, onCollapse);
        self.tree.view.setActivateHandler(self, activate);
        self.tree.setDomRenderer(testingExplorerDomRenderer(self));
        self.tree.view.widget.selection_context = self;
        self.tree.view.widget.on_selection = onListSelection;
        self.tree.view.widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        self.collection_listener = try service.collection.on_did_process_diff.listenDisposable(self, processDiff);
        errdefer self.collection_listener.?.dispose();
        self.result_listener = try service.results.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.result_listener.?.dispose();
        self.profile_listener = try service.profiles.on_did_change.listenSignal(self, profilesChanged);
        errdefer self.profile_listener.?.dispose();
        try self.projection.apply(self.tree, &service.collection);
        return self;
    }

    pub fn deinit(self: *TestingExplorerView) void {
        if (self.profile_picker) |picker| picker.owner = null;
        if (self.profile_listener) |listener| listener.dispose();
        if (self.collection_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        if (self.active_listener) |l| l.dispose();
        if (self.visible_listener) |l| l.dispose();
        if (self.close_listener) |l| l.dispose();
        self.document_arena.deinit();
        if (self.widget) |*widget| widget.deinit();
        self.filter.deinit();
        self.tree_body.deinit();
        self.list_focus.deinit();
        self.body.deinit();
        self.tree.deinit();
        self.projection.deinit();
        self.allocator.destroy(self);
    }

    const Sorting = enum { location, status, duration };
    fn compare(context: *anyopaque, left: *projection.Element, right: *projection.Element) i32 {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const a = self.service.collection.getItem(left.id) orelse return 0;
        const b = self.service.collection.getItem(right.id) orelse return 0;
        const results = &self.service.results;
        switch (self.sorting) {
            .duration => {
                const da = results.durationById(left.id) orelse 0;
                const db = results.durationById(right.id) orelse 0;
                if (da != db) return if (da > db) -1 else 1;
            },
            .status => {
                const priority = @import("../common/testResult.zig").priority;
                const delta = priority(results.stateById(right.id)) - priority(results.stateById(left.id));
                if (delta != 0) return delta;
            },
            .location => {},
        }
        const au = types.field(a.item(), "uri");
        const bu = types.field(b.item(), "uri");
        const al = types.integer(types.field(a.item(), "range"), "startLineNumber");
        const bl = types.integer(types.field(b.item(), "range"), "startLineNumber");
        const sa = types.string(a.item(), "sortText") orelse "";
        const sb = types.string(b.item(), "sortText") orelse "";
        if (al != null and bl != null and au == .object and bu == .object) {
            for ([_][]const u8{ "scheme", "authority", "path", "query", "fragment" }) |key| {
                if (!std.mem.eql(u8, types.string(au, key) orelse "", types.string(bu, key) orelse "")) break;
            } else {
                if (al.? != bl.?) return if (al.? < bl.?) -1 else 1;
                if (sa.len == 0 and sb.len == 0) return 0;
            }
        }
        return @import("../../../../base/common/comparers.zig").compareFileNames(if (sa.len > 0) sa else a.label, if (sb.len > 0) sb else b.label);
    }

    // TreeProjection.storeItem asks newly attached controllers to resolve.
    // Their roots are hidden until discovery supplies the first child.
    fn processDiff(diff: []const Value, self: *TestingExplorerView) !void {
        try self.collectionChanged();
        if (!self.body_visible) return;
        for (diff) |operation| {
            const dto = types.field(operation, "item");
            if (types.integer(dto, "expand") != @backingInt(types.TestItemExpandState.expandable)) continue;
            const id = types.string(types.field(dto, "item"), "extId") orelse types.string(dto, "extId") orelse continue;
            if (test_id.parent(id) == null) self.expandRoot(id);
        }
    }

    fn expandRoot(self: *TestingExplorerView, id: []const u8) void {
        const item = self.service.collection.getItem(id) orelse return;
        if (item.expand == .expandable) self.service.expand(id, if (self.projection.flat) -1 else 0) catch {};
    }

    fn collectionChanged(self: *TestingExplorerView) !void {
        try self.projection.apply(self.tree, &self.service.collection);
        self.surface.requestPresentation();
    }

    fn profilesChanged(self: *TestingExplorerView) !void {
        self.surface.requestPresentation();
    }

    fn resultsChanged(self: *TestingExplorerView) !void {
        if (self.sorting != .location) try self.tree.model.resort(null, true);
        if (self.filter.terms.contains(.failed) or self.filter.terms.contains(.executed)) try self.tree.refilter();
        self.surface.requestPresentation();
    }

    pub fn attachFilter(self: *TestingExplorerView, services: FilterWidget.ToolbarServices, editors: IEditorService, palette: *const ?*ThemeColors) !void {
        try self.createFilter(services.keys);
        self.widget.?.toolbar_services = services;
        self.editors = editors;
        self.palette = palette;
        self.active_listener = try editors.on_did_active_editor_change.listenSignal(self, documentsChanged);
        self.visible_listener = try editors.on_did_visible_editors_change.listenSignal(self, documentsChanged);
        self.close_listener = try editors.on_did_close_editor.listenSignal(self, documentsChanged);
    }

    fn createFilter(self: *TestingExplorerView, context: keys.IContextKeyService) !void {
        self.widget = .init(self.allocator, try context.createKey("testing.explorer.filter.focus", .{ .boolean = false }), self.window);
        const widget = &self.widget.?;
        widget.compact = true;
        widget.input_delay_ms = 400;
        widget.setPlaceholder("Filter (e.g. text, !exclude, @tag)");
        _ = try widget.on_did_change_filter_text.listen(self, onFilterText);
        _ = try widget.on_did_accept_filter_text.listen(self, onFilterAccept);
    }

    fn onFilterAccept(_: void, self: *TestingExplorerView) !void {
        const widget = &self.widget.?;
        widget.delayed_filter_update.schedule(null);
        try widget.addToHistory(widget.getFilterText());
        try onFilterText(widget.getFilterText(), self);
        widget.blur();
        if (self.tree_body.element) |body| _ = ViewBody.focusElement(body);
    }

    fn onFilterText(text: []const u8, self: *TestingExplorerView) !void {
        if (std.mem.eql(u8, text, self.filter.text)) return;
        try self.filter.setText(text);
        try self.updateDocuments();
        try self.refilter();
    }

    fn documentsChanged(self: *TestingExplorerView) !void {
        if (!self.filter.terms.contains(.doc) and !self.filter.terms.contains(.openedFiles)) return;
        try self.updateDocuments();
        try self.tree.refilter();
        self.surface.requestPresentation();
    }

    fn updateDocuments(self: *TestingExplorerView) !void {
        _ = self.document_arena.reset(.free_all);
        self.documents = .empty;
        const editors = self.editors orelse return;
        const a = self.document_arena.allocator();
        if (self.filter.terms.contains(.openedFiles)) {
            for (try editors.getEditors(a)) |entry| {
                const uri = EditorResourceAccessor.getOriginalUri(entry.editor, .{ .support_side_by_side = .PRIMARY }) orelse continue;
                try self.documents.append(a, try resources.clone(a, uri));
            }
        } else if (self.filter.terms.contains(.doc)) {
            const uri = EditorResourceAccessor.getOriginalUri(editors.activeEditor(), .{ .support_side_by_side = .PRIMARY }) orelse return;
            try self.documents.append(a, try resources.clone(a, uri));
        }
    }

    fn matchesDocument(self: *TestingExplorerView, item: *const @import("../common/mainThreadTestCollection.zig").MainThreadTestCollection.Item) !bool {
        if (self.documents.items.len == 0) return true;
        if (types.field(item.item(), "range") == .null and item.expand != .expandable) return false;
        const uri = types.field(item.item(), "uri");
        if (uri == .null) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const resource = try std.Uri.parse(try resources.encodedResourceFromJson(a, uri));
        for (self.documents.items) |doc| {
            if (try resources.isEqualOrParent(doc, resource, a, @import("builtin").os.tag != .linux)) return true;
        }
        return false;
    }

    fn filterItem(context: *anyopaque, element: *projection.Element, _: Visibility) Visibility {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const collection = &self.service.collection;
        const item = collection.getItem(element.id) orelse return .hidden;
        var id: ?[]const u8 = element.id;
        while (id) |current| {
            const parent = collection.getItem(current) orelse return .recurse;
            if (self.filter.testLabel(parent.label)) |include| {
                if (!include) return .hidden;
                break;
            }
            id = if (self.projection.flat and test_id.parent(current) != null) test_id.root(current) else test_id.parent(current);
        } else return .recurse;
        if (!self.filter.testTags(types.field(item.item(), "tags"))) return .recurse;
        if (self.filter.terms.contains(.failed)) {
            const state = self.service.results.stateById(element.id);
            if (state != .failed and state != .errored) return .recurse;
        } else if (self.filter.terms.contains(.executed) and self.service.results.stateById(element.id) == .unset) return .recurse;
        if (!(self.matchesDocument(item) catch false)) return .recurse;
        return .visible;
    }

    fn refilter(self: *TestingExplorerView) !void {
        try self.tree.refilter();
        if (self.filter.text.len > 0) {
            var iterator = self.projection.nodes.valueIterator();
            while (iterator.next()) |element| {
                const node = self.tree.model.getNode(element.*) catch continue;
                if (node.visibility == .visible and node.visible) try self.tree.model.expandTo(element.*);
            }
        }
        if (self.widget) |*widget| {
            widget.checkMoreFilters(self.filter.terms.count() != 0 or self.filter.fuzzy);
            if (widget.scope) |scope| {
                inline for (comptime std.meta.tags(filter_state.Term)) |term| {
                    scope.setValue(comptime "testing.filter." ++ @tagName(term), .{ .boolean = self.filter.terms.contains(term) });
                }
                scope.setValue("testing.filter.fuzzy", .{ .boolean = self.filter.fuzzy });
            }
        }
        self.surface.requestPresentation();
    }

    fn toggleFilter(self: *TestingExplorerView, name: []const u8) !void {
        if (std.mem.eql(u8, name, "fuzzy")) {
            self.filter.fuzzy = !self.filter.fuzzy;
            return self.refilter();
        }
        const widget = if (self.widget) |*value| value else return;
        const term = std.meta.stringToEnum(filter_state.Term, name) orelse return;
        const text = std.mem.trim(u8, widget.getFilterText(), " ");
        const value = if (std.mem.indexOf(u8, text, term.text())) |i|
            try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ std.mem.trimEnd(u8, text[0..i], " "), std.mem.trimStart(u8, text[i + term.text().len ..], " ") })
        else
            try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ text, term.text() });
        defer self.allocator.free(value);
        try widget.restoreText(std.mem.trim(u8, value, " "));
        try onFilterText(widget.getFilterText(), self);
    }

    pub fn pane(self: *TestingExplorerView) Pane {
        return .{
            .id = ID,
            .title = "Test Explorer",
            .context = self,
            .mount = mountBody,
            .render_body = renderBody,
            .handle_key = handleKey,
            .handle_mouse = handleMouse,
            .set_focused = setFocused,
            .set_body_visible = setBodyVisible,
            .title_actions = titleActions,
            .append_secondary_actions = appendSecondary,
            .overflow_action_id = test_actions.more.id,
            .clear_hover = clearHover,
            .run_title_action = runTitleAction,
        };
    }

    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (self.widget) |*widget| {
            if (!focused) widget.blur() else if (self.last_focus == .input) widget.focus();
        }
        self.setTreeFocus(focused and self.last_focus == .tree);
    }

    fn setTreeFocus(self: *TestingExplorerView, focused: bool) void {
        self.tree.setFocus(focused);
        self.list_focus.setFocused(focused);
    }

    fn onFocusIn(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context.?));
        const tree = self.tree_body.element orelse return;
        self.last_focus = if (tree.contains(event.target)) .tree else .input;
        self.setTreeFocus(self.last_focus == .tree);
    }

    pub fn registerList(self: *TestingExplorerView, service: *list_service.ListService) !void {
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .update_tree_options = applyTreeOptions,
            .list_widget = &self.tree.view.widget,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .supports_find = false,
            .scroll_boundary = listScrollBoundary,
            .tree_element_state = treeElementState,
            .clear_selection = clearListSelection,
            .has_focus = hasListFocus,
            .sticky_scroll_focused = stickyScrollFocused,
            .on_did_change_sticky_scroll_focused = &self.tree.view.on_did_change_sticky_scroll_focused,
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
        });
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree_mod.OptionsUpdate) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.selectAll();
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const view = &self.tree.view.widget.view;
        return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        _ = self.tree.handleKey(&.{ .key = operation.key() });
    }

    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.body_visible = visible;
        if (!visible) return;
        for (self.service.controllers.keys()) |id| self.expandRoot(id);
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        _ = try parent.ownerDocument().registerSheet(css.sheet);
        try self.body.mountWithListener(parent, .{ .context = self, .focus_in = onFocusIn });
        try self.tree_body.mount(self.body.element.?);
    }

    fn renderBody(context: *anyopaque, rect: ui.Rect, _: bool) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        try self.renderDomBody(rect);
    }

    fn onCollapse(event: projection.Tree.Model.Index.CollapseStateEvent, self: *TestingExplorerView) !void {
        if (event.node.collapsed) return;
        const element = event.node.element orelse return;
        const item = self.service.collection.getItem(element.id) orelse return;
        if (item.expand == .expandable or (event.deep and item.expand != .not_expandable))
            self.service.expand(element.id, if (event.deep) -1 else 0) catch {};
    }

    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (self.widget) |*widget| {
            if (widget.element) |node| {
                if (node.contains(node.ownerDocument().focusedElement())) return ViewBody.dispatchKeyTo(node, event);
            }
            if (event.key == .char and !event.mods.ctrl and !event.mods.alt and event.key.char > ' ') {
                var data: [4]u8 = undefined;
                const length = try std.unicode.utf8Encode(event.key.char, &data);
                try widget.restoreText(data[0..length]);
                try onFilterText(widget.getFilterText(), self);
                widget.focus();
                return true;
            }
        }
        if (event.key == .char and event.key.char == ' ') {
            if (self.tree.view.selectedElement()) |element| try self.runRow(.run, element);
            return true;
        }
        return self.tree.handleKey(event);
    }

    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const tree = self.tree.view;
        if (self.widget) |*widget| {
            if (event.y == rect.y.snap()) {
                if (event.kind == .move) tree.clearHover();
                if (event.kind == .down and event.button == .left and !widget.hasFocus() and !event.default_prevented) widget.focus();
                return true;
            }
            if (event.kind == .down) {
                widget.blur();
                if (self.tree_body.element) |body| _ = ViewBody.focusElement(body);
            }
        }
        if (event.kind == .down and event.button == .left) {
            const sticky = tree.stickyRowForEvent(event);
            const node = if (sticky) |index| tree.stickyScrollNodes()[index].node else if (tree.widget.eventIndex(event)) |index| tree.rendered.items[index] else return false;
            const element = node.element orelse return false;
            var target = event.target;
            while (target) |current| : (target = current.parent) {
                if (current == self.tree_body.element) break;
                if (!current.isElement()) continue;
                if (current.getAttribute("data-test-action")) |id| {
                    try self.runInline(id, element);
                    return true;
                }
            }
            if (sticky == null and !event.mods.ctrl and !event.mods.shift) {
                const handled = self.tree.handleMouse(event);
                if (!handled) return false;
                if (node.collapsible) {
                    const twistie = rect.x.snap() + css.guide_left + (node.depth -| 1) * tree.options.indent;
                    if (!tree.options.expand_only_on_twistie_click or (event.x >= twistie and event.x < twistie + 2) or event.detail >= 2)
                        _ = try self.tree.setCollapsed(element, null, event.mods.alt);
                } else activate(self, element);
                return true;
            }
        }
        return self.tree.handleMouse(event);
    }

    fn activate(context: ?*anyopaque, element: *projection.Element) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context orelse return));
        const item = self.service.collection.getItem(element.id) orelse return;
        const node = self.tree.model.getNode(element) catch return;
        if (!node.collapsible and types.field(item.item(), "uri") != .null) {
            const request = RevealTestRequest{ .id = element.id, .preserve_focus = true };
            _ = self.commands.executeWithArgument("vscode.revealTest", .from(RevealTestRequest, &request)) catch return;
        } else if (self.tree.isCollapsed(element)) {
            _ = self.tree.setCollapsed(element, false, false) catch false;
        }
    }

    fn clearHover(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.clearHover();
    }

    fn appendSecondary(context: *anyopaque, menu: *context_menu.Menu, service: *menus.MenuService, global: keys.IContext) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        var overlay = OverlayContext{ .parent = global, .overlay = &.{
            .{ .key = "view", .value = .{ .string = ID } },
            .{ .key = "testing.viewAsTree", .value = .{ .boolean = !self.projection.flat } },
            .{ .key = "testing.viewAsList", .value = .{ .boolean = self.projection.flat } },
            .{ .key = "testing.sortByStatus", .value = .{ .boolean = self.sorting == .status } },
            .{ .key = "testing.sortByLocation", .value = .{ .boolean = self.sorting == .location } },
            .{ .key = "testing.sortByDuration", .value = .{ .boolean = self.sorting == .duration } },
        } };
        try menu.appendMenuActions(service, menu_ids.ViewTitle, overlay.interface(), true);
    }

    fn titleActions(context: *anyopaque) []const views.TitleAction {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        var n: usize = 0;
        for (self.service.controllers.values()) |controller| {
            if (controller.capabilities & 2 == 0) continue;
            self.title_actions[n] = if (self.service.refreshing_count > 0) test_actions.cancel_refresh else test_actions.refresh;
            n += 1;
            break;
        }
        for (self.service.results.runs.values()) |run| {
            if (run.completed_at != null) continue;
            self.title_actions[n] = .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .icon = icon_presentation.codicon(codicons.Codicon.debugStop, "■") };
            n += 1;
            break;
        } else {
            for (test_actions.groups) |entry| {
                var count: usize = 0;
                for (self.service.profiles.profiles.items) |profile| {
                    if (profile.group == entry.group) count += 1;
                }
                if (count == 0) continue;
                self.title_actions[n] = entry.title;
                n += 1;
                if (count > 1) {
                    self.title_actions[n] = entry.dropdown;
                    n += 1;
                }
            }
        }
        self.title_actions[n] = .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .icon = icon_presentation.codicon(codicons.Codicon.terminal, "O"), .enabled = self.service.results.runs.count() > 0 };
        self.title_actions[n + 1] = test_actions.more;
        return self.title_actions[0 .. n + 2];
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        for (test_actions.groups) |entry| {
            if (std.mem.eql(u8, id, entry.title.id)) return self.startVisible(entry.group, null) catch |err| std.log.scoped(.testing).warn("Testing action failed: {s}", .{@errorName(err)});
        }
        _ = self.commands.execute(id) catch |err| return std.log.scoped(.testing).warn("Testing action failed: {s}", .{@errorName(err)});
    }

    pub fn runAction(self: *TestingExplorerView, id: []const u8) !void {
        if (std.mem.eql(u8, id, "testing.viewAsList") or std.mem.eql(u8, id, "testing.viewAsTree")) {
            self.projection.flat = std.mem.eql(u8, id, "testing.viewAsList");
            try self.collectionChanged();
            if (self.projection.flat) {
                for (self.service.controllers.keys()) |controller| self.service.expand(controller, -1) catch {};
            }
            return self.refilter();
        }
        if (std.mem.startsWith(u8, id, "testing.sortBy")) {
            self.sorting = if (std.mem.eql(u8, id, "testing.sortByDuration")) .duration else if (std.mem.eql(u8, id, "testing.sortByStatus")) .status else .location;
            try self.tree.model.resort(null, true);
            self.surface.requestPresentation();
            return;
        }
        for (test_actions.groups) |entry| {
            if (std.mem.eql(u8, id, entry.dropdown.id)) return self.showProfiles(entry.group);
            const from_title = std.mem.eql(u8, id, entry.title.id);
            if (from_title and entry.group != .run) return self.startVisible(entry.group, null);
            if (from_title or std.mem.eql(u8, id, entry.row.id)) {
                if (self.tree.view.selectedElement()) |element| try self.runRow(entry.group, element);
                return;
            }
        }
        if (std.mem.startsWith(u8, id, "testing.filter.")) return self.toggleFilter(id["testing.filter.".len..]);
        if (std.mem.eql(u8, id, "testing.showMostRecentOutput")) {
            if (self.show_output) |callback| try callback.run(callback.context);
            return;
        }
        if (std.mem.eql(u8, id, "testing.runUsing")) return self.chooseProfile();
        if (std.mem.eql(u8, id, "testing.runAll")) return self.startRun(.all);
        if (std.mem.eql(u8, id, "testing.reRunFailedFromLastRun") or std.mem.eql(u8, id, "testing.reRunFailTests")) return self.startRun(.failed);
        if (std.mem.eql(u8, id, "testing.refreshTests")) {
            for (self.service.controllers.values()) |controller| {
                if (controller.capabilities & 2 != 0) try self.service.refresh(self.window, controller.id);
            }
        } else if (std.mem.eql(u8, id, "testing.cancelTestRefresh")) {
            self.service.cancelRefreshTests();
        } else if (std.mem.eql(u8, id, "testing.cancelRun")) {
            for (self.service.results.runs.values()) |run| if (run.completed_at == null) try self.service.cancel(run.id);
        } else if (std.mem.eql(u8, id, "testing.collapseAll")) {
            self.tree.collapseAll();
        }
        self.surface.requestPresentation();
    }

    const ProfileAction = struct {
        view: *TestingExplorerView,
        controller: []const u8,
        id: i64,
        pub fn run(self: *@This()) !void {
            const profile = self.view.service.profiles.get(self.controller, self.id) orelse return;
            try self.view.startVisible(profile.group, profile);
        }
    };
    fn showProfiles(self: *TestingExplorerView, group: Group) !void {
        const widget = if (self.widget) |*widget| widget else return;
        const services = widget.toolbar_services orelse return;
        const body = self.body.element orelse return;
        const menu = try context_menu.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        const a = menu.arena.allocator();
        for (self.service.controllers.values()) |controller| {
            var first = true;
            for (self.service.profiles.profiles.items) |profile| {
                if (profile.group != group or !std.mem.eql(u8, controller.id, profile.controller_id)) continue;
                if (first) try menu.add("", .{ .label = try a.dupe(u8, controller.label), .enabled = false });
                first = false;
                const label = try std.fmt.allocPrint(a, "{s}{s}", .{ profile.label, if (profile.is_default) @as([]const u8, " (Default)") else "" });
                try menu.addAction(try a.dupe(u8, profile.label), label, null, ProfileAction{ .view = self, .controller = try a.dupe(u8, controller.id), .id = profile.id });
            }
        }
        const rect = body.boundingRect();
        try services.popup.showContextMenu(menu, .{ .x = rect.right().snap() -| 1, .y = rect.y.snap() });
    }

    const ProfilePicker = struct {
        owner: ?*TestingExplorerView,
        allocator: Allocator,
        arena: std.heap.ArenaAllocator,
        test_id_value: []const u8,

        fn dispose(self: *ProfilePicker) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }

        fn selected(context: *anyopaque, item: ?*const quick_input.Item) !void {
            const self: *ProfilePicker = @ptrCast(@alignCast(context));
            defer self.dispose();
            const owner = self.owner orelse return;
            owner.profile_picker = null;
            const choice = item orelse return;
            const profile_id = try std.fmt.parseInt(i64, choice.id, 10);
            const profile = owner.service.profiles.get(test_id.root(self.test_id_value), profile_id) orelse return;
            if (!owner.canUseProfile(profile, self.test_id_value)) return;
            var arena = std.heap.ArenaAllocator.init(owner.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ids = std.json.Array.init(a);
            try ids.append(.{ .string = self.test_id_value });
            var targets = std.json.Array.init(a);
            try appendTarget(a, &targets, profile, ids);
            try owner.scheduleTargets(a, profile.group, targets, true);
        }
    };

    fn canUseProfile(self: *TestingExplorerView, profile: *const Profile, id: []const u8) bool {
        if (profile.group != .run) return false;
        const item = self.service.collection.getItem(id) orelse return false;
        return TestProfileService.canUseProfileWithTest(profile, id, item.item());
    }

    // Port of RunUsingProfileAction / vscode.pickTestProfile. Non-debug
    // run profiles are exposed through the native Testing title action.
    fn chooseProfile(self: *TestingExplorerView) !void {
        const input = self.quick_input_service orelse return;
        if (self.profile_picker != null) return;
        const element = self.tree.view.selectedElement() orelse return;
        const session = try self.allocator.create(ProfilePicker);
        session.* = .{ .owner = self, .allocator = self.allocator, .arena = .init(self.allocator), .test_id_value = undefined };
        var adopted = false;
        defer if (!adopted) session.dispose();
        const a = session.arena.allocator();
        session.test_id_value = try a.dupe(u8, element.id);
        var items: std.ArrayList(quick_input.QuickPickItem) = .empty;
        for (self.service.profiles.profiles.items) |*profile| {
            if (!self.canUseProfile(profile, element.id)) continue;
            try items.append(a, .{ .item = .{ .id = try std.fmt.allocPrint(a, "{d}", .{profile.id}), .label = try a.dupe(u8, profile.label) } });
        }
        if (items.items.len == 0) return;
        self.profile_picker = session;
        errdefer self.profile_picker = null;
        try input.pick(items.items, .{ .placeholder = "Select a test profile" }, ProfilePicker.selected, session);
        adopted = true;
    }

    fn appendTarget(a: Allocator, targets: *std.json.Array, profile: *const Profile, ids: std.json.Array) !void {
        var target: std.json.ObjectMap = .empty;
        try target.put(a, "controllerId", .{ .string = try a.dupe(u8, profile.controller_id) });
        try target.put(a, "profileId", .{ .integer = profile.id });
        try target.put(a, "testIds", .{ .array = ids });
        try targets.append(.{ .object = target });
    }

    fn collectExclusions(parent: *projection.Tree.Node, excluded: *std.json.Array) !void {
        for (parent.children.items) |child| {
            if (child.visible) try collectExclusions(child, excluded) else try excluded.append(.{ .string = child.element.?.id });
        }
    }

    fn scheduleTargets(self: *TestingExplorerView, a: Allocator, group: types.TestRunProfileBitset, targets: std.json.Array, visible_only: bool) !void {
        if (targets.items.len == 0) return;
        var value: std.json.ObjectMap = .empty;
        try value.put(a, "group", .{ .integer = @backingInt(group) });
        try value.put(a, "targets", .{ .array = targets });
        var excluded = std.json.Array.init(a);
        if (visible_only and self.filter.text.len > 0) {
            for (targets.items) |target| {
                for (types.field(target, "testIds").array.items) |id| {
                    const element = self.projection.nodes.get(id.string) orelse continue;
                    const node = self.tree.model.getNode(element) catch try self.tree.model.getNode(null);
                    try collectExclusions(node, &excluded);
                }
            }
        }
        try value.put(a, "exclude", .{ .array = excluded });
        try self.service.scheduleRun(self.window, .{ .object = value });
    }

    pub fn startVisible(self: *TestingExplorerView, group: Group, selected_profile: ?*const Profile) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var targets = std.json.Array.init(a);
        for (self.service.controllers.keys()) |controller| {
            const root = self.projection.nodes.get(controller) orelse continue;
            if (!self.tree.hasElement(root)) {
                const projected = try self.tree.model.getNode(null);
                if (projected.children.items.len == 0 or !std.mem.eql(u8, test_id.root(projected.children.items[0].element.?.id), controller)) continue;
            }
            const profile = selected_profile orelse self.service.profiles.defaultFor(controller, group) orelse continue;
            if (!std.mem.eql(u8, controller, profile.controller_id)) continue;
            var ids = std.json.Array.init(a);
            try ids.append(.{ .string = controller });
            try appendTarget(a, &targets, profile, ids);
        }
        try self.scheduleTargets(a, group, targets, true);
    }

    fn profileFor(self: *TestingExplorerView, group: Group, id: []const u8) ?*const Profile {
        const item = self.service.collection.getItem(id) orelse return null;
        var fallback: ?*const Profile = null;
        for (self.service.profiles.profiles.items) |*profile| {
            if (profile.group != group or !TestProfileService.canUseProfileWithTest(profile, id, item.item())) continue;
            if (profile.is_default) return profile;
            if (fallback == null) fallback = profile;
        }
        return fallback;
    }

    fn runRow(self: *TestingExplorerView, group: Group, element: *projection.Element) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const selection = self.tree.view.getSelection();
        const items = if (std.mem.indexOfScalar(*projection.Element, selection, element) != null) selection else &[_]*projection.Element{element};
        var targets = std.json.Array.init(a);
        for (self.service.profiles.profiles.items) |*profile| {
            if (profile.group != group) continue;
            var ids = std.json.Array.init(a);
            for (items) |item| {
                if (self.profileFor(group, item.id) == profile) try ids.append(.{ .string = item.id });
            }
            if (ids.items.len > 0) try appendTarget(a, &targets, profile, ids);
        }
        try self.scheduleTargets(a, group, targets, true);
    }

    const RunKind = enum { all, failed };
    fn startRun(self: *TestingExplorerView, kind: RunKind) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var targets = std.json.Array.init(a);
        for (self.service.controllers.keys()) |controller| {
            const profile = self.service.profiles.defaultFor(controller, .run) orelse continue;
            var ids = std.json.Array.init(a);
            switch (kind) {
                .all => try ids.append(.{ .string = try a.dupe(u8, controller) }),
                .failed => {
                    const runs = self.service.results.runs.values();
                    if (runs.len == 0) continue;
                    const last = runs[runs.len - 1];
                    for (last.items.values()) |item| {
                        if (item.own != .failed and item.own != .errored) continue;
                        if (!std.mem.eql(u8, test_id.root(item.id), controller)) continue;
                        if (!self.service.collection.items.contains(item.id)) continue;
                        try ids.append(.{ .string = try a.dupe(u8, item.id) });
                    }
                },
            }
            if (ids.items.len == 0) continue;
            try appendTarget(a, &targets, profile, ids);
        }
        try self.scheduleTargets(a, .run, targets, false);
    }

    /// Builds the shared tree's visible rows through its DOM row host. The
    /// tree owns virtualization, row template reuse, sticky rows, selection,
    /// focus, hover and hit testing; this view only supplies the row template.
    fn renderDomBody(self: *TestingExplorerView, rect: ui.Rect) !void {
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const root = try self.body.layout(rect.x.snap(), rect.y.snap(), width, height, row_background);
        const inset: usize = if (self.widget != null) 1 else 0;
        if (self.widget) |*widget| {
            const palette = if (self.palette) |ptr| ptr.* else null;
            const bg = if (palette) |colors| colors.color("input.background", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
            widget.layout(root, rect, ui.Rect.fromFloats(rect.floatX(), rect.floatY(), rect.floatW(), 1), text_foreground, bg, text_foreground, bg, palette);
        }
        const bounds = ui.Rect.fromFloats(rect.floatX(), rect.floatY() + @as(f64, @floatFromInt(inset)), rect.floatW(), @floatFromInt(height - inset));
        const tree_root = try self.tree_body.layout(rect.x.snap(), rect.y.snap() + inset, width, height - inset, row_background);
        try self.tree.renderDom(root.ownerDocument(), tree_root, bounds, row_background);
    }

    const TestingExplorerDomTemplate = struct {
        surface: *ui.Node,
        indent: *ui.Node,
        twistie: *ui.Node,
        glyph: *ui.Node,
        label: *ui.Node,
        description: *ui.Node,
        buttons: [4]*ui.Node,
    };

    fn testingExplorerDomRenderer(self: *TestingExplorerView) list.DomRenderer {
        return .{
            .context = self,
            .template_id = 0,
            .render_template = renderExplorerTemplate,
            .render_element = renderExplorerElement,
            .dispose_template = disposeExplorerTemplate,
        };
    }

    fn disposeExplorerTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *TestingExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn renderExplorerTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(TestingExplorerDomTemplate);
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

        const indent = try createDomRun(doc, surface);
        const twistie = try createDomRun(doc, surface);
        const glyph = try createDomRun(doc, surface);
        try indent.addClass(css.Class.indent_guide);
        const label = try createDomRun(doc, surface);
        try label.addClass(css.Class.label);
        const description = try createDomRun(doc, label);
        try description.addClass(css.Class.test_label_description);
        var buttons: [4]*ui.Node = undefined;
        for (&buttons) |*button| {
            button.* = try createDomRun(doc, surface);
            try button.*.addClass(css.Class.action_label);
            try button.*.setAttribute("role", "button");
            try button.*.setHoverStyle(.{ .background = unfocused_selection_background });
        }
        template.* = .{
            .surface = surface,
            .indent = indent,
            .twistie = twistie,
            .glyph = glyph,
            .label = label,
            .description = description,
            .buttons = buttons,
        };
        return @ptrCast(template);
    }

    fn runInline(self: *TestingExplorerView, id: []const u8, element: *projection.Element) !void {
        if (std.mem.eql(u8, id, test_actions.refresh.id)) return self.service.refresh(self.window, test_id.root(element.id));
        if (std.mem.eql(u8, id, test_actions.cancel_refresh.id)) return self.service.cancelRefreshTests();
        for (test_actions.groups) |entry| {
            if (std.mem.eql(u8, id, entry.row.id)) return self.runRow(entry.group, element);
        }
    }

    fn inlineActions(self: *TestingExplorerView, element: *projection.Element, out: *[4]views.TitleAction) !usize {
        var count: usize = 0;
        if (test_id.parent(element.id) == null) {
            if (self.service.controllers.get(element.id)) |controller| {
                if (controller.capabilities & 2 != 0) {
                    out[count] = if (self.service.refreshing_count > 0) test_actions.cancel_refresh else test_actions.refresh;
                    count += 1;
                }
            }
        }
        var overlay: [3]keys.KeyValue = undefined;
        for (test_actions.groups, &overlay) |entry, *pair| pair.* = .{ .key = entry.capability, .value = .{ .boolean = self.profileFor(entry.group, element.id) != null } };
        if (self.widget) |*widget| if (widget.toolbar_services) |services| {
            var scope = OverlayContext{ .parent = services.keys.getContext(), .overlay = &overlay };
            var actions = try services.menu.getMenuActionsWithOptions(self.allocator, menu_ids.TestItem, scope.interface(), .{ .should_forward_args = true });
            defer actions.deinit();
            for (actions.groups) |group| {
                if (!std.mem.eql(u8, group.id, "inline")) continue;
                for (group.actions) |action| {
                    for (test_actions.groups) |entry| {
                        if (!std.mem.eql(u8, entry.row.id, action.id())) continue;
                        if (count == out.len) break;
                        out[count] = entry.row;
                        count += 1;
                    }
                }
            }
            return count;
        };
        for (test_actions.groups, overlay) |entry, pair| {
            if (!pair.value.boolean) continue;
            out[count] = entry.row;
            count += 1;
        }
        return count;
    }

    fn fillActionBar(self: *TestingExplorerView, template: *TestingExplorerDomTemplate, element: *projection.Element, show: bool, width: usize) !usize {
        var actions: [4]views.TitleAction = undefined;
        const count = if (show) try self.inlineActions(element, &actions) else 0;
        const start = width -| 1 -| count * css.action_width;
        for (template.buttons, 0..) |button, i| {
            if (i >= count) {
                try button.setStyle(.{ .display = .none });
                button.removeAttribute("data-test-action");
                continue;
            }
            const action = actions[i];
            try button.setStyle(.{ .left = .{ .cells = @floatFromInt(start + i * css.action_width) } });
            try button.setAttribute("data-test-action", action.id);
            try button.setAttribute("aria-label", action.label);
            var buf: [32]u8 = undefined;
            try setDomRunText(button, try std.fmt.bufPrint(&buf, " {s}", .{self.iconText(action.icon.?)}));
        }
        return if (count == 0) width else start;
    }

    fn appendChain(self: *TestingExplorerView, id: []const u8, buffer: *std.ArrayList(u8)) !void {
        const parent = test_id.parent(id) orelse return;
        if (test_id.parent(parent) == null) return;
        try self.appendChain(parent, buffer);
        const item = self.service.collection.getItem(parent) orelse return;
        if (buffer.items.len > 0) try buffer.appendSlice(self.allocator, " › ");
        try buffer.appendSlice(self.allocator, item.label);
    }

    /// Indent guides and parent disclosure icons use the same cell origin.
    fn renderExplorerElement(
        context: *anyopaque,
        element: list.Element,
        index: usize,
        template_ptr: *anyopaque,
        details: list.DomRowDetails,
    ) anyerror!void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const template: *TestingExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        const node: *const projection.Tree.Model.Node = @ptrCast(@alignCast(element));
        const element_data = node.element orelse return;
        const item = self.service.collection.getItem(element_data.id) orelse return;

        const sticky_highlight = details.sticky and (details.sticky_hovered or details.sticky_focused);
        var background = row_background;
        var bold = false;
        if (details.sticky) {
            if (sticky_highlight) {
                background = hover_background;
                bold = details.sticky_focused;
            }
        } else if (details.selected) {
            background = if (details.focused) focused_selection_background else unfocused_selection_background;
        } else if (details.hovered) {
            background = hover_background;
        }
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = background,
            .color = text_foreground,
            .bold = bold,
            .underline = details.sticky and details.sticky_last,
        });

        const tree_indent = self.tree.view.options.indent;
        const indent_width = (node.depth -| 1) * tree_indent;
        var indent_text: std.ArrayList(u8) = .empty;
        defer indent_text.deinit(self.allocator);
        for (0..indent_width) |cell| {
            if (details.render_indent_guides and cell % tree_indent == 0) {
                try indent_text.appendSlice(self.allocator, "│");
            } else {
                try indent_text.append(self.allocator, ' ');
            }
        }
        try template.indent.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = css.guide_left },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try setDomRunText(template.indent, indent_text.items);

        try template.twistie.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(css.guide_left + indent_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 2 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        const twistie_text = if (node.collapsible)
            self.iconText(icon_presentation.disclosureIcon(!node.collapsed))
        else
            " ";
        try setDomRunText(template.twistie, twistie_text);

        const state: types.TestResultState = if (item.expand == .busy_expanding or (types.boolean(item.item(), "busy") orelse false)) .running else self.service.results.stateById(element_data.id);
        const glyph: []const u8 = switch (state) {
            .passed => self.iconText(icon_presentation.codicon(codicons.Codicon.pass, "✓")),
            .failed => self.iconText(icon_presentation.codicon(codicons.Codicon.@"error", "×")),
            .errored => self.iconText(icon_presentation.codicon(codicons.Codicon.issues, "×")),
            .running => self.iconText(icon_presentation.codicon(codicons.Codicon.loading, "▶")),
            .queued => self.iconText(icon_presentation.codicon(codicons.Codicon.history, "◷")),
            .skipped => self.iconText(icon_presentation.codicon(codicons.Codicon.debugStepOver, "−")),
            .unset => self.iconText(icon_presentation.codicon(codicons.Codicon.circleOutline, "○")),
        };
        const glyph_color: ui.Color = switch (state) {
            .passed => passed_foreground,
            .failed, .errored => failed_foreground,
            else => pending_foreground,
        };
        try template.glyph.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(css.guide_left + indent_width + 2) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 2 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = glyph_color,
        });
        try setDomRunText(template.glyph, glyph);

        const show_actions = if (details.sticky) sticky_highlight else details.hovered or self.tree.view.focusIndex() == index;
        const end = try self.fillActionBar(template, element_data, show_actions, self.tree.view.widget.last_rect.w.snap());
        const label_left = css.guide_left + indent_width + 4;
        try template.label.setStyle(.{
            .left = .{ .cells = @floatFromInt(label_left) },
            .width = .{ .cells = @floatFromInt(end -| label_left) },
        });
        try self.setRowText(template.label, if (std.mem.trim(u8, item.label, " \t\n\r").len == 0) " " else item.label);
        var desc: std.ArrayList(u8) = .empty;
        defer desc.deinit(self.allocator);
        if (self.projection.flat) {
            try self.appendChain(element_data.id, &desc);
        } else if (types.string(item.item(), "description")) |description| try desc.appendSlice(self.allocator, description);
        if (self.service.results.durationById(element_data.id)) |duration| {
            if (desc.items.len > 0) try desc.appendSlice(self.allocator, ": ");
            const ms: f64 = @floatFromInt(duration);
            if (duration < 10) try desc.print(self.allocator, "{d:.1}ms", .{ms}) else if (duration < 1000) try desc.print(self.allocator, "{d}ms", .{duration}) else try desc.print(self.allocator, "{d:.1}s", .{ms / 1000});
        }
        if (desc.items.len > 0) try desc.insert(self.allocator, 0, ' ');
        try self.setRowText(template.description, desc.items);
    }

    /// Test labels are single-line text; the previous cell renderer mapped
    /// line breaks and tabs to a space before writing cells.
    fn setRowText(self: *TestingExplorerView, node: *ui.Node, text: []const u8) !void {
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(self.allocator);
        var index: usize = 0;
        while (index < text.len) {
            const decoded = ui.dom.decodeAt(text, index);
            if (decoded.len == 0) break;
            index += decoded.len;
            const cp: u21 = switch (decoded.cp) {
                '\n', '\r', '\t' => ' ',
                else => decoded.cp,
            };
            var buffer: [4]u8 = undefined;
            const length = std.unicode.utf8Encode(cp, &buffer) catch continue;
            try value.appendSlice(self.allocator, buffer[0..length]);
        }
        if (node.firstChild()) |text_node| {
            try text_node.setTextContent(value.items);
        } else {
            try node.setTextContent(value.items);
        }
    }
};

fn createDomRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn setDomRunText(span: *ui.Node, text: []const u8) !void {
    if (span.firstChild()) |text_node| {
        try text_node.setTextContent(text);
    } else {
        try span.setTextContent(text);
    }
}

test "View: test explorer sidebar toolbar retains valid actions in every state" {
    const allocator = std.testing.allocator;
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    var window: Window = .{ .io = std.testing.io };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 3 });
    defer ui_window.deinit();
    var registry = CommandRegistry.init(allocator);
    defer registry.deinit();
    const view = try TestingExplorerView.create(allocator, &service, &window, &ui_window, &registry);
    defer view.deinit();

    const sidebar = @import("../../../browser/parts/sidebar/sidebarPart.zig");
    const doc = ui_window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = sidebar.SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try part.pane.addPaneComposite(.{ .id = "testing", .name = "Testing", .order = 0 });
    part.visible = true;
    _ = try part.pane.openPaneComposite("testing", true);

    const pane = view.pane();
    const check = struct {
        fn toolbar(p: Pane, bar: *sidebar.SidebarPart, expected: []const []const u8) !void {
            const actions = p.title_actions(p.context);
            try std.testing.expectEqual(expected.len, actions.len);
            for (actions, expected) |action, id| {
                try std.testing.expectEqual(id.len, action.id.len);
                try std.testing.expectEqualStrings(id, action.id);
                try std.testing.expect(action.icon != null);
            }
            try bar.pane.setTitleActions(actions, &.{});
            try sidebar.renderTitle(bar, ui.Rect.fromFloats(0, 0, 40, 1), null);
            for (bar.pane.primary_actions.items, expected) |action, id| {
                try std.testing.expectEqualStrings(id, action.id);
            }
        }
    }.toolbar;

    try check(pane, &part, &.{ "testing.showMostRecentOutput", "testing.moreActions" });
    try std.testing.expect(!pane.title_actions(pane.context)[0].enabled);
    try service.interface().registerTestController("fixture", "Fixture", 2);
    try check(pane, &part, &.{ "testing.refreshTests", "testing.showMostRecentOutput", "testing.moreActions" });
    service.refreshing_count = 1;
    defer service.refreshing_count = 0;
    try check(pane, &part, &.{ "testing.cancelTestRefresh", "testing.showMostRecentOutput", "testing.moreActions" });
    service.refreshing_count = 0;
    const profile = try std.json.parseFromSlice(Value, allocator,
        \\{"controllerId":"fixture","profileId":1,"group":2,"label":"Run","isDefault":false}
    , .{});
    defer profile.deinit();
    try service.profiles.upsert(profile.value);
    try check(pane, &part, &.{ "testing.refreshTests", "testing.runSelected", "testing.showMostRecentOutput", "testing.moreActions" });
    const extra = try std.json.parseFromSlice(Value, allocator,
        \\[{"controllerId":"fixture","profileId":2,"group":2,"label":"Run 2"},
        \\ {"controllerId":"fixture","profileId":3,"group":4,"label":"Debug"},
        \\ {"controllerId":"fixture","profileId":4,"group":8,"label":"Coverage"}]
    , .{});
    defer extra.deinit();
    for (extra.value.array.items) |p| try service.profiles.upsert(p);
    try check(pane, &part, &.{ "testing.refreshTests", "testing.runSelected", "testing.runProfiles", "testing.debugSelected", "testing.coverageSelected", "testing.showMostRecentOutput", "testing.moreActions" });
    _ = try service.results.create("run", .null, false);
    try check(pane, &part, &.{ "testing.refreshTests", "testing.cancelRun", "testing.showMostRecentOutput", "testing.moreActions" });
    try std.testing.expect(pane.title_actions(pane.context)[2].enabled);
}

test "View: test explorer paints DOM rows, selection, hover and guides" {
    const allocator = std.testing.allocator;
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    var window: Window = .{ .io = std.testing.io };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 32, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var registry = CommandRegistry.init(allocator);
    defer registry.deinit();
    const view = try TestingExplorerView.create(allocator, &service, &window, &ui_window, &registry);
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const additions = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"op":0,"item":{"expand":3,"item":{"extId":"fixture","label":"Controller"}}},
        \\ {"op":0,"item":{"expand":3,"item":{"extId":"fixture\u0000suite","label":"Fixture"}}},
        \\ {"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000suite\u0000a","label":"Alpha"}}}]
    , .{});
    try service.collection.publishDiff("fixture", additions.array.items);
    view.tree.setFocus(true);

    const rect = ui.Rect.fromFloats(0, 0, 32, 6);
    try TestingExplorerView.mountBody(view, parent);
    try std.testing.expect(ui_window.document().classStyle(@backingInt(css.Class.label)).?.text_overflow.? == .ellipsis);
    const suite = view.projection.nodes.get("fixture\x00suite").?;
    _ = try view.tree.setCollapsed(suite, false, false);
    view.tree.view.setSelectionNode(try view.tree.model.getNode(suite));
    try service.profiles.upsert(try std.json.parseFromSliceLeaky(Value, a,
        \\{"controllerId":"fixture","profileId":1,"group":2,"label":"Run"}
    , .{}));
    try TestingExplorerView.renderBody(view, rect, true);
    try ui_window.paintFrame();

    const root_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(root_row);
    try std.testing.expectEqualStrings("  ▾ ○ Fixture                ▶", std.mem.trimEnd(u8, root_row, " "));
    const child_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(child_row);
    try std.testing.expectEqualStrings("      ○ Alpha", std.mem.trimEnd(u8, child_row, " "));
    try std.testing.expectEqual(ui.cell.packColor(focused_selection_background), ui_window.grid().bg[ui_window.grid().index(0, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(row_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);

    // DOM structure: body root -> row host -> scroll view -> viewport ->
    // content -> rows. The shared tree owns the row host and its templates.
    const content = explorerContent(view.tree_body.element.?);
    try std.testing.expectEqual(@as(usize, 2), contentChildren(content));
    try std.testing.expect(firstRowLabel(content).hasClass(css.Class.label));
    const held_row = content.firstChild().?;

    // Pointer hover stays owned by the tree: the row repaints with the hover
    // background and `onHover` indent guides become visible. Re-rendering
    // reuses the row host and its materialized row template.
    var move = ui.MouseEvent{ .kind = .move, .x = 2, .y = 1 };
    try std.testing.expect(try TestingExplorerView.handleMouse(view, &move, rect));
    try TestingExplorerView.renderBody(view, rect, true);
    try ui_window.paintFrame();
    try std.testing.expect(held_row == explorerContent(view.tree_body.element.?).firstChild().?);
    try std.testing.expectEqual(ui.cell.packColor(hover_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(2, 1)]);
    const hovered_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(hovered_row);
    try std.testing.expectEqualStrings("  │   ○ Alpha                ▶", std.mem.trimEnd(u8, hovered_row, " "));
    try std.testing.expect(firstRowLabel(explorerContent(view.tree_body.element.?)).hasClass(css.Class.label));
    try TestingExplorerView.onFilterText("alpha", view);
    try std.testing.expectEqual(2, view.tree.count());
    try TestingExplorerView.onFilterText("not found", view);
    try std.testing.expectEqual(0, view.tree.count());
    try TestingExplorerView.onFilterText("", view);
    try view.runAction("testing.viewAsList");
    try std.testing.expectEqual(1, view.tree.count());
    try view.runAction("testing.viewAsTree");
    try TestingExplorerView.onFilterText("alpha", view);
    try std.testing.expectEqual(2, view.tree.count());
}

/// `body root -> row host -> scroll view root -> viewport -> content`.
fn explorerContent(root: *ui.Node) *ui.Node {
    return root.firstChild().?.firstChild().?.firstChild().?.firstChild().?;
}

fn firstRowLabel(content: *ui.Node) *ui.Node {
    return content.firstChild().?.firstChild().?.firstChild().?.next.?.next.?.next.?;
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.firstChild();
    while (child) |current| : (child = current.next) count += 1;
    return count;
}

test "Test Explorer: projects only populated controllers and sorts siblings by location" {
    const a = std.testing.allocator;
    var service = TestService.init(a, std.testing.io);
    defer service.deinit();
    var window: Window = .{ .io = std.testing.io };
    var surface = try ui.Window.init(a, .{ .cols = 40, .rows = 8 });
    defer surface.deinit();
    var registry = CommandRegistry.init(a);
    defer registry.deinit();
    const view = try TestingExplorerView.create(a, &service, &window, &surface, &registry);
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const additions = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[{"op":0,"item":{"expand":3,"item":{"extId":"fixture","label":"Fixture"}}},
        \\ {"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000b","label":"A","uri":{"path":"/a"},"range":{"startLineNumber":5}}}},
        \\ {"op":0,"item":{"expand":3,"item":{"extId":"fixture\u0000a","label":"Z","uri":{"path":"/a"},"range":{"startLineNumber":2}}}},
        \\ {"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000a\u0000aa","label":"aa"}}}]
    , .{});
    try service.collection.publishDiff("fixture", additions.array.items);
    try std.testing.expectEqual(2, view.tree.count());
    try std.testing.expectEqualStrings("fixture\x00a", view.tree.view.selectedElement().?.id);
    const suite = view.projection.nodes.get("fixture\x00a").?;
    try std.testing.expect(try view.tree.setCollapsed(suite, false, false));
    try std.testing.expectEqual(3, view.tree.count());
    const second = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[{"op":0,"item":{"expand":3,"item":{"extId":"other","label":"Other"}}},
        \\ {"op":0,"item":{"expand":0,"item":{"extId":"other\u0000c","label":"c"}}}]
    , .{});
    try service.collection.publishDiff("other", second.array.items[0..1]);
    try std.testing.expectEqual(3, view.tree.count());
    try service.collection.publishDiff("other", second.array.items[1..]);
    try std.testing.expectEqual(6, view.tree.count());
    service.collection.removeController("other");
    try std.testing.expectEqual(3, view.tree.count());
}
