// Port of `src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.ts`
// (read-only terminal subset).
//
// The portable view model, filter resolution, pagination, merge-base/ref-color
// map, incoming/outgoing nodes and list/tree change children keep the upstream
// shape. The browser tree/quick-pick/menu layer is replaced by a `ui` DOM list:
// rows are absolute 1-cell nodes, mouse/focus events go through the DOM, and the
// result is composited through `ui.Window`. Terminal adaptations:
// - history items share the delayed pointer hover group. The terminal
//   paints plain text next to the sidebar (no markdown/avatars/commands);
// - one click selects and a second click on the selected commit toggles
//   expansion. Open Changes passes a typed source to IEditorService in
//   place of the browser's internal _workbench.openMultiDiffEditor command.
//   Incoming and outgoing comparisons use the graph's resolved merge base.
//   Hosts without a command registry can show a picker instead;
// - initial history loading, pagination and the reference picker await reads on
//   the window executor. The published graph and change rows stand in for
//   AsyncDataTree's children until the replacement page arrives. Ref
//   resolution and cursor reveal remain synchronous.
// - the tree mode compresses single-child folders like `scm.compactFolders`.
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const Allocator = std.mem.Allocator;
const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const OverlayContext = @import("../../../../platform/contextkey/browser/contextKeyService.zig").OverlayContext;
const MenuService = @import("../../../../platform/actions/common/menuService.zig").MenuService;
const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;

const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const scm = @import("../common/scm.zig");
const command_api = @import("../../../../platform/commands/common/commands.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const history_source = @import("../../multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").ScmHistoryItemResolver;
const history = @import("../common/history.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");
const scm_history = @import("./scmHistory.zig");
const resource_tree = @import("../../../../base/common/resourceTree.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const views = @import("../../../common/views.zig");
const css = @import("./media/scm_css.zig");
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");
const theme_colors_mod = @import("../../../browser/themeColors.zig");

pub const HISTORY_VIEW_PANE_ID = "workbench.scm.history";
pub const PICK_HISTORY_ITEM_REFS_ACTION_ID = "workbench.scm.action.graph.pickHistoryItemRefs";
pub const REVEAL_CURRENT_HISTORY_ITEM_ACTION_ID = "workbench.scm.action.graph.revealCurrentHistoryItem";
pub const GRAPH_MENU_ACTION_ID = "workbench.scm.action.graph.showMenu";
pub const REFRESH_GRAPH_ACTION_ID = "workbench.scm.action.graph.refresh";
pub const SET_LIST_VIEW_MODE_ACTION_ID = "workbench.scm.action.graph.setListViewMode";
pub const SET_TREE_VIEW_MODE_ACTION_ID = "workbench.scm.action.graph.setTreeViewMode";
pub const fetch_glyph: u21 = '⇣';
pub const open_changes_glyph: u21 = '▤';

pub fn registerMenus(registry: *actions.MenuRegistry) !void {
    inline for (.{
        .{ SET_LIST_VIEW_MODE_ACTION_ID, "View as List", "list", 1 },
        .{ SET_TREE_VIEW_MODE_ACTION_ID, "View as Tree", "tree", 2 },
    }) |entry| try registry.appendMenuItem(actions.menu_ids.SCMHistoryTitle, .{
        .command = .{ .id = entry[0], .title = entry[1], .toggled = &.{ .Equals = .{ .key = "scmHistoryViewMode", .value = .{ .string = entry[2] } } } },
        .group = "9_viewmode",
        .order = entry[3],
    });
}

pub fn appendSecondary(menu: *Menu, service: *MenuService, parent: keys.IContext, view: *const SCMHistoryViewPane) !void {
    var context = OverlayContext{ .parent = parent, .overlay = &.{
        .{ .key = "view", .value = .{ .string = HISTORY_VIEW_PANE_ID } },
        .{ .key = "scmHistoryViewMode", .value = .{ .string = @tagName(view.viewMode()) } },
    } };
    try menu.appendMenuActions(service, actions.menu_ids.SCMHistoryTitle, context.interface(), true);
}

pub const ViewMode = enum { list, tree };

pub const Config = struct {
    page_size: usize = 50,
    page_on_scroll: bool = true,
    badges_all: bool = false,
    show_incoming_changes: bool = true,
    show_outgoing_changes: bool = true,
    default_view_mode: ViewMode = .list,
    compact_folders: bool = true,
    short_hash_length: usize = 7,
    always_show_actions: bool = false,

    pub fn read(service: IConfigurationService) Config {
        var config = Config{};
        if (service.getValue("scm.graph.pageSize")) |value| {
            if (value.* == .integer) config.page_size = @intCast(std.math.clamp(value.integer, 1, 1000));
        }
        if (service.getValue("git.commitShortHashLength")) |value| {
            if (value.* == .integer) config.short_hash_length = @intCast(@max(value.integer, 1));
        }
        config.page_on_scroll = service.getBool("scm.graph.pageOnScroll", config.page_on_scroll);
        config.badges_all = std.mem.eql(u8, service.getString("scm.graph.badges") orelse "filter", "all");
        config.show_incoming_changes = service.getBool("scm.graph.showIncomingChanges", config.show_incoming_changes);
        config.show_outgoing_changes = service.getBool("scm.graph.showOutgoingChanges", config.show_outgoing_changes);
        config.default_view_mode = if (std.mem.eql(u8, service.getString("scm.defaultViewMode") orelse "list", "list")) .list else .tree;
        config.compact_folders = service.getBool("scm.compactFolders", config.compact_folders);
        config.always_show_actions = service.getBool("scm.alwaysShowActions", config.always_show_actions);
        return config;
    }
};

pub const Host = struct {
    layout: ?*const @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService = null,
    editors: @import("../../../services/editor/common/editorService.zig").IEditorService,
    statusbar: ?@import("../../../services/statusbar/browser/statusbar.zig").IStatusbarService = null,
    window: ?*dispatch.Queue = null,
    configuration: ?*const IConfigurationService = null,
};

/// SCMHistoryViewPane._onDidOpen. A single-sided change opens the
/// provider's resource directly. URI labels and both sides of a comparison
/// are borrowed only until the editor service starts the request.
pub fn openHistoryItemChange(allocator: Allocator, editors: @import("../../../services/editor/common/editorService.zig").IEditorService, item: *const history.ISCMHistoryItem, change: *const history.ISCMHistoryItemChange) !void {
    const display = if (std.mem.eql(u8, item.id, history.SCMIncomingHistoryItemId))
        "Incoming Changes"
    else if (std.mem.eql(u8, item.id, history.SCMOutgoingHistoryItemId))
        "Outgoing Changes"
    else
        item.display_id orelse item.id;
    const parent = if (item.parent_ids.len > 0) item.parent_ids[0] else "undefined";
    const parent_display = if (item.parent_ids.len > 0 and item.display_id != null)
        parent[0..@min(parent.len, item.display_id.?.len)]
    else
        parent;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (change.original_uri) |original| {
        const lhs = try std.Uri.parse(original);
        const label = try resourceLabel(a, lhs, parent_display);
        if (change.modified_uri) |modified| {
            const rhs = try std.Uri.parse(modified);
            return editors.openDiff(.{ .labeled_resource = .{ .resource = lhs, .label = label } }, .{ .labeled_resource = .{
                .resource = rhs,
                .label = try resourceLabel(a, rhs, display),
            } });
        }
        return editors.requestOpenResourceUri(lhs, label);
    }
    if (change.modified_uri) |modified| {
        const rhs = try std.Uri.parse(modified);
        try editors.requestOpenResourceUri(rhs, try resourceLabel(a, rhs, display));
    }
}

fn resourceLabel(allocator: Allocator, uri: std.Uri, version: []const u8) ![]u8 {
    const path = try @import("../../../../base/common/stdUri.zig").path(uri, allocator);
    return std.fmt.allocPrint(allocator, "{s} ({s})", .{ std.fs.path.basename(path), version });
}

const FilterKind = enum { auto, all, selected };

const LoadMore = union(enum) {
    no,
    yes,
    cursor: []const u8,
};

const Row = union(enum) {
    history_item: usize,
    change: struct { vm: usize, change: *const history.ISCMHistoryItemChange, depth: usize },
    folder: struct { name: []const u8, key: []const u8, depth: usize, vm: usize },
    load_more: struct { vm: usize },
    welcome,
};

const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const QuickPickItem = @import("../../../../platform/quickinput/common/quickInput.zig").QuickPickItem;

const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");

pub const SCMHistoryViewPane = struct {
    pub const ID = HISTORY_VIEW_PANE_ID;

    quick_input: ?*QuickInputService = null,
    ref_picker: ?*HistoryItemRefPicker = null,

    allocator: Allocator,
    provider: ?*history.ISCMHistoryProvider = null,
    scm_view_service: ?scm.ISCMViewService = null,
    commands: ?*command_api.CommandRegistry = null,
    ref_reaction: ?*runOnChangeModule.RunOnChange(?history.ISCMHistoryItemRef, void) = null,
    refs_reaction: ?*runOnChangeModule.RunOnChange(history.ISCMHistoryItemRefsChangeEvent, void) = null,
    current_ref_id: ?[]u8 = null,
    host: Host,
    config: Config = .{},
    storage: ?storage_mod.IStorageService = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    color_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_icons: *const file_icon.FileIconThemeData = &.{},
    file_icon_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    arena: std.heap.ArenaAllocator,
    changes_arena: std.heap.ArenaAllocator,
    graph_arena: std.heap.ArenaAllocator,
    history_items: std.ArrayList(history.ISCMHistoryItem) = .empty,
    page_job: ?*PageJob = null,
    history_exhausted: bool = false,
    view_models: []const history.ISCMHistoryItemViewModel = &.{},
    filter_kind: FilterKind = .auto,
    filter_ids: std.ArrayList([]u8),
    filter_refs: []const history.ISCMHistoryItemRef = &.{},
    merge_base: ?[]const u8 = null,
    view_mode: ViewMode = .list,
    loaded_pages: usize = 1,
    load_more: LoadMore = .no,

    rows: std.ArrayList(Row),
    selection: usize = 0,
    selection_active: bool = false,
    /// Independent focus row for listSelectionNavigation's updateFocus.
    focus_index: ?usize = null,
    selection_slice: [1]usize = .{0},
    scroll: usize = 0,
    visible_rows: usize = 0,

    expanded: std.StringHashMap(void),
    collapsed_folders: std.StringHashMap(void),
    changes: std.StringHashMap([]const history.ISCMHistoryItemChange),

    body: ViewBody = .{},
    row_host: ?ui.RowHost = null,
    render_signature: u64 = 0,
    revision: u64 = 0,

    outdated: bool = false,
    last_error: ?anyerror = null,
    filter_label_buf: [64]u8 = undefined,
    filter_label_len: usize = 0,
    actions: [7]views.TitleAction = undefined,

    hovered_row: ?usize = null,
    hovered_action: bool = false,
    list_focused: bool = false,
    list_focus: list_service.ListFocus,
    hover_content: ?[]u8 = null,
    hover: ViewBody = .{},
    last_rect: ui.Rect = ui.Rect.fromFloats(0, 0, 0, 0),
    ui_window: ?*ui.Window = null,
    delayed_hover: @import("../../../../platform/hover/browser/hoverService.zig").DelayedHover = .{},

    pub fn attachHoverWindow(self: *SCMHistoryViewPane, win: ?*ui.Window) void {
        self.clearHover();
        self.ui_window = win;
    }

    fn showHover(context: *anyopaque) void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        if (self.host.layout == null) return;
        const target = self.ui_window orelse return;
        self.updateHover() catch |err| {
            std.log.scoped(.scm).err("SCM history hover render failed: {s}", .{@errorName(err)});
            return;
        };
        target.requestPresentation();
    }

    fn updateHover(self: *SCMHistoryViewPane) !void {
        const layout = self.host.layout orelse return;
        const container = layout.getContainer(null) orelse return;
        const sidebar = layout.getPartBounds(.sidebar) orelse return;
        const position = layout.getSideBarPosition();
        // The terminal pointer hover occupies the space adjacent to the
        // sidebar, including any panel that shares the editor column.
        const cols: f64 = @floatFromInt((self.ui_window orelse return).grid().cols);
        const left = if (position == .left) sidebar.floatRight() else 0;
        const right = if (position == .left) cols else sidebar.floatX();
        const column = ui.Rect.fromFloats(left, sidebar.floatY(), @max(0, right - left), sidebar.floatH());
        try self.renderHover(container, column, position);
    }

    pub fn init(allocator: Allocator, host: Host, storage: ?storage_mod.IStorageService) !*SCMHistoryViewPane {
        const self = try allocator.create(SCMHistoryViewPane);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .list_focus = .init(allocator),
            .host = host,
            .storage = storage,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .changes_arena = std.heap.ArenaAllocator.init(allocator),
            .graph_arena = std.heap.ArenaAllocator.init(allocator),
            .filter_ids = .empty,
            .rows = .empty,
            .expanded = std.StringHashMap(void).init(allocator),
            .collapsed_folders = std.StringHashMap(void).init(allocator),
            .changes = std.StringHashMap([]const history.ISCMHistoryItemChange).init(allocator),
        };
        self.delayed_hover.bind(host.window, self, showHover);
        self.view_mode = self.loadViewMode();
        self.updateFilterLabel();
        return self;
    }

    pub fn deinit(self: *SCMHistoryViewPane) void {
        if (self.color_listener) |listener| listener.dispose();
        if (self.file_icon_listener) |listener| listener.dispose();
        self.attachHoverWindow(null);
        if (self.ref_reaction) |reaction| reaction.destroy();
        self.ref_reaction = null;
        if (self.refs_reaction) |reaction| reaction.destroy();
        self.refs_reaction = null;
        if (self.current_ref_id) |id| self.allocator.free(id);
        self.current_ref_id = null;
        if (self.takePageJob()) |job| job.cancel();
        self.list_focus.deinit();
        if (self.ref_picker) |picker| picker.input.hideSession(picker);
        self.clearOwnedKeys(&self.expanded);
        self.clearOwnedKeys(&self.collapsed_folders);
        self.expanded.deinit();
        self.collapsed_folders.deinit();
        self.changes.deinit();
        for (self.filter_ids.items) |id| self.allocator.free(id);
        self.filter_ids.deinit(self.allocator);
        if (self.row_host) |*host| {
            host.destroy();
            host.deinit();
            self.row_host = null;
        }
        self.body.deinit();
        self.arena.deinit();
        self.changes_arena.deinit();
        self.graph_arena.deinit();
        self.rows.deinit(self.allocator);
        self.* = undefined;
    }

    const HistoryItemRefPicker = struct {
        view: *SCMHistoryViewPane,
        input: *QuickInputService,
        // The worker builds the references in this arena. After it completes,
        // the session borrows their labels, icons and IDs until onHide.
        arena: std.heap.ArenaAllocator,
        request: history.HistoryItemRefsRequest = undefined,
        completion: dispatch.Task = .{},
        future: ?std.Io.Future(void) = null,
        result: anyerror![]history.ISCMHistoryItemRef = error.Canceled,

        fn load(self: *HistoryItemRefPicker, provider: *history.ISCMHistoryProvider) !void {
            const allocator = self.arena.allocator();
            if (self.view.host.window) |window| if (provider.capture_history_item_refs_fn) |capture| {
                self.request = try capture(provider.context, allocator);
                self.completion = .{ .queue = window, .context = self, .run = onLoaded, .progress = true };
                self.future = try window.io.concurrent(run, .{self});
                return;
            };
            try self.setItems(try provider.provideHistoryItemRefs(allocator, null));
        }

        fn run(self: *HistoryItemRefPicker) void {
            defer self.completion.post();
            dispatch.workerCall(self.completion.queue.?.io, read, .{self}) catch {};
        }

        fn read(self: *HistoryItemRefPicker) !void {
            self.result = self.request.read(self.request.context, self.arena.allocator(), self.completion.queue.?.workerIo());
        }

        fn onLoaded(context: *anyopaque, _: i64, _: bool) bool {
            const self: *HistoryItemRefPicker = @ptrCast(@alignCast(context));
            self.future.?.await(self.completion.queue.?.io);
            self.future = null;
            const refs = self.result catch |err| {
                self.fail(err);
                return true;
            };
            self.setItems(refs) catch |err| self.fail(err);
            return true;
        }

        fn fail(self: *HistoryItemRefPicker, err: anyerror) void {
            self.view.last_error = err;
            if (self.view.host.statusbar) |statusbar| statusbar.showHint(@errorName(err));
            self.input.hideSession(self);
        }

        fn categoryLessThan(_: void, a: history.ISCMHistoryItemRef, b: history.ISCMHistoryItemRef) bool {
            return std.mem.lessThan(u8, a.category orelse "", b.category orelse "");
        }

        fn refItem(ref: history.ISCMHistoryItemRef) QuickPickItem {
            return .{ .item = .{
                .id = ref.id,
                .label = ref.name,
                .description = ref.description orelse "",
                .icon = if (ref.icon) |icon| refIcon(icon) else null,
            } };
        }

        fn setItems(self: *HistoryItemRefPicker, refs: []history.ISCMHistoryItemRef) !void {
            const allocator = self.arena.allocator();
            var items: std.ArrayList(QuickPickItem) = .empty;
            var selected: std.ArrayList([]const u8) = .empty;
            try items.append(allocator, .{ .item = .{ .id = "all", .label = "All", .description = "All history item references" } });
            try items.append(allocator, .{ .item = .{ .id = "auto", .label = "Auto", .description = "Current history item reference(s)" } });

            // Stable grouping preserves the provider's ordering within each category.
            support_sort.stable(history.ISCMHistoryItemRef, refs, {}, categoryLessThan);
            switch (self.view.filter_kind) {
                .all => try selected.append(allocator, "all"),
                .auto => try selected.append(allocator, "auto"),
                .selected => {
                    try items.append(allocator, .{ .separator = .{} });
                    for (refs) |ref| {
                        if (!self.view.isHistoryItemInFilter(ref.id)) continue;
                        try items.append(allocator, refItem(ref));
                        try selected.append(allocator, ref.id);
                    }
                },
            }
            var category: ?[]const u8 = null;
            for (refs) |ref| {
                if (self.view.filter_kind == .selected and self.view.isHistoryItemInFilter(ref.id)) continue;
                const label = ref.category orelse "";
                if (category == null or !std.mem.eql(u8, category.?, label)) {
                    category = label;
                    try items.append(allocator, .{ .separator = .{ .label = label } });
                }
                try items.append(allocator, refItem(ref));
            }
            _ = try self.input.updateSession(self, .{ .items = items.items, .selected_ids = selected.items, .busy = false });
        }

        fn isMode(id: []const u8) bool {
            return std.mem.eql(u8, id, "all") or std.mem.eql(u8, id, "auto");
        }

        fn onSelection(context: *anyopaque, ids: []const []const u8) void {
            const self: *HistoryItemRefPicker = @ptrCast(@alignCast(context));
            if (ids.len < 2) return;
            // QuickPick appends the newly checked ID. A mode replaces all
            // checks, while checking a reference removes the previous mode.
            const last = ids.len - 1;
            const selected = if (isMode(ids[last])) ids[last..] else if (isMode(ids[0])) ids[1..] else return;
            _ = self.input.updateSession(self, .{ .selected_ids = selected }) catch |err| self.fail(err);
        }

        fn onAccept(context: *anyopaque, _: []const u8, ids: []const []const u8) void {
            const self: *HistoryItemRefPicker = @ptrCast(@alignCast(context));
            defer self.input.hideSession(self);
            if (ids.len == 0) return;
            if (std.mem.eql(u8, ids[0], "all")) {
                self.view.setFilterAll();
            } else if (std.mem.eql(u8, ids[0], "auto")) {
                self.view.setFilterAuto();
            } else {
                self.view.setFilterRefs(ids) catch |err| {
                    self.view.last_error = err;
                    if (self.view.host.statusbar) |statusbar| statusbar.showHint(@errorName(err));
                };
            }
        }

        fn onHide(context: *anyopaque) void {
            const self: *HistoryItemRefPicker = @ptrCast(@alignCast(context));
            if (self.future) |*future| {
                self.completion.detach();
                future.cancel(self.completion.queue.?.io);
            }
            if (self.view.ref_picker == self) self.view.ref_picker = null;
            self.arena.deinit();
            self.view.allocator.destroy(self);
        }
    };

    pub fn pickHistoryItemRef(self: *SCMHistoryViewPane) !void {
        const input = self.quick_input orelse return;
        const provider = self.provider orelse return;
        const picker = try self.allocator.create(HistoryItemRefPicker);
        picker.* = .{
            .view = self,
            .input = input,
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        };
        input.showSession(.{
            .placeholder = "Select one/more history item references to view, type to filter",
            .can_select_many = true,
            .sort_by_label = true,
            .busy = true,
        }, .{
            .context = picker,
            .on_selection = HistoryItemRefPicker.onSelection,
            .on_accept = HistoryItemRefPicker.onAccept,
            .on_hide = HistoryItemRefPicker.onHide,
        }) catch |err| {
            HistoryItemRefPicker.onHide(picker);
            return err;
        };
        self.ref_picker = picker;
        errdefer input.hideSession(picker);
        try picker.load(provider);
    }

    pub fn refreshAction(self: *SCMHistoryViewPane) !void {
        self.outdated = false;
        try self.refresh(.reload);
    }

    pub fn setProvider(self: *SCMHistoryViewPane, provider: ?*history.ISCMHistoryProvider) void {
        if (self.provider != provider) {
            if (self.ref_picker) |picker| picker.input.hideSession(picker);
            self.clearGraph(.reload);
        }
        if (self.ref_reaction) |reaction| reaction.destroy();
        self.ref_reaction = null;
        if (self.refs_reaction) |reaction| reaction.destroy();
        self.refs_reaction = null;
        self.setCurrentRefId(if (provider) |value| if (value.currentRef()) |ref| ref.id else null else null);
        self.provider = provider;
        if (provider) |value| {
            if (value.history_item_ref) |current_ref| {
                self.ref_reaction = runOnChangeModule.runOnChange(
                    ?history.ISCMHistoryItemRef,
                    void,
                    self.allocator,
                    current_ref,
                    self,
                    onCurrentRefChanged,
                ) catch null;
            }
            if (value.history_item_ref_changes) |changes| {
                self.refs_reaction = runOnChangeModule.runOnChange(
                    history.ISCMHistoryItemRefsChangeEvent,
                    void,
                    self.allocator,
                    changes,
                    self,
                    onRefChanges,
                ) catch null;
            }
        }
        self.updateFilterLabel();
        self.refresh(.reload) catch {};
    }

    fn setCurrentRefId(self: *SCMHistoryViewPane, next_id: ?[]const u8) void {
        if (self.current_ref_id) |old| self.allocator.free(old);
        self.current_ref_id = if (next_id) |id| self.allocator.dupe(u8, id) catch null else null;
    }

    /// Upstream `SCMHistoryViewPane` observes `historyItemRef?.id` separately
    /// from `historyItemRefChanges` so checkouts and detached HEAD moves reload
    /// the Graph even when the branch/tag ref list delta is empty.
    fn onCurrentRefChanged(
        self: *SCMHistoryViewPane,
        value: ?history.ISCMHistoryItemRef,
        _: ?history.ISCMHistoryItemRef,
        _: []const void,
    ) !void {
        const next_id: ?[]const u8 = if (value) |ref| ref.id else null;
        const same = if (self.current_ref_id) |prev|
            (if (next_id) |next| std.mem.eql(u8, prev, next) else false)
        else
            next_id == null;
        if (same) return;
        self.setCurrentRefId(next_id);
        self.refresh(.reload) catch {};
        self.outdated = false;
    }

    fn onRefChanges(
        self: *SCMHistoryViewPane,
        value: history.ISCMHistoryItemRefsChangeEvent,
        _: history.ISCMHistoryItemRefsChangeEvent,
        _: []const void,
    ) !void {
        self.onHistoryItemRefsChanged(value.silent);
    }

    pub fn setConfig(self: *SCMHistoryViewPane, config: Config) void {
        const mode_changed = config.default_view_mode != self.config.default_view_mode;
        self.config = config;
        if (mode_changed) {
            self.view_mode = self.loadViewMode();
            self.rebuildRows() catch {};
        }
        self.revision += 1;
    }

    fn refIcon(icon: history.RefIcon) icon_presentation.Icon {
        return switch (icon) {
            .head => icon_presentation.codicon(codicons.Codicon.target, "H"),
            .branch => icon_presentation.codicon(codicons.Codicon.gitBranch, "B"),
            .remote => icon_presentation.codicon(codicons.Codicon.cloud, "R"),
            .tag => icon_presentation.codicon(codicons.Codicon.tag, "T"),
        };
    }

    fn iconText(self: *const SCMHistoryViewPane, value: icon_presentation.Icon) []const u8 {
        return if (self.theme) |palette| palette.icon(value) else value.fallback;
    }

    pub fn setThemeColors(self: *SCMHistoryViewPane, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.revision += 1;
    }

    pub fn onFileIconThemeChanged(self: *SCMHistoryViewPane) !void {
        self.revision += 1;
    }

    pub fn setViewMode(self: *SCMHistoryViewPane, mode: ViewMode) void {
        if (self.view_mode == mode) return;
        self.view_mode = mode;
        self.storeViewMode(mode);
        self.rebuildRows() catch {};
        self.revision += 1;
    }

    pub fn viewMode(self: *const SCMHistoryViewPane) ViewMode {
        return self.view_mode;
    }

    pub fn setFilterAuto(self: *SCMHistoryViewPane) void {
        self.filter_kind = .auto;
        self.clearFilterIds();
        self.resetAndRefresh();
    }

    pub fn setFilterAll(self: *SCMHistoryViewPane) void {
        self.filter_kind = .all;
        self.clearFilterIds();
        self.resetAndRefresh();
    }

    pub fn setFilterRefs(self: *SCMHistoryViewPane, ids: []const []const u8) !void {
        // The picker owns its checks until hide. Copy the entire selection
        // before replacing the previous filter, including on allocation failure.
        var next = try std.ArrayList([]u8).initCapacity(self.allocator, ids.len);
        errdefer {
            for (next.items) |id| self.allocator.free(id);
            next.deinit(self.allocator);
        }
        for (ids) |id| next.appendAssumeCapacity(try self.allocator.dupe(u8, id));
        self.clearFilterIds();
        self.filter_ids.deinit(self.allocator);
        self.filter_ids = next;
        self.filter_kind = .selected;
        self.resetAndRefresh();
    }

    pub fn filterLabel(self: *const SCMHistoryViewPane) []const u8 {
        return self.filter_label_buf[0..self.filter_label_len];
    }

    pub fn filterKind(self: *const SCMHistoryViewPane) FilterKind {
        return self.filter_kind;
    }

    pub fn filterRefs(self: *const SCMHistoryViewPane) []const history.ISCMHistoryItemRef {
        return self.filter_refs;
    }

    pub fn isOutdated(self: *const SCMHistoryViewPane) bool {
        return self.outdated;
    }

    pub fn hasCurrentHistoryItem(self: *const SCMHistoryViewPane) bool {
        if (self.provider) |provider| {
            const current = provider.currentRef() orelse return false;
            return self.isHistoryItemInFilter(current.id);
        }
        return false;
    }

    /// Background ref changes keep the scrolled view stable and show the
    /// upstream "Outdated" badge; explicit refreshes restart from the top.
    pub fn onHistoryItemRefsChanged(self: *SCMHistoryViewPane, silent: bool) void {
        if (silent and self.scroll > 0) {
            self.outdated = true;
            self.revision += 1;
            return;
        }
        self.refresh(.reload) catch {};
        self.outdated = false;
    }

    pub fn refresh(self: *SCMHistoryViewPane, kind: RefreshKind) !void {
        if (kind == .more) return self.fetchNextPage();
        const previous = self.takePageJob();
        defer if (previous) |job| job.cancel();
        self.history_items = .empty;
        self.history_exhausted = false;
        const provider = self.provider orelse {
            self.view_models = &.{};
            self.rows.clearRetainingCapacity();
            self.rows.append(self.allocator, .welcome) catch {};
            self.revision += 1;
            return;
        };
        self.last_error = null;
        // Clear the data source, not the tree. As in AsyncDataTree.doRefreshNode,
        // the current children remain interactive until setChildren. The graph
        // owns its cloned items independently of this request's arena.
        _ = self.arena.reset(.retain_capacity);
        self.filter_refs = &.{};
        self.merge_base = null;

        const arena = self.arena.allocator();
        const current = provider.currentRef();
        const remote = provider.remoteRef();

        const filter_refs = self.resolveFilter(arena, provider) catch |err| blk: {
            self.last_error = err;
            break :blk &.{};
        };
        self.filter_refs = filter_refs;
        self.updateFilterLabel();

        if (current != null and remote != null and self.merge_base == null) {
            self.merge_base = provider.resolveHistoryItemRefsCommonAncestor(
                arena,
                &.{ current.?.name, remote.?.name },
            ) catch |err| blk: {
                self.last_error = err;
                break :blk null;
            };
        }

        if (kind == .reload) {
            self.loaded_pages = 1;
            if (self.host.window != null and provider.capture_history_items_fn != null) {
                // Like the upstream data source, start the first history request
                // without blocking the view (or mounting the workbench).
                self.loaded_pages = 0;
                self.load_more = .no;
                if (self.rows.items.len == 0) {
                    try self.rows.append(self.allocator, .welcome);
                    self.clampSelection();
                }
                try self.fetchNextPage();
                self.revision += 1;
                return;
            }
        }

        var ref_ids: std.ArrayList([]const u8) = .empty;
        for (filter_refs) |ref| {
            try ref_ids.append(arena, ref.revision orelse ref.id);
        }
        const all_refs = self.filter_kind == .all;
        const page_size = @max(self.config.page_size, 1);
        const wanted = page_size * @max(self.loaded_pages, 1);

        var items: std.ArrayList(history.ISCMHistoryItem) = .empty;
        var pages: usize = 0;
        const cursor: ?[]const u8 = if (kind == .cursor) blk: {
            switch (self.load_more) {
                .cursor => |value| break :blk value,
                else => break :blk null,
            }
        } else null;

        while (pages < 20) : (pages += 1) {
            const options = history.ISCMHistoryOptions{
                .history_item_refs = ref_ids.items,
                .limit = .{ .count = wanted },
                .skip = if (kind == .cursor) items.items.len else null,
                .all_refs = all_refs,
            };
            const page = provider.provideHistoryItems(arena, options) catch |err| {
                self.last_error = err;
                break;
            };
            if (page.len == 0) break;
            try items.appendSlice(arena, page);
            if (cursor) |needle| {
                var found = false;
                for (page) |item| {
                    if (std.mem.eql(u8, item.id, needle)) {
                        found = true;
                        break;
                    }
                }
                if (found) break;
                if (page.len < wanted) break;
            } else {
                break;
            }
        }

        self.history_items.items = items.items;
        self.history_items.capacity = items.capacity;
        self.history_exhausted = items.items.len < wanted;
        try self.publishGraph(kind);
    }

    fn clearGraph(self: *SCMHistoryViewPane, kind: RefreshKind) void {
        self.clearHover();
        self.view_models = &.{};
        self.rows.clearRetainingCapacity();
        _ = self.graph_arena.reset(.retain_capacity);
        if (kind != .more) {
            self.changes.clearRetainingCapacity();
            _ = self.changes_arena.reset(.retain_capacity);
        }
    }

    fn publishGraph(self: *SCMHistoryViewPane, kind: RefreshKind) !void {
        const provider = self.provider orelse return;
        self.clearGraph(kind);
        const arena = self.graph_arena.allocator();
        const current = provider.currentRef();
        const remote = provider.remoteRef();
        const base = provider.baseRef();
        var color_map = scm_history.ColorMap.init(arena);
        if (current) |ref| try color_map.put(ref.id, ref.color);
        if (remote) |ref| try color_map.put(ref.id, ref.color);
        if (base) |ref| try color_map.put(ref.id, ref.color);
        for (self.filter_refs) |ref| if (!color_map.contains(ref.id)) try color_map.put(ref.id, null);
        const add_incoming = self.config.show_incoming_changes and
            self.filter_refs.len > 0 and remote != null and
            self.isHistoryItemInFilter(remote.?.id);
        const add_outgoing = self.config.show_outgoing_changes and
            self.filter_refs.len > 0 and current != null and
            self.isHistoryItemInFilter(current.?.id);
        const view_models = scm_history.toISCMHistoryItemViewModelArray(
            arena,
            self.history_items.items,
            &color_map,
            current,
            remote,
            base,
            add_incoming,
            add_outgoing,
            self.merge_base,
        ) catch |err| blk: {
            self.last_error = err;
            break :blk &.{};
        };
        self.view_models = view_models;
        self.load_more = .no;
        try self.rebuildRows();
        if (kind == .reload) self.scroll = 0;
        self.clampSelection();
        self.revision += 1;
    }

    const PageJob = struct {
        arena: std.heap.ArenaAllocator,
        request: history.HistoryItemsRequest,
        completion: dispatch.Task,
        future: std.Io.Future(void) = undefined,
        result: anyerror![]history.ISCMHistoryItem = error.Canceled,
        limit: usize,

        fn read(job: *PageJob) !void {
            job.result = job.request.read(job.request.context, job.arena.allocator(), job.completion.queue.?.workerIo());
        }

        fn run(job: *PageJob) void {
            defer job.completion.post();
            dispatch.workerCall(job.completion.queue.?.io, read, .{job}) catch {};
        }

        fn cancel(job: *PageJob) void {
            job.future.cancel(job.completion.queue.?.io);
            job.destroy();
        }

        fn destroy(job: *PageJob) void {
            job.arena.deinit();
            std.heap.page_allocator.destroy(job);
        }
    };

    fn takePageJob(self: *SCMHistoryViewPane) ?*PageJob {
        const job = self.page_job orelse return null;
        self.page_job = null;
        job.completion.detach();
        return job;
    }

    fn applyPageJob(context: *anyopaque, _: i64, _: bool) bool {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        const job = self.page_job.?;
        job.future.await(job.completion.queue.?.io);
        self.page_job = null;
        defer job.destroy();
        const page = job.result catch |err| {
            self.last_error = err;
            self.revision += 1;
            return true;
        };
        self.appendPage(page, job.limit) catch |err| {
            self.last_error = err;
        };
        return true;
    }

    fn appendPage(self: *SCMHistoryViewPane, page: []const history.ISCMHistoryItem, limit: usize) !void {
        const kind: RefreshKind = if (self.loaded_pages == 0) .reload else .more;
        const allocator = self.arena.allocator();
        try self.history_items.ensureUnusedCapacity(allocator, page.len);
        for (page) |item| self.history_items.appendAssumeCapacity(try item.clone(allocator));
        self.history_exhausted = page.len < limit;
        self.loaded_pages += 1;
        try self.publishGraph(kind);
    }

    fn fetchNextPage(self: *SCMHistoryViewPane) !void {
        const provider = self.provider orelse return;
        if (self.history_exhausted or self.page_job != null) return;
        const limit = @max(self.config.page_size, 1);
        const refs = try self.allocator.alloc([]const u8, self.filter_refs.len);
        defer self.allocator.free(refs);
        for (self.filter_refs, refs) |ref, *id| id.* = ref.revision orelse ref.id;
        const options = history.ISCMHistoryOptions{
            .history_item_refs = refs,
            .limit = .{ .count = limit },
            .skip = self.history_items.items.len,
            .all_refs = self.filter_kind == .all,
        };
        if (self.host.window) |window| if (provider.capture_history_items_fn) |capture| {
            const job = try std.heap.page_allocator.create(PageJob);
            errdefer std.heap.page_allocator.destroy(job);
            job.* = .{
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .request = undefined,
                .completion = .{ .queue = window, .context = self, .run = applyPageJob, .progress = true },
                .limit = limit,
            };
            errdefer job.arena.deinit();
            job.request = try capture(provider.context, job.arena.allocator(), options);
            job.future = try window.io.concurrent(PageJob.run, .{job});
            self.page_job = job;
            return;
        };
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const page = try provider.provideHistoryItems(scratch.allocator(), options);
        try self.appendPage(page, limit);
    }

    pub const RefreshKind = enum { reload, more, cursor };

    fn resetAndRefresh(self: *SCMHistoryViewPane) void {
        self.loaded_pages = 1;
        self.refresh(.reload) catch {};
        self.selection = 0;
        self.scroll = 0;
        self.notifySelectionChanged();
    }

    fn resolveFilter(
        self: *SCMHistoryViewPane,
        arena: Allocator,
        provider: *history.ISCMHistoryProvider,
    ) ![]history.ISCMHistoryItemRef {
        switch (self.filter_kind) {
            .auto => {
                var refs: std.ArrayList(history.ISCMHistoryItemRef) = .empty;
                if (provider.currentRef()) |ref| try refs.append(arena, try ref.clone(arena));
                if (provider.remoteRef()) |ref| try refs.append(arena, try ref.clone(arena));
                if (provider.baseRef()) |ref| try refs.append(arena, try ref.clone(arena));
                return refs.toOwnedSlice(arena);
            },
            .all => {
                return provider.provideHistoryItemRefs(arena, null) catch &.{};
            },
            .selected => {
                // Git accepts prefix patterns. Keep exact IDs only, and drop
                // references which disappeared since the filter was accepted.
                const refs = try provider.provideHistoryItemRefs(arena, self.filter_ids.items);
                var count: usize = 0;
                for (refs) |ref| {
                    if (!self.isHistoryItemInFilter(ref.id)) continue;
                    refs[count] = ref;
                    count += 1;
                }
                if (count == 0) {
                    self.filter_kind = .auto;
                    self.clearFilterIds();
                    return self.resolveFilter(arena, provider);
                }
                if (count < self.filter_ids.items.len) {
                    var i = self.filter_ids.items.len;
                    while (i > 0) {
                        i -= 1;
                        for (refs[0..count]) |ref| {
                            if (std.mem.eql(u8, ref.id, self.filter_ids.items[i])) break;
                        } else self.allocator.free(self.filter_ids.orderedRemove(i));
                    }
                }
                return refs[0..count];
            },
        }
    }

    fn isHistoryItemInFilter(self: *const SCMHistoryViewPane, id: []const u8) bool {
        switch (self.filter_kind) {
            .auto, .all => return true,
            .selected => for (self.filter_ids.items) |candidate| {
                if (std.mem.eql(u8, candidate, id)) return true;
            },
        }
        return false;
    }

    fn clearFilterIds(self: *SCMHistoryViewPane) void {
        for (self.filter_ids.items) |id| self.allocator.free(id);
        self.filter_ids.clearRetainingCapacity();
        self.updateFilterLabel();
    }

    fn updateFilterLabel(self: *SCMHistoryViewPane) void {
        const label: []const u8 = switch (self.filter_kind) {
            .all => "All",
            .auto => "Auto",
            .selected => if (self.filter_refs.len == 1)
                self.filter_refs[0].name
            else if (self.filter_ids.items.len == 1)
                self.filter_ids.items[0]
            else
                "",
        };
        if (self.filter_kind == .selected and self.filter_refs.len != 1 and self.filter_ids.items.len != 1) {
            const text: []const u8 = std.fmt.bufPrint(&self.filter_label_buf, "{d} Items", .{self.filter_ids.items.len}) catch "Items";
            self.filter_label_len = text.len;
            return;
        }
        const len = @min(label.len, self.filter_label_buf.len);
        @memcpy(self.filter_label_buf[0..len], label[0..len]);
        self.filter_label_len = len;
    }

    fn loadViewMode(self: *SCMHistoryViewPane) ViewMode {
        if (self.storage) |storage| {
            if (storage.get("scm.graphView.viewMode", .workspace, null)) |value| {
                if (std.mem.eql(u8, value, "tree")) return .tree;
                if (std.mem.eql(u8, value, "list")) return .list;
            }
        }
        return self.config.default_view_mode;
    }

    fn storeViewMode(self: *SCMHistoryViewPane, mode: ViewMode) void {
        const storage = self.storage orelse return;
        storage.store(
            "scm.graphView.viewMode",
            .{ .string = if (mode == .tree) "tree" else "list" },
            .workspace,
            .user,
        ) catch {};
    }

    fn ensureChanges(self: *SCMHistoryViewPane, vm_index: usize) []const history.ISCMHistoryItemChange {
        const provider = self.provider orelse return &.{};
        if (vm_index >= self.view_models.len) return &.{};
        const item = self.view_models[vm_index].history_item;
        if (self.changes.get(item.id)) |cached| return cached;
        const parent = if (item.parent_ids.len > 0) item.parent_ids[0] else null;
        const changes: []const history.ISCMHistoryItemChange = provider.provideHistoryItemChanges(
            self.changes_arena.allocator(),
            self.itemRevision(item),
            parent,
        ) catch |err| blk: {
            self.last_error = err;
            break :blk &.{};
        };
        const key = self.changes_arena.allocator().dupe(u8, item.id) catch return changes;
        self.changes.put(key, changes) catch {};
        return changes;
    }

    pub fn itemRevision(self: *const SCMHistoryViewPane, item: history.ISCMHistoryItem) []const u8 {
        const provider = self.provider orelse return item.id;
        const reference = if (std.mem.eql(u8, item.id, history.SCMIncomingHistoryItemId))
            provider.remoteRef()
        else if (std.mem.eql(u8, item.id, history.SCMOutgoingHistoryItemId))
            provider.currentRef()
        else
            null;
        return if (reference) |ref| ref.revision orelse ref.id else item.id;
    }

    fn rebuildRows(self: *SCMHistoryViewPane) !void {
        self.rows.clearRetainingCapacity();
        if (self.view_models.len == 0) {
            try self.rows.append(self.allocator, .welcome);
            return;
        }
        for (self.view_models, 0..) |view_model, vm_index| {
            try self.rows.append(self.allocator, .{ .history_item = vm_index });
            if (self.expanded.contains(view_model.history_item.id)) {
                const changes = self.ensureChanges(vm_index);
                if (self.view_mode == .list) {
                    for (changes) |*change| {
                        try self.rows.append(self.allocator, .{ .change = .{ .vm = vm_index, .change = change, .depth = 0 } });
                    }
                } else {
                    try self.appendTreeRows(vm_index, changes);
                }
            }
        }
        const last_index = self.view_models.len - 1;
        if (!self.history_exhausted and self.view_models[last_index].output_swimlanes.len > 0) {
            try self.rows.append(self.allocator, .{ .load_more = .{ .vm = last_index } });
        }
    }

    fn appendTreeRows(self: *SCMHistoryViewPane, vm_index: usize, changes: []const history.ISCMHistoryItemChange) !void {
        const arena = self.changes_arena.allocator();
        var tree = try resource_tree.ResourceTree(usize, void).init(arena, {}, "/");
        for (changes, 0..) |change, index| {
            _ = tree.add(change.path, index) catch continue;
        }
        for (tree.root.childNodes()) |child| {
            try self.appendTreeChild(vm_index, changes, child, 0);
        }
    }

    fn appendTreeChild(
        self: *SCMHistoryViewPane,
        vm_index: usize,
        changes: []const history.ISCMHistoryItemChange,
        node: *resource_tree.ResourceTree(usize, void).NodeType,
        depth: usize,
    ) !void {
        if (node.element) |change_index| {
            try self.rows.append(self.allocator, .{ .change = .{ .vm = vm_index, .change = &changes[change_index], .depth = depth } });
            return;
        }
        var current = node;
        var compressed: std.ArrayList(u8) = .empty;
        try compressed.appendSlice(self.changes_arena.allocator(), current.name);
        if (self.config.compact_folders) {
            while (current.childrenCount() == 1) {
                const only = current.childNodes()[0];
                if (only.element != null) break;
                try compressed.append(self.changes_arena.allocator(), '/');
                try compressed.appendSlice(self.changes_arena.allocator(), only.name);
                current = only;
            }
        }
        const key = current.relative_path;
        const collapsed = self.collapsed_folders.contains(key);
        try self.rows.append(self.allocator, .{ .folder = .{
            .name = try self.changes_arena.allocator().dupe(u8, compressed.items),
            .key = try self.changes_arena.allocator().dupe(u8, key),
            .depth = depth,
            .vm = vm_index,
        } });
        if (collapsed) return;
        for (current.childNodes()) |child| {
            try self.appendTreeChild(vm_index, changes, child, depth + 1);
        }
    }

    fn clampSelection(self: *SCMHistoryViewPane) void {
        if (self.rows.items.len == 0) {
            self.selection = 0;
            self.scroll = 0;
            self.notifySelectionChanged();
            return;
        }
        if (self.selection >= self.rows.items.len) self.selection = self.rows.items.len - 1;
        // Upstream tree.updateChildren updates scroll dimensions without
        // revealing the selection. Wheel scrolling can leave it offscreen.
        self.clampScroll();
        self.notifySelectionChanged();
    }

    fn notifySelectionChanged(self: *SCMHistoryViewPane) void {
        self.list_focus.notifySelectionChanged();
    }

    fn ensureSelectionVisible(self: *SCMHistoryViewPane) void {
        if (self.visible_rows == 0) return;
        if (self.selection < self.scroll) self.scroll = self.selection;
        if (self.selection >= self.scroll + self.visible_rows) {
            self.scroll = self.selection - self.visible_rows + 1;
        }
        self.clampScroll();
    }

    fn clampScroll(self: *SCMHistoryViewPane) void {
        const max = self.rows.items.len -| self.visible_rows;
        if (self.scroll > max) {
            self.scroll = max;
            self.list_focus.notifyScrollChanged();
        }
    }

    fn toggleSelected(self: *SCMHistoryViewPane) !void {
        if (self.selection >= self.rows.items.len) return;
        switch (self.rows.items[self.selection]) {
            .history_item => |vm_index| {
                const id = self.view_models[vm_index].history_item.id;
                if (self.expanded.fetchRemove(id)) |entry| {
                    self.allocator.free(entry.key);
                } else {
                    const key = try self.allocator.dupe(u8, id);
                    try self.expanded.put(key, {});
                }
                try self.rebuildRows();
                self.revision += 1;
            },
            .folder => |folder| {
                if (self.collapsed_folders.fetchRemove(folder.key)) |entry| {
                    self.allocator.free(entry.key);
                } else {
                    const key = try self.allocator.dupe(u8, folder.key);
                    try self.collapsed_folders.put(key, {});
                }
                try self.rebuildRows();
                self.revision += 1;
            },
            .load_more => try self.loadMoreFromRow(),
            .change => |change| try openHistoryItemChange(self.allocator, self.host.editors, &self.view_models[change.vm].history_item, change.change),
            .welcome => {},
        }
    }

    fn loadMoreFromRow(self: *SCMHistoryViewPane) !void {
        try self.refresh(.more);
    }

    pub fn loadMore(self: *SCMHistoryViewPane) !void {
        try self.refresh(.more);
    }

    pub fn revealCurrentHistoryItem(self: *SCMHistoryViewPane) !void {
        const provider = self.provider orelse return;
        const current = provider.currentRef() orelse return;
        const revision = current.revision orelse return;
        for (self.view_models, 0..) |vm, index| {
            if (!std.mem.eql(u8, vm.history_item.id, revision)) continue;
            self.selection = index;
            self.ensureSelectionVisible();
            self.revision += 1;
            self.notifySelectionChanged();
            return;
        }
        self.load_more = .{ .cursor = revision };
        try self.refresh(.cursor);
        for (self.view_models, 0..) |vm, index| {
            if (!std.mem.eql(u8, vm.history_item.id, revision)) continue;
            self.selection = index;
            self.ensureSelectionVisible();
            self.revision += 1;
            self.notifySelectionChanged();
            return;
        }
    }

    pub fn titleActions(self: *SCMHistoryViewPane) []const views.TitleAction {
        const provider = self.provider orelse return &.{};
        const has_remote = provider.remoteRef() != null;
        self.actions = .{
            .{ .id = PICK_HISTORY_ITEM_REFS_ACTION_ID, .label = self.filterLabel(), .icon = refIcon(.branch), .show_label = true, .label_max_width = @import("../../../services/layout/browser/layoutService.zig").widthInCells(100) },
            .{ .id = REVEAL_CURRENT_HISTORY_ITEM_ACTION_ID, .label = "Go to Current History Item", .icon = icon_presentation.codicon(codicons.Codicon.target, "H"), .enabled = self.hasCurrentHistoryItem() },
            .{ .id = "git.fetchAll", .label = "Fetch From All Remotes", .icon = icon_presentation.codicon(codicons.Codicon.gitFetch, "⇣") },
            .{ .id = "git.pullRef", .label = "Pull", .icon = icon_presentation.codicon(codicons.Codicon.repoPull, "↓"), .enabled = has_remote },
            if (has_remote)
                .{ .id = "git.pushRef", .label = "Push", .icon = icon_presentation.codicon(codicons.Codicon.repoPush, "↑") }
            else
                .{ .id = "git.publish", .label = "Publish Branch", .icon = icon_presentation.codicon(codicons.Codicon.cloudUpload, "⇧") },
            .{ .id = REFRESH_GRAPH_ACTION_ID, .label = "Refresh", .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻") },
            .{ .id = GRAPH_MENU_ACTION_ID, .label = "More Actions", .icon = icon_presentation.codicon(codicons.Codicon.ellipsis, "…") },
        };
        return &self.actions;
    }

    pub fn registerList(self: *SCMHistoryViewPane, service: *list_service.ListService) !void {
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .focus_context_keys = &.{"scmViewFocus"},
            .run = runListCommand,
            .selection_count = listSelectionCount,
            .multiple_selection_support = false,
            .scroll_boundary = listScrollBoundary,
            .clear_selection = clearListSelection,
            .has_focus = listHasFocus,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .show_hover = showHoverList,
        });
    }

    fn showHoverList(context: *anyopaque) void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        self.showHoverForFocus();
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        return if (self.selection_active and self.rows.items.len > 0) 1 else 0;
    }

    fn listHasFocus(context: *anyopaque) bool {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        return self.selection_active and if (self.focus_index) |index| index < self.rows.items.len else false;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        if (!self.selection_active or self.rows.items.len == 0) return null;
        const index = self.focus_index orelse return null;
        return if (index < self.rows.items.len) index else null;
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        if (self.selection_active and self.selection < self.rows.items.len) {
            self.selection_slice[0] = self.selection;
            return self.selection_slice[0..1];
        }
        return &.{};
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        if (indices.len == 0) {
            if (self.selection_active) {
                self.selection_active = false;
                self.notifySelectionChanged();
            }
        } else if (indices[0] < self.rows.items.len) {
            self.selection = indices[0];
            self.selection_active = true;
            self.notifySelectionChanged();
        }
    }

    fn clearListSelection(context: *anyopaque, _: bool) void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        self.selection_active = false;
        self.selection = 0;
        self.focus_index = null;
        self.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        return list_service.scrollBoundaryFor(
            @floatFromInt(self.scroll),
            @floatFromInt(self.rows.items.len),
            @floatFromInt(self.visible_rows),
        );
    }

    pub fn setPaneFocused(self: *SCMHistoryViewPane, focused: bool) void {
        self.list_focus.setFocused(focused);
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        _ = try self.handleKey(&.{ .key = operation.key() });
    }

    pub fn handleBodyKey(self: *SCMHistoryViewPane, event: *ui.KeyEvent) !bool {
        return self.handleKey(event);
    }

    pub fn onBodyMouse(self: *SCMHistoryViewPane, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        return self.handleMouse(event, rect);
    }

    pub fn bodyPointer(self: *SCMHistoryViewPane, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        _ = event;
        _ = rect;
        return self.pointerAt();
    }

    pub fn handleKey(self: *SCMHistoryViewPane, event: *const ui.KeyEvent) !bool {
        switch (event.key) {
            .up => self.moveSelection(-1),
            .down => self.moveSelection(1),
            .home => self.selectFirst(),
            .end => self.selectLast(),
            .page_up => self.moveSelection(-@as(isize, @intCast(@max(self.visible_rows, 1)))),
            .page_down => self.moveSelection(@intCast(@max(self.visible_rows, 1))),
            .left => {
                if (self.selection < self.rows.items.len) {
                    switch (self.rows.items[self.selection]) {
                        .history_item => |vm| {
                            if (self.expanded.contains(self.view_models[vm].history_item.id)) try self.toggleSelected();
                        },
                        .folder => {
                            if (!self.collapsed_folders.contains(self.rows.items[self.selection].folder.key)) try self.toggleSelected();
                        },
                        else => {},
                    }
                }
            },
            .right => {
                if (self.selection < self.rows.items.len) {
                    switch (self.rows.items[self.selection]) {
                        .history_item => |vm| {
                            if (!self.expanded.contains(self.view_models[vm].history_item.id)) try self.toggleSelected();
                        },
                        .folder => {
                            if (self.collapsed_folders.contains(self.rows.items[self.selection].folder.key)) try self.toggleSelected();
                        },
                        else => {},
                    }
                }
            },
            .enter => try self.toggleSelected(),
            .escape => {
                const layout = self.host.layout orelse return false;
                layout.focusPart(.editor);
                return true;
            },
            .char => |ch| {
                // The history tree owns Space and the terminal refresh key.
                // Let other shortcuts reach the window without reselecting.
                if (event.mods.ctrl or event.mods.alt) return false;
                if (ch == ' ') {
                    self.selection_active = true;
                    self.focus_index = self.selection;
                    try self.toggleSelected();
                    self.notifySelectionChanged();
                    return true;
                }
                if (ch == 'r' or ch == 'R') {
                    try self.refresh(.reload);
                    self.outdated = false;
                    return true;
                }
                return false;
            },
            else => return false,
        }
        self.selection_active = true;
        self.focus_index = self.selection;
        self.ensureSelectionVisible();
        self.revision += 1;
        self.notifySelectionChanged();
        return true;
    }

    fn moveSelection(self: *SCMHistoryViewPane, delta: isize) void {
        if (self.rows.items.len == 0) return;
        self.selection = offsetClamped(self.selection, delta, self.rows.items.len - 1);
        if (self.selection_active) self.focus_index = self.selection;
        self.ensureSelectionVisible();
        self.revision += 1;
        self.notifySelectionChanged();
    }

    fn selectFirst(self: *SCMHistoryViewPane) void {
        self.selection = 0;
        if (self.selection_active) self.focus_index = 0;
        self.ensureSelectionVisible();
        self.revision += 1;
        self.notifySelectionChanged();
    }

    fn selectLast(self: *SCMHistoryViewPane) void {
        if (self.rows.items.len > 0) self.selection = self.rows.items.len - 1;
        if (self.selection_active) self.focus_index = self.selection;
        self.ensureSelectionVisible();
        self.revision += 1;
        self.notifySelectionChanged();
    }

    pub fn handleMouse(self: *SCMHistoryViewPane, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (event.x < x or event.x >= x + width) return false;
        if (event.y < y or event.y >= y + height) return false;
        if (event.kind == .wheel) {
            self.clearHover();
            const changed = if (self.row_host) |*host|
                host.scroll_view.handleWheel(event)
            else blk: {
                if (event.delta_y < 0) {
                    self.scroll = self.scroll -| @as(usize, @intCast(-event.delta_y));
                } else {
                    self.scroll += @intCast(event.delta_y);
                }
                self.clampScroll();
                self.list_focus.notifyScrollChanged();
                if (self.config.page_on_scroll and self.scroll + self.visible_rows >= self.rows.items.len and
                    self.rows.items.len > 0 and std.meta.activeTag(self.rows.items[self.rows.items.len - 1]) == .load_more)
                {
                    try self.loadMore();
                }
                break :blk true;
            };
            if (changed) self.revision += 1;
            return changed;
        }
        const list_width = ui.ScrollView.contentWidth(width, height, self.rows.items.len);
        const col = event.x - x;
        if (col >= list_width) {
            if (event.kind == .move) self.clearHover();
            return false;
        }
        const row_index = if (event.target == null) event.y - y + self.scroll else dom_list.getRowIndexFromEventTarget(event) orelse {
            if (event.kind == .move) self.clearHover();
            return false;
        };
        const over_action = if (self.actionStart(row_index, list_width)) |start|
            col >= start and col < start + css.inline_action_width
        else
            false;
        if (event.kind != .down and event.kind != .click) {
            if (event.kind == .move) self.setHover(row_index, self.hitActionSlot(row_index, col, list_width));
            return false;
        }
        // A click disposes a pending delayed hover before running the action.
        self.clearHover();
        if (row_index >= self.rows.items.len or event.button != .left) return false;
        if (over_action) {
            const vm = self.rows.items[row_index].history_item;
            const item = &self.view_models[vm].history_item;
            if (self.commands) |registry| {
                const argument = ViewChanges{ .view = self, .item = item };
                _ = try registry.executeWithArgument(VIEW_CHANGES_ID, .from(ViewChanges, &argument));
            } else self.showHistoryChanges(item, self.ensureChanges(vm)) catch |err| {
                var buffer: [256]u8 = undefined;
                if (self.host.statusbar) |statusbar| statusbar.showHint(std.fmt.bufPrint(&buffer, "Open Changes failed: {s}", .{@errorName(err)}) catch "Open Changes failed");
            };
            return true;
        }
        // Upstream opens the Load More element on click (`onDidOpen`), so the
        // first click must page in history instead of only moving the cursor.
        if (std.meta.activeTag(self.rows.items[row_index]) == .load_more) {
            try self.loadMoreFromRow();
            return true;
        }
        if (self.selection_active and row_index == self.selection) {
            try self.toggleSelected();
        } else {
            self.selection_active = true;
            self.selection = row_index;
            self.revision += 1;
            self.notifySelectionChanged();
            if (std.meta.activeTag(self.rows.items[row_index]) == .change) {
                const change = self.rows.items[row_index].change;
                try openHistoryItemChange(self.allocator, self.host.editors, &self.view_models[change.vm].history_item, change.change);
            }
        }
        self.ensureSelectionVisible();
        return true;
    }

    fn onRowHostScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context orelse return));
        if (top == self.scroll) return;
        self.scroll = top;
        self.list_focus.notifyScrollChanged();
        if (self.config.page_on_scroll and self.scroll + self.visible_rows >= self.rows.items.len and
            self.rows.items.len > 0 and std.meta.activeTag(self.rows.items[self.rows.items.len - 1]) == .load_more)
        {
            self.loadMore() catch {};
        }
        self.revision += 1;
        if (self.ui_window) |window| window.requestPresentation();
    }

    // A host without a command registry can present a picker. Its copies
    // must survive a graph refresh until the picker closes.
    const HistoryChangesPick = struct {
        host: Host,
        arena: std.heap.ArenaAllocator,
        item: history.ISCMHistoryItem,
        changes: []history.ISCMHistoryItemChange,
    };

    fn showHistoryChanges(self: *SCMHistoryViewPane, item: *const history.ISCMHistoryItem, changes: []const history.ISCMHistoryItemChange) !void {
        if (changes.len == 0) {
            if (self.host.statusbar) |statusbar| statusbar.showHint("No file changes in this history item");
            return;
        }
        if (changes.len == 1) return openHistoryItemChange(self.allocator, self.host.editors, item, &changes[0]);
        const input = self.quick_input orelse return;
        const state = try self.allocator.create(HistoryChangesPick);
        errdefer self.allocator.destroy(state);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const saved_changes = try allocator.alloc(history.ISCMHistoryItemChange, changes.len);
        const items = try allocator.alloc(QuickPickItem, changes.len);
        for (changes, saved_changes, items, 0..) |change, *saved, *entry, index| {
            saved.* = try change.clone(allocator);
            entry.* = .{ .item = .{ .id = try std.fmt.allocPrint(allocator, "{d}", .{index}), .label = std.fs.path.basename(saved.path), .description = std.fs.path.dirname(saved.path) orelse "" } };
        }
        const saved_item = try item.clone(allocator);
        state.* = .{ .host = self.host, .arena = arena, .item = saved_item, .changes = saved_changes };
        try input.showPick(items, .{ .placeholder = "Open Changes", .cleanup = freeHistoryChangesPick, .cleanup_context = state }, onHistoryChangesPick, state);
    }

    fn freeHistoryChangesPick(context: *anyopaque) void {
        const state: *HistoryChangesPick = @ptrCast(@alignCast(context));
        const allocator = state.arena.child_allocator;
        state.arena.deinit();
        allocator.destroy(state);
    }

    fn onHistoryChangesPick(context: *anyopaque, picker: *QuickPick) !void {
        const state: *HistoryChangesPick = @ptrCast(@alignCast(context));
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        const index = try std.fmt.parseInt(usize, item.id, 10);
        if (index < state.changes.len) try openHistoryItemChange(state.arena.child_allocator, state.host.editors, &state.item, &state.changes[index]);
    }

    fn actionSlot(self: *const SCMHistoryViewPane, row_index: usize, width: usize) ?usize {
        if ((self.commands == null and self.quick_input == null) or row_index >= self.rows.items.len) return null;
        const row = self.rows.items[row_index];
        if (row != .history_item) return null;
        const graph_width = scm_history.graphWidth(&self.view_models[row.history_item]) + 1;
        const start = width -| (css.right_inset + css.inline_action_width);
        return if (start > graph_width + 2) start else null;
    }

    fn actionStart(self: *const SCMHistoryViewPane, row_index: usize, width: usize) ?usize {
        if (!self.config.always_show_actions and self.hovered_row != row_index and
            !(self.list_focused and self.selection_active and self.selection == row_index)) return null;
        return self.actionSlot(row_index, width);
    }

    fn hitActionSlot(self: *const SCMHistoryViewPane, row_index: usize, col: usize, width: usize) bool {
        const start = self.actionSlot(row_index, width) orelse return false;
        return col >= start and col < start + css.inline_action_width;
    }

    pub fn pointerAt(self: *const SCMHistoryViewPane) ui.Pointer {
        return if (self.hovered_action) .pointer else .default;
    }

    fn setHover(self: *SCMHistoryViewPane, row_index: usize, over_action: bool) void {
        if (self.hovered_row == row_index and self.hovered_action == over_action) return;
        // All sidebar history items have the upstream scm-history-item
        // group id. Moving within an already shown group skips the delay.
        const immediate = self.delayed_hover.visible;
        self.clearHover();
        self.hovered_row = row_index;
        self.hovered_action = over_action;
        if (over_action or row_index >= self.rows.items.len) return;
        switch (self.rows.items[row_index]) {
            .history_item => |vm| {
                self.hover_content = scm_history.buildHistoryItemHover(
                    self.allocator,
                    self.view_models[vm].history_item,
                ) catch null;
                if (self.hover_content != null) {
                    if (immediate) self.delayed_hover.showInstantHover() else self.delayed_hover.showDelayedHover(self.host.configuration);
                }
            },
            else => {},
        }
    }

    pub fn hoverContent(self: *const SCMHistoryViewPane) ?[]const u8 {
        return self.hover_content;
    }

    /// `list.showHover`: open the existing managed-hover surface for the
    /// focused row without requiring pointer movement first.
    pub fn showHoverForFocus(self: *SCMHistoryViewPane) void {
        const index = self.focus_index orelse return;
        if (index >= self.rows.items.len) return;
        self.setHover(index, false);
        if (self.hover_content != null and !self.delayed_hover.visible) self.delayed_hover.showInstantHover();
        self.revision += 1;
    }

    pub fn hoveredRow(self: *const SCMHistoryViewPane) ?usize {
        return self.hovered_row;
    }

    /// Screen cell of the hovered row, for the workbench hover overlay.
    pub fn hoverRect(self: *const SCMHistoryViewPane) ?ui.Rect {
        const row = self.hovered_row orelse return null;
        if (row < self.scroll or row >= self.scroll + self.visible_rows) return null;
        const body = self.last_rect;
        return ui.Rect.fromFloats(body.floatX(), body.floatY() + @as(f64, @floatFromInt(row - self.scroll)), body.floatW(), 1);
    }

    pub fn renderHover(
        self: *SCMHistoryViewPane,
        parent: *ui.Node,
        column: ui.Rect,
        sidebar_position: @import("../../../services/layout/browser/layoutService.zig").Position,
    ) !void {
        const content = self.hoverContent() orelse return;
        const rect = self.hoverRect() orelse return self.hover.deinit();
        const y = rect.y.snap();
        const window = parent.ownerDocument().defaultView();
        const gap = @intFromBool(if (window) |value| value.cellBorders() else false);
        const max_width = column.w.snap() -| gap -| 1;
        if (max_width < 12) return self.hover.deinit();
        var lines: usize = 1;
        for (content) |ch| {
            if (ch == '\n') lines += 1;
        }
        const max_height = column.bottom().snap() -| y -| 2;
        if (max_height < scm_history_hover_chrome + 1) return self.hover.deinit();
        const size = scmHistoryHoverSize(max_width, max_height, lines);
        const x = if (sidebar_position == .left) column.x.snap() + gap else column.right().snap() - gap - size.width;

        try self.hover.mount(parent);
        const holder = try self.hover.layout(x, y, size.width, size.height, null);
        var background = ui.Color{ .r = 37, .g = 37, .b = 38 };
        var foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
        var border = ui.Color{ .r = 69, .g = 69, .b = 69 };
        if (self.theme) |palette| {
            background = palette.color("editorHoverWidget.background", .{ 37, 37, 38 });
            foreground = palette.color("editorHoverWidget.foreground", .{ 204, 204, 204 });
            border = palette.color("editorHoverWidget.border", .{ 69, 69, 69 });
        }
        try paintScmHistoryHover(holder, content, size, background, foreground);
        try holder.firstChild().?.setDecoration(.{ .rounded_frame = .{ .color = border, .background = background } });
    }

    pub fn clearHover(self: *SCMHistoryViewPane) void {
        self.delayed_hover.hideHover();
        self.hover.deinit();
        self.hovered_row = null;
        self.hovered_action = false;
        if (self.hover_content) |content| self.allocator.free(content);
        self.hover_content = null;
    }

    // ------------------------------------------------------------------
    // Rendering
    // ------------------------------------------------------------------

    pub fn render(self: *SCMHistoryViewPane, rect: ui.Rect, focused: bool) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const resized = self.visible_rows != height;
        self.visible_rows = height;
        self.list_focused = focused;
        self.last_rect = rect;
        self.clampScroll();
        if (resized) self.list_focus.notifyScrollChanged();

        const colors = self.viewColors();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        const holder = try self.body.layout(x, y, width, height, colors.background);
        const doc = holder.ownerDocument();

        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&self.revision));
        hasher.update(std.mem.asBytes(&self.scroll));
        hasher.update(std.mem.asBytes(&self.selection));
        const hovered = self.hovered_row orelse std.math.maxInt(usize);
        hasher.update(std.mem.asBytes(&hovered));
        hasher.update(std.mem.asBytes(&width));
        hasher.update(std.mem.asBytes(&height));
        hasher.update(&[_]u8{
            @intFromBool(focused),
            @intFromBool(self.hovered_action),
            @intFromBool(self.outdated),
            @intFromBool(self.view_mode == .tree),
        });
        const theme_ptr: usize = if (self.theme) |value| @intFromPtr(value) else 0;
        hasher.update(std.mem.asBytes(&theme_ptr));
        self.render_signature = hasher.final();

        const total = self.rows.items.len;
        const content_rows = @max(total, 1);
        const total_f: f64 = @floatFromInt(content_rows);
        if (self.row_host) |*host| {
            if (host.doc != doc or host.parent != holder) {
                host.destroy();
                host.deinit();
                self.row_host = null;
            }
        }
        if (self.row_host == null) {
            _ = try doc.registerSheet(css.sheet);
            self.row_host = try ui.RowHost.init(self.allocator, doc, holder, historyDomRenderer(self), .{
                .left = 0,
                .top = 0,
                .width = width,
                .height = height,
                .content_height = total_f,
                .initial_scroll = @min(self.scroll, content_rows),
                .scrollbar = true,
                .round_thumb = true,
                .background = colors.background,
                .track_color = scrollbar.track,
                .thumb_color = scrollbar.thumb,
                .thumb_hover_color = scrollbar.hover,
                .thumb_active_color = scrollbar.active,
                .handle_mouse_wheel = true,
                .wheel_scroll_scale = 1,
                .on_scroll = .{ .context = self, .callback = onRowHostScroll },
            });
        }
        var host = &self.row_host.?;
        host.options.left = 0;
        host.options.top = 0;
        host.options.width = width;
        host.options.height = height;
        host.options.background = colors.background;
        host.options.track_color = scrollbar.track;
        host.options.thumb_color = scrollbar.thumb;
        host.options.thumb_hover_color = scrollbar.hover;
        host.options.thumb_active_color = scrollbar.active;
        host.options.handle_mouse_wheel = true;
        host.options.wheel_scroll_scale = 1;
        host.options.initial_scroll = @min(self.scroll, content_rows);

        var placements: std.ArrayList(ui.RowPlacement) = .empty;
        defer placements.deinit(self.allocator);
        if (total == 0) {
            try placements.append(self.allocator, .{
                .index = 0,
                .element = @ptrCast(self),
                .top = 0,
                .height = 1,
            });
        } else {
            const end = @min(total, self.scroll + height);
            var row_index = self.scroll;
            while (row_index < end) : (row_index += 1) {
                try placements.append(self.allocator, .{
                    .index = row_index,
                    .element = @ptrCast(&self.rows.items[row_index]),
                    .top = @floatFromInt(row_index),
                    .height = 1,
                });
            }
        }
        try host.render(total_f, self.scroll, placements.items, .{
            .selected = if (self.selection_active) self.selection else null,
            .focused = focused,
            .hovered = self.hovered_row,
            .list_hovered = self.hovered_row != null,
        });
        if (total > 0) {
            for (host.rows.items) |row| try dom_list.setRowIndex(row.node, row.index);
        }
        if (self.hover_content != null and self.hover.element != null) self.updateHover() catch {};
    }

    const HistoryDomTemplate = struct {
        row: *ui.Node,
        line: *ui.Node,
        rendered_signature: ?u64 = null,
    };

    fn historyDomRenderer(view: *SCMHistoryViewPane) list_mod.DomRenderer {
        return .{
            .context = view,
            .template_id = 0,
            .render_template = renderHistoryTemplate,
            .render_element = renderHistoryElement,
            .dispose_template = disposeHistoryTemplate,
        };
    }

    fn disposeHistoryTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *HistoryDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.row.ownerDocument().allocator.destroy(template);
    }

    fn renderHistoryTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(HistoryDomTemplate);
        errdefer doc.allocator.destroy(template);
        const line = try doc.createElement(.div);
        try line.addClass(css.Class.history_item);
        try line.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .overflow = .hidden,
        });
        _ = try container.appendChild(line);
        template.* = .{ .row = container, .line = line };
        return @ptrCast(template);
    }

    fn renderHistoryElement(
        context: *anyopaque,
        _: list_mod.Element,
        index: usize,
        template_ptr: *anyopaque,
        details: list_mod.DomRowDetails,
    ) anyerror!void {
        const self: *SCMHistoryViewPane = @ptrCast(@alignCast(context));
        const template: *HistoryDomTemplate = @ptrCast(@alignCast(template_ptr));
        try template.row.setTestId("sidepanel.scm.graph");
        if (template.rendered_signature) |version| if (version == self.render_signature) return;
        template.rendered_signature = self.render_signature;
        if (self.rows.items.len == 0) {
            const colors = self.viewColors();
            template.line.clearChildren();
            try template.line.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .display = .flex,
                .flex_direction = .row,
                .align_items = .center,
                .overflow = .hidden,
                .background = colors.background,
                .color = colors.foreground,
                .white_space = .pre,
            });
            const doc = template.row.ownerDocument();
            const label = try doc.createElement(.span);
            try label.setStyle(.{ .white_space = .pre, .color = colors.dim, .padding = .{ .left = 1 } });
            _ = try label.appendText(if (self.page_job != null) "Loading history…" else "The selected source control provider does not have any source control history items.");
            _ = try template.line.appendChild(label);
            return;
        }
        if (index >= self.rows.items.len) return;
        const colors = self.viewColors();
        const selected = self.selection_active and index == self.selection;
        const background = if (selected)
            (if (details.focused) colors.selection_background else colors.inactive_selection_background)
        else if (self.hovered_row != null and self.hovered_row.? == index)
            colors.hover_background
        else
            colors.background;
        template.line.clearChildren();
        try template.line.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .overflow = .hidden,
            .background = background,
            .color = colors.foreground,
            .white_space = .pre,
        });
        const width_f = template.row.style().width.?.cells;
        const width: usize = @intFromFloat(@max(0, width_f));
        const doc = template.row.ownerDocument();
        try self.renderHistoryRowContent(doc, template.line, index, details.focused, colors, width);
    }

    fn renderHistoryRowContent(
        self: *SCMHistoryViewPane,
        doc: *ui.Document,
        line: *ui.Node,
        row_index: usize,
        focused: bool,
        colors: Colors,
        width: usize,
    ) !void {
        _ = focused;
        const row = self.rows.items[row_index];
        const selected = self.selection_active and row_index == self.selection;
        const foreground = if (selected) colors.selection_foreground else colors.foreground;

        switch (row) {
            .history_item => |vm_index| {
                const vm = &self.view_models[vm_index];
                const glyphs = scm_history.renderSCMHistoryItemGraph(self.allocator, vm) catch &.{};
                defer if (glyphs.len > 0) self.allocator.free(glyphs);
                try appendGlyphs(doc, line, glyphs, self.theme, foreground);
                const graph_width = scm_history.graphWidth(vm) + 1;
                const action_start = self.actionStart(row_index, width);
                const label_end = action_start orelse (width -| css.right_inset);
                const label_area = label_end -| graph_width;
                const badges = try self.historyBadges(doc, vm.history_item, colors, label_area / 2);
                const label = try doc.createElement(.span);
                try label.addClass(css.Class.history_label);
                try label.setStyle(.{ .color = foreground, .bold = vm.kind == .head });
                // Subject and author share the label's inline line; the shared
                // ellipsis trims the author when the subject fills it.
                _ = try label.appendText(vm.history_item.subject);
                if (vm.history_item.author) |author| {
                    const description = try doc.createElement(.span);
                    try description.setStyle(.{
                        .color = if (selected) colors.selection_foreground else colors.dim,
                        .padding = .{ .left = 1 },
                    });
                    _ = try description.appendText(author);
                    _ = try label.appendChild(description);
                }
                _ = try line.appendChild(label);
                _ = try line.appendChild(badges.node);
                if (action_start != null) {
                    const button = try doc.createElement(.span);
                    try button.addClass(css.Class.history_action);
                    try button.setStyle(.{
                        .color = foreground,
                        .background = if (self.hovered_action and self.hovered_row == row_index) colors.hover_background else null,
                    });
                    _ = try button.appendText("▤");
                    _ = try line.appendChild(button);
                }
                const inset = try doc.createElement(.span);
                try inset.setStyle(.{ .width = .{ .cells = css.right_inset }, .flex_shrink = 0 });
                _ = try line.appendChild(inset);
            },
            .change => |change| {
                const vm = &self.view_models[change.vm];
                const placeholder = scm_history.renderSCMHistoryGraphPlaceholder(
                    self.allocator,
                    vm.output_swimlanes,
                    scm_history.getHistoryItemIndex(vm),
                ) catch &.{};
                defer if (placeholder.len > 0) self.allocator.free(placeholder);
                try appendGlyphs(doc, line, placeholder, self.theme, foreground);
                const indent = try doc.createElement(.span);
                try indent.setStyle(.{ .white_space = .pre, .flex_shrink = 0 });
                const padding = try indentText(doc.allocator, 2 + change.depth * 2);
                defer doc.allocator.free(padding);
                _ = try indent.appendText(padding);
                _ = try line.appendChild(indent);
                const name = std.fs.path.basename(change.change.path);
                if (self.file_icons.forFile(name, null)) |icon| try appendFileIcon(doc, line, icon);
                const label = try doc.createElement(.span);
                try label.addClass(css.Class.history_label);
                try label.setStyle(.{ .color = foreground });
                _ = try label.appendText(name);
                if (self.view_mode == .list) {
                    if (std.fs.path.dirname(change.change.path)) |dir| {
                        const description = try doc.createElement(.span);
                        try description.setStyle(.{ .color = colors.dim, .padding = .{ .left = 1 } });
                        _ = try description.appendText(dir);
                        _ = try label.appendChild(description);
                    }
                }
                _ = try line.appendChild(label);
                if (change.change.status != 0) {
                    const status = try doc.createElement(.span);
                    try status.setStyle(.{
                        .color = statusColor(change.change.status, self.theme),
                        .flex_shrink = 0,
                        .padding = .{ .left = 1, .right = css.right_inset },
                    });
                    _ = try status.appendText(&.{change.change.status});
                    _ = try line.appendChild(status);
                }
            },
            .folder => |folder| {
                const vm = &self.view_models[folder.vm];
                const placeholder = scm_history.renderSCMHistoryGraphPlaceholder(
                    self.allocator,
                    vm.output_swimlanes,
                    scm_history.getHistoryItemIndex(vm),
                ) catch &.{};
                defer if (placeholder.len > 0) self.allocator.free(placeholder);
                try appendGlyphs(doc, line, placeholder, self.theme, foreground);
                const indent = try doc.createElement(.span);
                try indent.setStyle(.{ .white_space = .pre, .flex_shrink = 0 });
                const padding = try indentText(doc.allocator, 2 + folder.depth * 2);
                defer doc.allocator.free(padding);
                _ = try indent.appendText(padding);
                _ = try line.appendChild(indent);
                const collapsed = self.collapsed_folders.contains(folder.key);
                _ = try line.appendText(theme_colors_mod.treeTwistie(self.theme, !collapsed));
                _ = try line.appendText(" ");
                if (self.file_icons.forFolder(std.fs.path.basename(folder.name), !collapsed)) |icon| try appendFileIcon(doc, line, icon);
                const label = try doc.createElement(.span);
                try label.addClass(css.Class.history_label);
                try label.setStyle(.{ .color = foreground });
                _ = try label.appendText(folder.name);
                _ = try line.appendChild(label);
            },
            .load_more => |load_more| {
                const vm = &self.view_models[load_more.vm];
                const placeholder = scm_history.renderSCMHistoryGraphPlaceholder(
                    self.allocator,
                    vm.output_swimlanes,
                    null,
                ) catch &.{};
                defer if (placeholder.len > 0) self.allocator.free(placeholder);
                try appendGlyphs(doc, line, placeholder, self.theme, foreground);
                const label = try doc.createElement(.span);
                try label.setStyle(.{ .white_space = .pre, .color = colors.dim, .padding = .{ .left = 1 } });
                _ = try label.appendText("\u{25BE} Load More\u{2026}");
                _ = try line.appendChild(label);
            },
            .welcome => {
                const label = try doc.createElement(.span);
                try label.setStyle(.{ .white_space = .pre, .color = colors.dim, .padding = .{ .left = 1 } });
                _ = try label.appendText(if (self.page_job != null) "Loading history…" else "The selected source control provider does not have any source control history items.");
                _ = try line.appendChild(label);
            },
        }
    }

    fn historyBadges(
        self: *SCMHistoryViewPane,
        doc: *ui.Document,
        item: history.ISCMHistoryItem,
        colors: Colors,
        available: usize,
    ) !struct { node: *ui.Node, width: usize } {
        const badges = try doc.createElement(.span);
        try badges.addClass(css.Class.history_badges);
        var used: usize = 0;
        const refs = item.references;
        const first_named = refs.len > 0 and refs[0].color != null;
        for (refs, 0..) |reference, index| {
            if (available -| used < 3) break;
            if (!self.config.badges_all and reference.color == null) continue;
            const icon = reference.icon orelse continue;
            const show_name = first_named and index == 0;
            var count: usize = 1;
            if (!show_name) {
                const group_start: usize = @intFromBool(first_named);
                for (refs[group_start..index]) |other| {
                    if (other.icon == icon and optionalColorEql(other.color, reference.color)) {
                        count = 0;
                        break;
                    }
                }
                if (count == 0) continue;
                for (refs[index + 1 ..]) |other| {
                    if (other.icon == icon and optionalColorEql(other.color, reference.color)) count += 1;
                }
            }

            const glyph = self.iconText(refIcon(icon));
            const text = if (show_name)
                try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ glyph, reference.name })
            else if (count > 1)
                try std.fmt.allocPrint(self.allocator, "{d} {s}", .{ count, glyph })
            else
                try self.allocator.dupe(u8, glyph);
            defer self.allocator.free(text);
            const content_width = (available -| used) -| 2;
            const badge = try doc.createElement(.span);
            const badge_style = ui.Style{
                .padding = .{ .left = 1, .right = 1 },
                .flex_shrink = 0,
                .white_space = .pre,
                .overflow = .hidden,
                .text_overflow = .ellipsis,
                .max_width = .{ .cells = @floatFromInt(content_width) },
                .background = if (reference.color) |color| resolveColorId(self.theme, color) else colors.badge_background,
                .color = if (reference.color != null)
                    (if (self.theme) |theme| theme.colorOr("scmGraph.historyItemHoverLabelForeground", colors.background) else colors.background)
                else
                    colors.badge_foreground,
            };
            try badge.setStyle(badge_style);
            _ = try badge.appendText(text);
            _ = try badges.appendChild(badge);
            used += @min(doc.measureText(text), content_width) + 2;
        }
        return .{ .node = badges, .width = used };
    }

    const Colors = struct {
        background: ui.Color,
        foreground: ui.Color,
        dim: ui.Color,
        selection_background: ui.Color,
        inactive_selection_background: ui.Color,
        selection_foreground: ui.Color,
        hover_background: ui.Color,
        badge_background: ui.Color,
        badge_foreground: ui.Color,
    };

    fn viewColors(self: *const SCMHistoryViewPane) Colors {
        if (self.theme) |palette| {
            const background = palette.color("sideBar.background", .{ 30, 30, 33 });
            return .{
                .background = background,
                .foreground = palette.color("sideBar.foreground", .{ 204, 204, 204 }),
                .dim = palette.color("descriptionForeground", .{ 150, 150, 150 }),
                .selection_background = palette.color("list.activeSelectionBackground", .{ 4, 57, 94 }),
                .inactive_selection_background = palette.color("list.inactiveSelectionBackground", .{ 55, 55, 61 }),
                .selection_foreground = palette.color("list.activeSelectionForeground", .{ 255, 255, 255 }),
                .hover_background = palette.color("list.hoverBackground", .{ 45, 45, 45 }),
                .badge_background = palette.color("badge.background", .{ 97, 97, 97 }),
                .badge_foreground = palette.color("badge.foreground", .{ 255, 255, 255 }),
            };
        }
        return .{
            .background = .{ .r = 30, .g = 30, .b = 33 },
            .foreground = .{ .r = 204, .g = 204, .b = 204 },
            .dim = .{ .r = 150, .g = 150, .b = 150 },
            .selection_background = .{ .r = 4, .g = 57, .b = 94 },
            .inactive_selection_background = .{ .r = 55, .g = 55, .b = 61 },
            .selection_foreground = .{ .r = 255, .g = 255, .b = 255 },
            .hover_background = .{ .r = 45, .g = 45, .b = 45 },
            .badge_background = .{ .r = 97, .g = 97, .b = 97 },
            .badge_foreground = .{ .r = 255, .g = 255, .b = 255 },
        };
    }

    fn clearOwnedKeys(self: *SCMHistoryViewPane, map: *std.StringHashMap(void)) void {
        var iterator = map.iterator();
        while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
        map.clearRetainingCapacity();
    }
};

fn indentText(allocator: Allocator, cells: usize) ![]u8 {
    const result = try allocator.alloc(u8, cells);
    @memset(result, ' ');
    return result;
}

fn appendFileIcon(doc: *ui.Document, parent: *ui.Node, icon: file_icon.Icon) !void {
    const node = try doc.createElement(.span);
    try node.setStyle(.{ .color = icon.color, .flex_shrink = 0 });
    var buffer: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(icon.glyph, &buffer);
    _ = try node.appendText(buffer[0..len]);
    _ = try parent.appendChild(node);
}

fn isGraphConnectorGlyph(cp: u32) bool {
    return switch (cp) {
        '\u{2502}', '\u{2503}', '\u{2500}', '\u{253C}', '\u{2524}', '\u{251C}', '\u{256F}', '\u{2570}', '\u{256E}', '\u{256D}', '\u{2575}', '\u{2577}', '\u{2574}', '\u{2576}' => true,
        else => false,
    };
}

fn appendGlyphs(
    doc: *ui.Document,
    parent: *ui.Node,
    glyphs: []const scm_history.GraphGlyph,
    theme: ?*const theme_colors_mod.ThemeColors,
    fg: ui.Color,
) !void {
    const graph = try doc.createElement(.span);
    try graph.addClass(css.Class.graph_container);
    _ = try parent.appendChild(graph);
    var index: usize = 0;
    while (index < glyphs.len) {
        const color = glyphs[index].color;
        if (isGraphConnectorGlyph(glyphs[index].cp)) {
            const span = try graph.appendChild(try doc.createElement(.span));
            try span.setStyle(.{ .width = .{ .cells = 1 }, .height = .{ .cells = 1 }, .flex_shrink = 0 });
            try span.setDecoration(.{ .graph_connector = .{
                .glyph = @intCast(glyphs[index].cp),
                .color = if (color) |id| resolveColorId(theme, id) else fg,
            } });
            index += 1;
            continue;
        }
        var run: std.ArrayList(u8) = .empty;
        defer run.deinit(doc.allocator);
        while (index < glyphs.len and optionalColorEql(glyphs[index].color, color) and !isGraphConnectorGlyph(glyphs[index].cp)) : (index += 1) {
            var buffer: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(glyphs[index].cp, &buffer) catch 0;
            try run.appendSlice(doc.allocator, buffer[0..len]);
        }
        const span = try doc.createElement(.span);
        try span.setStyle(.{ .white_space = .pre, .color = if (color) |id| resolveColorId(theme, id) else null });
        _ = try span.appendText(run.items);
        _ = try graph.appendChild(span);
    }
}

fn optionalColorEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn resolveColorId(theme: ?*const theme_colors_mod.ThemeColors, id: []const u8) ui.Color {
    const default_color = if (std.mem.eql(u8, id, scm_history.history_item_ref_color))
        ui.Color{ .r = 117, .g = 190, .b = 255 }
    else if (std.mem.eql(u8, id, scm_history.history_item_remote_ref_color))
        ui.Color{ .r = 177, .g = 128, .b = 215 }
    else if (std.mem.eql(u8, id, scm_history.history_item_base_ref_color))
        ui.Color{ .r = 234, .g = 92, .b = 0 }
    else if (std.mem.eql(u8, id, "scmGraph.foreground1"))
        ui.Color{ .r = 255, .g = 176, .b = 0 }
    else if (std.mem.eql(u8, id, "scmGraph.foreground2"))
        ui.Color{ .r = 220, .g = 38, .b = 127 }
    else if (std.mem.eql(u8, id, "scmGraph.foreground3"))
        ui.Color{ .r = 153, .g = 79, .b = 0 }
    else if (std.mem.eql(u8, id, "scmGraph.foreground4"))
        ui.Color{ .r = 64, .g = 176, .b = 166 }
    else if (std.mem.eql(u8, id, "scmGraph.foreground5"))
        ui.Color{ .r = 182, .g = 109, .b = 255 }
    else
        ui.Color{ .r = 204, .g = 204, .b = 204 };
    if (theme) |palette| return palette.colorOr(id, default_color);
    return default_color;
}

fn statusColor(status: u8, theme: ?*const theme_colors_mod.ThemeColors) ui.Color {
    const default_color = switch (status) {
        'D', 'U' => ui.Color{ .r = 214, .g = 80, .b = 80 },
        'A', '?' => ui.Color{ .r = 90, .g = 170, .b = 90 },
        'R' => ui.Color{ .r = 200, .g = 160, .b = 70 },
        else => ui.Color{ .r = 200, .g = 180, .b = 90 },
    };
    if (theme) |palette| {
        const id = switch (status) {
            'D', 'U' => "gitDecoration.deletedResourceForeground",
            'A', '?' => "gitDecoration.addedResourceForeground",
            'R' => "gitDecoration.renamedResourceForeground",
            else => "gitDecoration.modifiedResourceForeground",
        };
        return palette.colorOr(id, default_color);
    }
    return default_color;
}

const scm_history_hover_chrome: usize = 4;
const scm_history_hover_max_width: usize = 60;
const scm_history_hover_max_height: usize = 12;

const ScmHistoryHoverSize = struct {
    /// Border-box size of the overlay surface.
    width: usize,
    height: usize,
    /// Content-box size of the DOM root inside border and padding.
    content_width: usize,
    content_height: usize,
};

fn scmHistoryHoverSize(max_width: usize, max_height: usize, lines: usize) ScmHistoryHoverSize {
    const width = @min(max_width, scm_history_hover_max_width);
    const height = @min(max_height, @min(lines + scm_history_hover_chrome, scm_history_hover_max_height));
    return .{
        .width = width,
        .height = height,
        .content_width = width -| scm_history_hover_chrome,
        .content_height = height -| scm_history_hover_chrome,
    };
}

fn paintScmHistoryHover(
    holder: *ui.Node,
    content: []const u8,
    size: ScmHistoryHoverSize,
    background: ui.Color,
    foreground: ui.Color,
) !void {
    const doc = holder.ownerDocument();
    const root = holder.firstChild() orelse root: {
        const element = try doc.createElement(.div);
        _ = try element.appendText(content);
        _ = try holder.appendChild(element);
        break :root element;
    };
    if (root.firstChild()) |child| {
        if (child.kind() == .text and !std.mem.eql(u8, child.textData(), content)) try root.setTextContent(content);
    } else try root.setTextContent(content);
    const style = ui.Style{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(size.content_width) },
        .height = .{ .cells = @floatFromInt(size.content_height) },
        .background = background,
        .color = foreground,
        .padding = .all(2),
        .white_space = .pre,
        .overflow = .hidden,
    };
    if (!std.meta.eql(root.style(), style)) try root.setStyle(style);
}

// Existing terminal palette metadata is preserved; upstream f1=false
// and additional action preconditions will be aligned separately.
const viewAction = @import("../../../browser/parts/views/viewPane.zig").viewAction;
pub const view_actions = [_]@import("../../../../platform/actions/common/actions.zig").Action2{
    viewAction(SCMHistoryViewPane, .registered, .{ .id = REFRESH_GRAPH_ACTION_ID, .title = "Source Control Graph: Refresh", .category = "Source Control" }, true, SCMHistoryViewPane.refreshAction, .{}),
    viewAction(SCMHistoryViewPane, .registered, .{ .id = PICK_HISTORY_ITEM_REFS_ACTION_ID, .title = "Source Control Graph: Select History Item References", .category = "Source Control" }, true, SCMHistoryViewPane.pickHistoryItemRef, .{}),
    viewAction(SCMHistoryViewPane, .registered, .{ .id = REVEAL_CURRENT_HISTORY_ITEM_ACTION_ID, .title = "Source Control Graph: Go to Current History Item", .category = "Source Control" }, true, SCMHistoryViewPane.revealCurrentHistoryItem, .{}),
    viewAction(SCMHistoryViewPane, .registered, .{ .id = SET_LIST_VIEW_MODE_ACTION_ID, .title = "Source Control Graph: View as List", .category = "Source Control" }, true, SCMHistoryViewPane.setViewMode, .{@as(ViewMode, .list)}),
    viewAction(SCMHistoryViewPane, .registered, .{ .id = SET_TREE_VIEW_MODE_ACTION_ID, .title = "Source Control Graph: View as Tree", .category = "Source Control" }, true, SCMHistoryViewPane.setViewMode, .{@as(ViewMode, .tree)}),
};

pub const VIEW_CHANGES_ID = "workbench.scm.action.graph.viewChanges";

pub const ViewChanges = struct {
    view: *const SCMHistoryViewPane,
    item: *const history.ISCMHistoryItem,

    fn run(_: *anyopaque, accessor: ServicesAccessor, argument: command_api.CommandArgument) !void {
        const request = argument.as(ViewChanges) orelse return error.InvalidArgument;
        const view = request.view;
        const scm_views = view.scm_view_service orelse return;
        const active = (scm_views.active_repository orelse return).get() orelse return;
        const provider = active.repository.provider;
        const graph = provider.historyProvider() orelse return;
        if (graph != view.provider) return;
        const current = graph.currentRef() orelse return;
        var arena = std.heap.ArenaAllocator.init(view.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const comparison = (try resolve(allocator, request.item, current, graph.remoteRef(), view.merge_base)) orelse return;
        const source = try history_source.getMultiDiffSourceUri(allocator, provider.root_path orelse "", .{
            .repositoryId = provider.id,
            .historyItemId = comparison.id,
            .historyItemParentId = comparison.parent,
            .historyItemDisplayId = "",
        });
        const editors = try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id);
        try editors.openMultiDiffSource(source, comparison.title);
    }

    const Comparison = struct { id: []const u8, parent: []const u8, title: []const u8 };

    pub fn resolve(allocator: Allocator, item: *const history.ISCMHistoryItem, current: history.ISCMHistoryItemRef, remote: ?history.ISCMHistoryItemRef, merge_base: ?[]const u8) !?Comparison {
        const incoming = std.mem.eql(u8, item.id, history.SCMIncomingHistoryItemId);
        if (remote) |ref| {
            if (incoming or std.mem.eql(u8, item.id, history.SCMOutgoingHistoryItemId)) {
                const parent = merge_base orelse return null;
                const left = if (incoming) current else ref;
                const right = if (incoming) ref else current;
                return .{
                    .id = right.id,
                    .parent = parent,
                    .title = try std.fmt.allocPrint(allocator, "{s} - {s} ↔ {s}", .{ item.subject, left.name, right.name }),
                };
            }
        }
        if (item.parent_ids.len == 0) return null;
        const parent = item.parent_ids[0];
        return .{
            .id = item.id,
            .parent = if (remote != null and std.mem.eql(u8, parent, history.SCMIncomingHistoryItemId)) merge_base orelse return null else parent,
            .title = try std.fmt.allocPrint(allocator, "{s} - {s}", .{ item.display_id orelse item.id, item.subject }),
        };
    }

    fn withoutSelection(_: *anyopaque, _: ServicesAccessor) !void {}
};

pub const view_changes_action = actions.Action2{
    .command = .{ .id = VIEW_CHANGES_ID, .title = "Open Changes", .icon = "diff-multiple" },
    .menus = &.{
        .{ .id = actions.menu_ids.SCMHistoryItemContext, .group = "inline", .order = 1 },
        .{ .id = actions.menu_ids.SCMHistoryItemContext, .group = "0_view", .order = 1 },
    },
    .context = @constCast(&{}),
    .run_fn = ViewChanges.withoutSelection,
    .run_with_argument_fn = ViewChanges.run,
};

pub const graph_menu_action = @import("../../../browser/parts/sidebar/sidebarPart.zig").viewMenuAction(GRAPH_MENU_ACTION_ID, "Graph More Actions", "graph");
