// Port of the terminal subset of
// `src/vs/workbench/contrib/scm/browser/scmViewPane.ts`: the Source Control
// side bar's Changes view (the commit-message input, repository rows, resource
// groups and resource rows) plus the portable
// `SCMTreeSorter`/`SCMTreeFilter` behavior.
//
// Faithful pieces: single-repository tree input (groups directly below the
// root unless `scm.alwaysShowRepositories`), the commit-message input and its
// accept action, Merge/Staged/Changes groups with their inline count badges,
// list/tree view modes (`scm.defaultViewMode`), list sort keys
// (`scm.defaultViewSortKey`), compact folders (`scm.compactFolders`), file
// labels (name + dimmed relative directory), Git decoration letters/colors,
// strike-through for deleted resources and the faded row class. Selection,
// hover, wheel scrolling, Home/End/PageUp/PageDown and Left/Right/Space
// collapse behavior follow the tree widget contract.
//
// Terminal adaptations:
// - `SCMInputWidget`'s editor is projected as a wrapped multiline InputBox:
//   Enter inserts a newline and grows the box up to `scm.inputMaxLineCount`
//   lines, while Ctrl+Enter accepts the input. The placeholder is formatted
//   with the `scm.acceptInput` keybinding label like upstream's
//   `SCMInputWidget`. The input scrolls with the Git action button and
//   resource rows. Named branches have a split commit menu.
// - Both compiled and extension-host providers own the input command and
//   action button. Codicon markup becomes cells in the button label.
// - File and folder icons use the active workbench file icon theme. Rows and the tree
//   scrollbar are one cell tall.
// - Input validation/history, multi-selection, tree filtering and automatic
//   reveal are unported.
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const themables = @import("../../../../base/common/themables.zig");
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const Allocator = std.mem.Allocator;
const menus = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const platformObservable = @import("../../../../platform/observable/common/platformObservableUtils.zig");
const autorunModule = @import("../../../../base/common/observableInternal/reactions/autorun.zig");
const observableValueModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");
const observable = @import("../../../../base/common/observable.zig");
const OverlayContext = @import("../../../../platform/contextkey/browser/contextKeyService.zig").OverlayContext;
const menu_service = @import("../../../../platform/actions/common/menuService.zig");
const MenuService = menu_service.MenuService;
const MenuItemAction = menu_service.MenuItemAction;
const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;

const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const views = @import("../../../common/views.zig");
const scm = @import("../common/scm.zig");
const resource_tree = @import("../../../../base/common/resourceTree.zig");
const comparers = @import("../../../../base/common/comparers.zig");
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");
const css = @import("./media/scm_css.zig");
const IndentGuides = @import("../../../../base/browser/ui/tree/abstractTree.zig").RenderIndentGuides;

pub const SET_LIST_VIEW_MODE_ACTION_ID = "workbench.scm.action.setListViewMode";
pub const SET_TREE_VIEW_MODE_ACTION_ID = "workbench.scm.action.setTreeViewMode";
pub const SET_SORT_BY_NAME_ACTION_ID = "workbench.scm.action.setSortKey.name";
pub const SET_SORT_BY_PATH_ACTION_ID = "workbench.scm.action.setSortKey.path";
pub const SET_SORT_BY_STATUS_ACTION_ID = "workbench.scm.action.setSortKey.status";
pub const REFRESH_ACTION_ID = "git.refresh";
pub const CHANGES_MENU_ACTION_ID = "workbench.scm.action.showChangesMenu";
pub const COMMIT_ACTION_ID = "git.commit";
const view_sort_menu = menus.MenuId{ .id = "SCMViewSort" };
const in_view = keys.Expr{ .Equals = .{ .key = "view", .value = .{ .string = scm.VIEW_PANE_ID } } };
const has_repositories = keys.Expr{ .NotEquals = .{ .key = "scmRepositoryCount", .value = .{ .number = 0 } } };
const list_view = keys.Expr{ .Equals = .{ .key = "scmViewMode", .value = .{ .string = "list" } } };

pub fn registerMenus(registry: *menus.MenuRegistry) !void {
    try registry.appendSubmenuItem(menus.menu_ids.SCMTitle, .{
        .title = "View & Sort",
        .submenu = view_sort_menu,
        .when = &.{ .And = @constCast(&[_]*const keys.Expr{ &in_view, &has_repositories }) },
        .group = "0_view&sort",
        .order = 1,
    });
    for ([_]menus.IMenuItem{
        .{ .command = .{ .id = SET_LIST_VIEW_MODE_ACTION_ID, .title = "View as List", .toggled = &list_view }, .group = "1_viewmode" },
        .{ .command = .{ .id = SET_TREE_VIEW_MODE_ACTION_ID, .title = "View as Tree", .toggled = &.{ .Equals = .{ .key = "scmViewMode", .value = .{ .string = "tree" } } } }, .group = "1_viewmode" },
    }) |item| try registry.appendMenuItem(view_sort_menu, item);
    inline for (.{
        .{ SET_SORT_BY_NAME_ACTION_ID, "Sort Changes by Name", "name" },
        .{ SET_SORT_BY_PATH_ACTION_ID, "Sort Changes by Path", "path" },
        .{ SET_SORT_BY_STATUS_ACTION_ID, "Sort Changes by Status", "status" },
    }) |entry| try registry.appendMenuItem(view_sort_menu, .{
        .command = .{ .id = entry[0], .title = entry[1], .precondition = &list_view, .toggled = &.{ .Equals = .{ .key = "scmViewSortKey", .value = .{ .string = entry[2] } } } },
        .group = "2_sort",
    });
}

pub fn appendSecondary(menu: *Menu, service: *MenuService, parent: keys.IContext, view: *const SCMViewPane) !void {
    var context = OverlayContext{ .parent = parent, .overlay = &.{
        .{ .key = "view", .value = .{ .string = scm.VIEW_PANE_ID } },
        .{ .key = "scmRepositoryCount", .value = .{ .number = @floatFromInt(view.service.repositoryCount()) } },
        .{ .key = "scmViewMode", .value = .{ .string = @tagName(view.viewMode()) } },
        .{ .key = "scmViewSortKey", .value = .{ .string = @tagName(view.effectiveSortKey()) } },
    } };
    try menu.appendMenuActions(service, menus.menu_ids.SCMTitle, context.interface(), true);
}

fn resourceActionGlyph(action: *const MenuItemAction) u21 {
    const icon = action.item.icon orelse return '•';
    if (std.mem.eql(u8, icon, "go-to-file")) return '⇥';
    if (std.mem.eql(u8, icon, "compare-changes")) return '▤';
    if (std.mem.eql(u8, icon, "discard")) return '↶';
    if (std.mem.eql(u8, icon, "add")) return '+';
    if (std.mem.eql(u8, icon, "remove")) return '−';
    return '•';
}

pub const ISCMService = scm.ISCMService;
pub const ISCMRepository = scm.ISCMRepository;
pub const ISCMResource = scm.ISCMResource;
pub const ISCMResourceGroup = scm.ISCMResourceGroup;
pub const ISCMInput = scm.ISCMInput;

/// Upstream `ViewSortKey` (browser-only in `scmViewPane.ts`).
pub const ViewSortKey = enum { path, name, status };

/// `scm.providerCountBadge`; only the repository header row uses it.
pub const ProviderCountBadge = enum { hidden, auto, visible };

pub const Config = struct {
    default_view_mode: scm.ViewMode = .list,
    default_view_sort_key: ViewSortKey = .path,
    always_show_repositories: bool = false,
    provider_count_badge: ProviderCountBadge = .hidden,
    compact_folders: bool = true,
    show_action_button: bool = true,
    decoration_colors: bool = true,
    decoration_badges: bool = true,
    indent_guides: IndentGuides = .on_hover,
    always_show_actions: bool = false,
    inline_open_file_action: bool = true,
    open_diff_on_click: bool = true,
    /// `scm.showInputActionButton`: hide the commit toolbar while keeping the
    /// message box and its accept shortcut.
    show_input_action_button: bool = true,
    /// `scm.inputMinLineCount`/`scm.inputMaxLineCount`, clamped to 1..50 as
    /// upstream `SCMInputWidget.getContentHeight` does.
    input_min_line_count: usize = 1,
    input_max_line_count: usize = 10,

    pub fn read(service: IConfigurationService) Config {
        var config = Config{};
        config.default_view_mode = if (std.mem.eql(u8, service.getString("scm.defaultViewMode") orelse "list", "list")) .list else .tree;
        if (service.getString("scm.defaultViewSortKey")) |value| {
            config.default_view_sort_key = std.meta.stringToEnum(ViewSortKey, value) orelse .path;
        }
        if (service.getString("scm.providerCountBadge")) |value| {
            config.provider_count_badge = std.meta.stringToEnum(ProviderCountBadge, value) orelse .hidden;
        }
        if (service.getString("workbench.tree.renderIndentGuides")) |value| config.indent_guides = IndentGuides.fromString(value);
        config.always_show_repositories = service.getBool("scm.alwaysShowRepositories", config.always_show_repositories);
        config.compact_folders = service.getBool("scm.compactFolders", config.compact_folders);
        config.show_input_action_button = service.getBool("scm.showInputActionButton", config.show_input_action_button);
        config.show_action_button = service.getBool("scm.showActionButton", config.show_action_button);
        config.input_min_line_count = readLineCount(service, "scm.inputMinLineCount", config.input_min_line_count);
        config.input_max_line_count = readLineCount(service, "scm.inputMaxLineCount", config.input_max_line_count);
        const decorations = service.getBool("git.decorations.enabled", true);
        config.decoration_colors = decorations and service.getBool("explorer.decorations.colors", config.decoration_colors);
        config.decoration_badges = decorations and service.getBool("explorer.decorations.badges", config.decoration_badges);
        config.always_show_actions = service.getBool("scm.alwaysShowActions", config.always_show_actions);
        config.inline_open_file_action = service.getBool("git.showInlineOpenFileAction", config.inline_open_file_action);
        config.open_diff_on_click = service.getBool("git.openDiffOnClick", config.open_diff_on_click);
        return config;
    }
};

fn readLineCount(service: IConfigurationService, key: []const u8, default: usize) usize {
    const value = service.getValue(key) orelse return default;
    const number: f64 = switch (value.*) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => return default,
    };
    if (std.math.isNan(number)) return default;
    return @intFromFloat(std.math.clamp(@round(number), 1, 50));
}

pub const Host = struct {
    const Menus = struct { service: *MenuService, keys: keys.IContextKeyService };
    layout: ?*const @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService = null,
    command_service: ?@import("../../../../editor/common/languages.zig").CommandHost = null,
    group_menus: ?Menus = null,
    editor_service: ?@import("../../../services/editor/common/editorService.zig").IEditorService = null,
    context_menu: ?@import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    views_service: ?@import("../../../services/views/common/viewsService.zig").IViewsService = null,
    /// Upstream `SCMInputWidget` looks up `scm.acceptInput` through the
    /// keybinding service to format `{0}` in the placeholder.
    command_labels: ?@import("../../../../platform/keybinding/common/keybinding.zig").CommandKeybindingLabels = null,
};

const RowKind = enum { repository, group, folder, resource, welcome };

const Row = struct {
    kind: RowKind,
    repository: ?*const ISCMRepository = null,
    group: ?*const ISCMResourceGroup = null,
    resource_menu: ?*menu_service.Menu = null,
    /// View-owned identity used to preserve the selection across a refresh.
    /// Groups/folders include the repository id so multiple repositories do
    /// not share collapse state.
    key: []const u8 = "",
    /// Resource `source_path` (view-owned), used to look the resource up in
    /// its group when it is opened.
    path: []const u8 = "",
    /// Display label: repository name, group label, folder name or file name.
    label: []const u8 = "",
    /// Dimmed relative directory of a resource (list mode only).
    description: ?[]const u8 = null,
    /// Group/repository resource count.
    count: ?usize = null,
    depth: usize = 0,
    collapsible: bool = false,
    collapsed: bool = false,
    letter: ?[]const u8 = null,
    color: ?[]const u8 = null,
    strike_through: bool = false,
    faded: bool = false,
};

/// Selection identity captured before a rebuild so the row under the cursor
/// survives refreshes, collapse changes and view-mode switches.
const RowIdentity = struct {
    kind: RowKind,
    key: []u8,

    fn capture(allocator: Allocator, row: Row) !RowIdentity {
        return .{ .kind = row.kind, .key = try allocator.dupe(u8, row.key) };
    }

    fn deinit(self: *RowIdentity, allocator: Allocator) void {
        allocator.free(self.key);
        self.* = undefined;
    }

    fn matches(self: RowIdentity, row: Row) bool {
        return self.kind == row.kind and std.mem.eql(u8, self.key, row.key);
    }
};

const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;

pub const SCMViewPane = struct {
    pub const ID = scm.VIEW_PANE_ID;

    allocator: Allocator,
    service: *ISCMService,
    scm_view_service: ?scm.ISCMViewService = null,
    window: ?*dispatch.Queue = null,
    visible_listener: ?Subscription = null,
    added_listener: ?Subscription = null,
    removed_listener: ?Subscription = null,
    items: std.AutoHashMapUnmanaged(*ISCMRepository, *RepositoryItem) = .empty,
    host: Host,
    config: Config = .{},
    compact_folders_config: ?*platformObservable.ConfigurationObservable(bool) = null,
    compact_folders_reaction: ?*autorunModule.AutorunObserver(void) = null,
    view_mode: scm.ViewMode = .list,
    sort_key: ViewSortKey = .path,
    view_mode_overridden: bool = false,
    sort_key_overridden: bool = false,

    rows: std.ArrayList(Row),
    /// Selected row index into `rows`; null until the user interacts, like an
    /// unfocused browser tree.
    selection: ?usize = null,
    /// Independent focus row for listSelectionNavigation's updateFocus.
    focus_index: ?usize = null,
    selection_slice: [1]usize = .{0},
    multi_selection: std.ArrayList(usize) = .empty,
    scroll: usize = 0,
    hovered_row: ?usize = null,
    hovered_col: ?usize = null,
    list_hovered: bool = false,
    list_focused: bool = false,
    pane_focused: bool = false,
    list_focus: list_service.ListFocus,
    visible_rows: usize = 0,
    /// Rows above the list: the section header plus its divider while the view
    /// paints them, zero when the side bar part paints the title.
    header_rows: usize = 0,

    theme: ?*const theme_colors_mod.ThemeColors = null,
    color_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    file_icons: *const file_icon.FileIconThemeData = &.{},
    arena: std.heap.ArenaAllocator,
    /// The terminal projection of `SCMInputWidget` for the active repository.
    input_box: ui.InputBox,
    input_box_width: usize = 0,
    formatted_placeholder: ?[]u8 = null,
    input_area: ?*ui.Node = null,
    input_editor: ?*ui.Node = null,
    input_holder: ?*ui.Node = null,
    action_button: ?*ui.Node = null,
    action_button_primary: ?*ui.Node = null,
    action_button_primary_label: ?*ui.Node = null,
    action_button_dropdown: ?*ui.Node = null,
    action_button_divider: ?*ui.Node = null,
    action_button_dropdown_icon: ?*ui.Node = null,
    /// Title used to build the retained action-button label nodes. Kept so the
    /// side bar's per-frame render does not recreate a live spinner node.
    action_button_label_title: ?[]u8 = null,
    /// Retained DOM row host for the virtualized list. The host owns the
    /// ScrollView and recycles row templates while the visible window moves.
    row_host: ?ui.RowHost = null,
    list_body: ViewBody = .{},
    header_body: ViewBody = .{},
    input_focused: bool = false,
    input_rows: usize = 0,
    hovered_input_action: ?InputAction = null,
    collapsed_repositories: std.StringHashMap(void),
    collapsed_groups: std.StringHashMap(void),
    collapsed_folders: std.StringHashMap(void),
    actions: [3]views.TitleAction = undefined,

    pub fn init(allocator: Allocator, service: *ISCMService, host: Host) SCMViewPane {
        return .{
            .allocator = allocator,
            .list_focus = .init(allocator),
            .service = service,
            .host = host,
            .rows = .empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .input_box = ui.InputBox.init(allocator),
            .collapsed_repositories = std.StringHashMap(void).init(allocator),
            .collapsed_groups = std.StringHashMap(void).init(allocator),
            .collapsed_folders = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *SCMViewPane) void {
        if (self.action_button_label_title) |title| self.allocator.free(title);
        self.action_button_label_title = null;
        if (self.color_listener) |listener| listener.dispose();
        if (self.visible_listener) |listener| listener.dispose();
        if (self.added_listener) |listener| listener.dispose();
        if (self.removed_listener) |listener| listener.dispose();
        var items = self.items.valueIterator();
        while (items.next()) |item| item.*.destroy();
        self.items.deinit(self.allocator);
        self.detachConfiguration();
        self.list_focus.deinit();
        self.multi_selection.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.input_box.deinit();
        if (self.row_host) |*host| {
            host.destroy();
            host.deinit();
            self.row_host = null;
        }
        if (self.formatted_placeholder) |text| self.allocator.free(text);
        if (self.input_area) |area| {
            area.remove();
            area.release();
        }
        self.list_body.deinit();
        self.header_body.deinit();
        self.arena.deinit();
        freeMapKeys(&self.collapsed_repositories, self.allocator);
        freeMapKeys(&self.collapsed_groups, self.allocator);
        freeMapKeys(&self.collapsed_folders, self.allocator);
        self.collapsed_repositories.deinit();
        self.collapsed_groups.deinit();
        self.collapsed_folders.deinit();
        self.* = undefined;
    }

    // ------------------------------------------------------------------
    // View state
    // ------------------------------------------------------------------

    /// Upstream observes `scm.compactFolders` directly in the view. The
    /// terminal keeps the pushed `Config` for the other settings and mirrors
    /// the compact-folders key through an observable/reaction.
    pub fn setConfiguration(self: *SCMViewPane, service: ?@import("../../../../platform/configuration/common/configuration.zig").IConfigurationService) !void {
        self.detachConfiguration();
        if (service) |config| {
            const config_observable = try platformObservable.observableConfigValue(
                bool,
                self.allocator,
                config,
                "scm.compactFolders",
                true,
                null,
            );
            self.compact_folders_config = config_observable;
            self.compact_folders_reaction = autorunModule.autorun(self.allocator, self, CompactFoldersRun.run, null) catch |err| {
                config_observable.destroy();
                self.compact_folders_config = null;
                return err;
            };
        }
    }

    pub fn detachConfiguration(self: *SCMViewPane) void {
        if (self.compact_folders_reaction) |reaction| reaction.destroy();
        self.compact_folders_reaction = null;
        if (self.compact_folders_config) |config| config.destroy();
        self.compact_folders_config = null;
    }

    const CompactFoldersRun = struct {
        fn run(self: *SCMViewPane, reader: *autorunModule.AutorunReader) !void {
            const config = self.compact_folders_config orelse return;
            const enabled = config.observable().read(&reader.reader);
            if (self.config.compact_folders == enabled) return;
            self.config.compact_folders = enabled;
            self.refresh();
        }
    };

    pub fn setConfig(self: *SCMViewPane, config: Config) void {
        self.config = config;
        var items = self.items.valueIterator();
        while (items.next()) |item| {
            for (item.*.listeners.values()) |entry| {
                if (entry.actions) |actions| actions.refreshResourceMenus() catch {};
            }
        }
        self.applyConfiguredViewState();
        self.refresh();
    }

    fn applyConfiguredViewState(self: *SCMViewPane) void {
        if (!self.view_mode_overridden) self.view_mode = self.config.default_view_mode;
        if (!self.sort_key_overridden) self.sort_key = self.config.default_view_sort_key;
    }

    pub fn setViewMode(self: *SCMViewPane, mode: scm.ViewMode) void {
        if (self.view_mode == mode) return;
        self.view_mode = mode;
        self.view_mode_overridden = true;
        self.refresh();
    }

    pub fn setViewSortKey(self: *SCMViewPane, key: ViewSortKey) void {
        if (self.sort_key == key) return;
        self.sort_key = key;
        self.sort_key_overridden = true;
        self.refresh();
    }

    pub fn viewMode(self: *const SCMViewPane) scm.ViewMode {
        return self.view_mode;
    }

    pub fn viewSortKey(self: *const SCMViewPane) ViewSortKey {
        return self.sort_key;
    }

    fn effectiveSortKey(self: *const SCMViewPane) ViewSortKey {
        return if (self.view_mode == .tree) .path else self.sort_key;
    }

    pub fn titleActions(self: *SCMViewPane) []const views.TitleAction {
        const has_repository = self.service.repositoryCount() > 0;
        self.actions[0] = .{
            .id = COMMIT_ACTION_ID,
            .label = "Commit",
            .icon = icon_presentation.codicon(codicons.Codicon.check, "✓"),
            .enabled = self.canCommit(),
        };
        self.actions[1] = .{
            .id = REFRESH_ACTION_ID,
            .label = "Refresh",
            .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻"),
            .enabled = has_repository,
        };
        self.actions[2] = .{
            .id = CHANGES_MENU_ACTION_ID,
            .label = "More Actions",
            .icon = icon_presentation.codicon(codicons.Codicon.ellipsis, "…"),
            .enabled = has_repository,
        };
        return &self.actions;
    }

    // ------------------------------------------------------------------
    // Row building
    // ------------------------------------------------------------------

    // onDidChangeVisibleRepositories owns subscriptions for visible items.
    // Groups can be added after extension activation.
    const RepositoryItem = struct {
        view: *SCMViewPane,
        repository: *ISCMRepository,
        arena: std.heap.ArenaAllocator,
        update: dispatch.Task,
        button_reaction: ?*autorunModule.AutorunObserver(void) = null,
        metadata_listener: ?Subscription = null,
        visibility_listener: ?Subscription = null,
        input_listener: ?Subscription = null,
        groups_listener: ?Subscription = null,
        listeners: std.AutoArrayHashMapUnmanaged(*ISCMResourceGroup, GroupListeners) = .empty,

        const GroupListeners = struct {
            changed: Subscription,
            resources: Subscription,
            actions: ?*@import("menus.zig").SCMMenusItem,

            fn dispose(self: GroupListeners) void {
                self.changed.dispose();
                self.resources.dispose();
                if (self.actions) |actions| actions.destroy();
            }
        };

        fn destroy(self: *RepositoryItem) void {
            self.update.detach();
            if (self.button_reaction) |reaction| reaction.destroy();
            if (self.metadata_listener) |listener| listener.dispose();
            if (self.visibility_listener) |listener| listener.dispose();
            if (self.input_listener) |listener| listener.dispose();
            if (self.groups_listener) |listener| listener.dispose();
            self.arena.deinit();
            for (self.listeners.values()) |entry| entry.dispose();
            self.listeners.deinit(self.view.allocator);
            self.view.allocator.destroy(self);
        }

        fn listenToGroups(self: *RepositoryItem) !void {
            const groups = self.repository.provider.groups();
            var index = self.listeners.count();
            while (index > 0) {
                index -= 1;
                if (std.mem.indexOfScalar(*ISCMResourceGroup, groups, self.listeners.keys()[index]) != null) continue;
                self.listeners.values()[index].dispose();
                self.listeners.swapRemoveAt(index);
            }
            try self.listeners.ensureTotalCapacity(self.view.allocator, groups.len);
            for (groups) |group| {
                if (self.listeners.contains(group)) continue;
                const actions = if (self.view.host.group_menus) |services|
                    try @import("menus.zig").SCMMenusItem.create(self.view.allocator, services.service, services.keys, group, &self.view.config)
                else
                    null;
                errdefer if (actions) |item| item.destroy();
                const changed = if (actions) |item| try item.menu.onDidChange.listenSignal(self, updateChildren) else try group.on_did_change.listenSignal(self, updateChildren);
                errdefer changed.dispose();
                const resources = try group.on_did_change_resources.listenSignal(self, updateChildren);
                self.listeners.putAssumeCapacity(group, .{ .changed = changed, .resources = resources, .actions = actions });
            }
        }

        fn groupsChanged(self: *RepositoryItem) !void {
            // Removed groups cease to exist when this event returns. Detach
            // their listeners and replace rows borrowing them before then.
            try self.listenToGroups();
            self.update.cancel();
            self.view.refreshChildren(self.repository);
        }

        fn buttonChanged(self: *RepositoryItem, reader: *autorunModule.AutorunReader) !void {
            _ = self.repository.provider.action_button.?.read(&reader.reader);
            try self.updateChildren();
        }

        fn inputChanged(self: *RepositoryItem) !void {
            if (self.view.activeRepository() == self.repository) self.view.syncInput();
        }

        fn updateChildren(self: *RepositoryItem) !void {
            // The native queue serializes synchronous tree operations. A
            // single posted task per repository coalesces each RPC burst.
            if (self.update.queue != null) self.update.post() else self.view.refreshChildren(self.repository);
        }

        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *RepositoryItem = @ptrCast(@alignCast(context));
            self.view.refreshChildren(self.repository);
            return true;
        }
    };

    fn addRepository(self: *SCMViewPane, repository: *ISCMRepository) !void {
        if (self.items.contains(repository) or repository.provider.is_hidden) return;
        const item = try self.allocator.create(RepositoryItem);
        item.* = .{ .view = self, .repository = repository, .arena = .init(self.allocator), .update = .{ .queue = self.window, .context = item, .run = RepositoryItem.run } };
        errdefer item.destroy();
        if (repository.provider.action_button != null) {
            item.button_reaction = try autorunModule.autorun(self.allocator, item, RepositoryItem.buttonChanged, null);
        }
        if (repository.provider.on_did_change) |metadata| item.metadata_listener = try metadata.listenSignal(item, RepositoryItem.updateChildren);
        if (repository.input.on_did_change_visibility) |visibility| item.visibility_listener = try visibility.listenSignal(item, RepositoryItem.updateChildren);
        item.input_listener = try repository.input.on_did_change.listenSignal(item, RepositoryItem.inputChanged);
        item.groups_listener = try repository.provider.on_did_change_resource_groups.listenSignal(item, RepositoryItem.groupsChanged);
        try item.listenToGroups();
        try self.items.put(self.allocator, repository, item);
    }

    fn visibleChanged(change: scm.VisibleRepositoryChange, self: *SCMViewPane) !void {
        for (change.added) |repository| try self.addRepository(repository);
        // Capture selection while all previous row arenas are still alive.
        self.refresh();
        for (change.removed) |repository| {
            if (self.items.fetchRemove(repository)) |entry| entry.value.destroy();
        }
    }

    fn repositoryAdded(repository: *ISCMRepository, self: *SCMViewPane) !void {
        try visibleChanged(.{ .added = &.{repository} }, self);
    }

    fn repositoryRemoved(repository: *ISCMRepository, self: *SCMViewPane) !void {
        // The visibility event normally releases the item first.
        if (!self.items.contains(repository)) return;
        try visibleChanged(.{ .removed = &.{repository} }, self);
    }

    fn visibleRepositories(self: *const SCMViewPane) []const ISCMRepository {
        if (self.scm_view_service) |service| if (service.visible_repositories_fn != null) return service.visibleRepositories();
        return self.service.repositories();
    }

    pub fn attachRepositories(self: *SCMViewPane) !void {
        if (self.scm_view_service) |service| {
            if (service.on_did_change_visible_repositories) |changes| self.visible_listener = try changes.listenDisposable(self, visibleChanged);
        }
        if (self.visible_listener == null) {
            self.added_listener = try self.service.on_did_add_repository.listenDisposable(self, repositoryAdded);
        }
        // A lazy mount can see a repository before its debounced addition.
        // If removal cancels that addition the visibility delta omits both.
        // Release any borrowed item before SCMService frees the repository.
        self.removed_listener = try self.service.on_did_remove_repository.listenDisposable(self, repositoryRemoved);
        for (self.visibleRepositories()) |entry| {
            if (self.service.getRepository(entry.id)) |repository| try self.addRepository(repository);
        }
        self.refresh();
    }

    pub fn refresh(self: *SCMViewPane) void {
        self.refreshChildren(null);
    }

    pub fn activeChanged(self: *SCMViewPane) void {
        self.syncInput();
        self.input_rows = self.inputRowCount();
    }

    fn refreshChildren(self: *SCMViewPane, target: ?*ISCMRepository) void {
        self.ensureInputConfigured();
        var previous: ?RowIdentity = null;
        if (self.selection) |index| {
            if (index < self.rows.items.len) {
                previous = RowIdentity.capture(self.allocator, self.rows.items[index]) catch null;
            }
        }
        defer if (previous) |*identity| identity.deinit(self.allocator);

        self.hovered_row = null;
        const scoped = if (target) |repository| self.replaceRepositoryRows(repository) catch false else false;
        if (!scoped) {
            self.rows.clearRetainingCapacity();
            _ = self.arena.reset(.retain_capacity);
            self.buildRows() catch {};
        }
        self.activeChanged();
        self.restoreSelection(previous);
        self.notifySelectionChanged();
        self.clampScroll();
    }

    // ------------------------------------------------------------------
    // Commit input
    // ------------------------------------------------------------------

    fn ensureInputConfigured(self: *SCMViewPane) void {
        const context: ?*anyopaque = self;
        if (self.input_box.callback_context == context) return;
        self.input_box.callback_context = self;
        self.input_box.on_change = onInputChange;
        self.input_box.on_escape = onInputEscape;
        self.input_box.placeholder_when_focused = true;
        // Upstream `SCMInputWidget` uses a wrapped CodeEditorWidget: Enter
        // inserts a newline and Ctrl+Enter reaches `scm.acceptInput`.
        self.input_box.multiline = true;
        self.input_box.word_wrap = true;
    }

    fn activeRepository(self: *const SCMViewPane) ?*const ISCMRepository {
        if (self.scm_view_service) |service| {
            if (service.activeRepository()) |active| {
                if (self.items.contains(active.repository)) return active.repository;
            }
        }
        const repositories = self.visibleRepositories();
        if (repositories.len == 0) return null;
        return self.service.getRepository(repositories[0].id);
    }

    fn activeInput(self: *const SCMViewPane) ?ISCMInput {
        const repository = self.activeRepository() orelse return null;
        return repository.input;
    }

    fn inputVisible(self: *const SCMViewPane) bool {
        const input = self.activeInput() orelse return false;
        return input.visible();
    }

    fn inputDocument(self: *const SCMViewPane) ?*ui.Document {
        const area = self.input_area orelse return null;
        return area.ownerDocument();
    }

    fn inputLineCount(self: *const SCMViewPane) usize {
        if (!self.inputVisible()) return 0;
        return @max(self.input_box.visibleLineCount(self.inputDocument(), self.input_box_width), 1);
    }

    /// The editor rows plus the one-row gap before the action button. Upstream
    /// `InputRenderer.getHeight` adds 10px below the editor content.
    fn inputAreaHeight(self: *const SCMViewPane) usize {
        if (!self.inputVisible()) return 0;
        return self.inputLineCount() + 1;
    }

    fn inputRowCount(self: *const SCMViewPane) usize {
        if (self.showActionButton()) return self.actionButtonRow() + 1;
        return self.inputAreaHeight();
    }

    fn providerButton(self: *const SCMViewPane) ?*const scm.ActionButton {
        const repository = self.activeRepository() orelse return null;
        const value = repository.provider.action_button orelse return null;
        return value.get();
    }

    fn showActionButton(self: *const SCMViewPane) bool {
        const repository = self.activeRepository() orelse return false;
        if (repository.provider.action_button != null) return self.config.show_action_button and self.config.show_input_action_button and self.providerButton() != null;
        return repository.input.visible() and self.config.show_action_button and self.config.show_input_action_button and repository.provider.accept_input_command != null;
    }

    fn showCommitDropdown(self: *const SCMViewPane, width: usize) bool {
        return self.secondaryCommands().len != 0 and
            self.host.context_menu != null and self.host.views_service != null and width >= css.dropdown_width + 4;
    }

    fn repositoryHasChanges(repository: *const ISCMRepository) bool {
        for (repository.provider.groups()) |group| {
            if (group.resources().len > 0) return true;
        }
        return false;
    }

    fn canCommit(self: *const SCMViewPane) bool {
        const repository = self.activeRepository() orelse return false;
        const input = repository.input;
        if (!input.enabled()) return false;
        if (self.providerButton()) |button| {
            if (repository.provider.accept_input_command) |accept| {
                if (std.mem.eql(u8, button.command.id, accept.id)) return button.enabled;
            }
        }
        return repositoryHasChanges(repository);
    }

    fn syncInput(self: *SCMViewPane) void {
        const repository = self.activeRepository() orelse {
            self.input_box.placeholder = "";
            self.setInputFocused(false);
            self.input_rows = self.inputRowCount();
            return;
        };
        const input = repository.input;
        self.input_box.setEnabled(input.enabled());
        self.input_box.multiline = true;
        self.input_box.word_wrap = true;
        self.input_box.min_lines = self.config.input_min_line_count;
        self.input_box.max_lines = self.config.input_max_line_count;
        // scmInput.ts formats the provider template with the accept-input
        // binding label (`Ctrl+Enter` in the terminal keybinding layer).
        self.setInputPlaceholder(input.placeholder());
        self.input_box.setValue(input.value()) catch {};
        if (!input.visible() or !input.enabled()) self.setInputFocused(false);
        self.input_rows = self.inputRowCount();
    }

    fn acceptInputLabel(self: *const SCMViewPane) []const u8 {
        if (self.host.command_labels) |labels| {
            if (labels.lookup(labels.context, "scm.acceptInput")) |label| return label;
        }
        // Upstream falls back to `Cmd+Enter` on macOS, but the terminal
        // keybinding layer resolves `CtrlCmd` to Ctrl on every platform
        // because terminals do not deliver Cmd.
        return "Ctrl+Enter";
    }

    fn setInputPlaceholder(self: *SCMViewPane, template: []const u8) void {
        const label = self.acceptInputLabel();
        const formatted = std.mem.replaceOwned(u8, self.allocator, template, "{0}", label) catch null;
        if (self.formatted_placeholder) |text| self.allocator.free(text);
        self.formatted_placeholder = formatted;
        self.input_box.placeholder = formatted orelse "";
    }

    /// Accept the active provider's input. The provider reads and clears its
    /// own input, and can complete asynchronously after the focus changes.
    pub fn commitInput(self: *SCMViewPane) bool {
        const repository = self.activeRepository() orelse return false;
        const provider = repository.provider;
        const cmd = provider.accept_input_command orelse return false;
        const run = provider.execute_command orelse return false;
        run(provider.context, cmd) catch return false;
        return true;
    }

    fn secondaryCommands(self: *const SCMViewPane) []const []const scm.Command {
        if (self.providerButton()) |button| return button.secondary;
        return &.{};
    }

    /// SCMActionButton.setButton: group the provider's secondary commands and
    /// bind the captured repository, rather than supplying Git commands from
    /// the window. The current registered view is resolved when an action runs.
    pub fn showCommitMenu(self: *SCMViewPane, anchor: @import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor) !void {
        const service = self.host.context_menu orelse return;
        const views_service = self.host.views_service orelse return;
        const repository = self.activeRepository() orelse return;
        const menu = try Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        const repository_id = try arena.dupe(u8, repository.id);
        const ProviderAction = struct {
            views: @TypeOf(views_service),
            repository_id: []const u8,
            group: usize,
            index: usize,
            pub fn run(action: *@This()) !void {
                const view = action.views.getViewWithId(SCMViewPane) orelse return;
                const active = view.activeRepository() orelse return;
                if (!std.mem.eql(u8, active.id, action.repository_id)) return;
                const current = view.secondaryCommands();
                if (action.group >= current.len or action.index >= current[action.group].len) return;
                const execute = active.provider.execute_command orelse return;
                try execute(active.provider.context, current[action.group][action.index]);
            }
        };
        for (self.secondaryCommands(), 0..) |group, i| {
            if (group.len == 0) continue;
            if (menu.items.items.len != 0) try menu.separator();
            for (group, 0..) |cmd, j| try menu.addAction(try arena.dupe(u8, cmd.id), try arena.dupe(u8, cmd.title), null, ProviderAction{ .views = views_service, .repository_id = repository_id, .group = i, .index = j });
        }
        try service.showContextMenu(menu, anchor);
    }

    fn onInputChange(context: ?*anyopaque, value: []const u8) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context orelse return));
        const input = self.activeInput() orelse return;
        input.setValue(value, true);
        self.input_rows = self.inputRowCount();
    }

    fn onInputEscape(context: ?*anyopaque) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context orelse return));
        self.setInputFocused(false);
        self.input_box.focused = false;
        if (self.host.layout) |layout| layout.focusPart(.editor);
    }

    fn buildRows(self: *SCMViewPane) !void {
        const repositories = self.visibleRepositories();
        if (repositories.len == 0) {
            try self.rows.append(self.allocator, .{
                .kind = .welcome,
                .label = "No source control providers",
                .key = "",
            });
            return;
        }

        const show_repositories = self.config.always_show_repositories or repositories.len > 1;
        for (repositories) |entry| {
            const repository = self.service.getRepository(entry.id) orelse continue;
            if (repository.provider.is_hidden) continue;
            if (self.items.get(repository)) |item| {
                item.update.cancel();
                _ = item.arena.reset(.retain_capacity);
                std.mem.swap(std.heap.ArenaAllocator, &self.arena, &item.arena);
                defer std.mem.swap(std.heap.ArenaAllocator, &self.arena, &item.arena);
                try self.appendRepository(repository, show_repositories);
            } else try self.appendRepository(repository, show_repositories);
        }
    }

    fn replaceRepositoryRows(self: *SCMViewPane, repository: *ISCMRepository) !bool {
        const item = self.items.get(repository) orelse return false;
        const start = for (self.rows.items, 0..) |row, i| {
            if (row.kind == .repository and row.repository == repository) break i;
        } else return false;
        var end = start + 1;
        while (end < self.rows.items.len and self.rows.items[end].kind != .repository) end += 1;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var children: std.ArrayList(Row) = .empty;
        defer children.deinit(self.allocator);
        {
            std.mem.swap(std.heap.ArenaAllocator, &self.arena, &arena);
            defer std.mem.swap(std.heap.ArenaAllocator, &self.arena, &arena);
            std.mem.swap(@TypeOf(self.rows), &self.rows, &children);
            defer std.mem.swap(@TypeOf(self.rows), &self.rows, &children);
            try self.appendRepository(repository, true);
        }
        try self.rows.replaceRange(self.allocator, start, end - start, children.items);
        std.mem.swap(std.heap.ArenaAllocator, &item.arena, &arena);
        return true;
    }

    fn appendRepository(self: *SCMViewPane, repository: *ISCMRepository, show_repositories: bool) !void {
        if (!show_repositories) return self.appendGroups(repository, 0);
        const collapsed = self.collapsed_repositories.contains(repository.id);
        try self.rows.append(self.allocator, .{
            .kind = .repository,
            .repository = repository,
            .key = try self.arena.allocator().dupe(u8, repository.id),
            .label = try self.arena.allocator().dupe(u8, repository.provider.name),
            .count = repositoryResourceCount(repository),
            .depth = 0,
            .collapsible = true,
            .collapsed = collapsed,
        });
        if (!collapsed) try self.appendGroups(repository, 1);
    }

    fn appendGroups(self: *SCMViewPane, repository: *const ISCMRepository, depth: usize) !void {
        const arena = self.arena.allocator();
        const provider = repository.provider;
        for (provider.groups()) |group| {
            const resources = group.resources();
            // `SCMTreeFilter`: an empty group is hidden when it opted into
            // `hideWhenEmpty`.
            if (resources.len == 0 and group.hide_when_empty) continue;
            const group_key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ repository.id, group.id });
            const collapsed = self.collapsed_groups.contains(group_key);
            try self.rows.append(self.allocator, .{
                .kind = .group,
                .repository = repository,
                .group = group,
                .key = group_key,
                .label = try arena.dupe(u8, group.label),
                .count = resources.len,
                .depth = depth,
                .collapsible = true,
                .collapsed = collapsed,
            });
            if (collapsed) continue;

            if (self.view_mode == .tree) {
                try self.appendTreeGroup(repository, group, resources, depth + 1);
            } else {
                try self.appendListGroup(repository, group, resources, depth + 1);
            }
        }
    }

    fn appendListGroup(
        self: *SCMViewPane,
        repository: *const ISCMRepository,
        group: *const ISCMResourceGroup,
        resources: []const ISCMResource,
        depth: usize,
    ) !void {
        const order = try self.sortedResourceIndices(resources);
        for (order) |resource_index| {
            const resource = &resources[resource_index];
            try self.appendResourceRow(repository, group, resource, depth);
        }
    }

    fn appendResourceRow(
        self: *SCMViewPane,
        repository: *const ISCMRepository,
        group: *const ISCMResourceGroup,
        resource: *const ISCMResource,
        depth: usize,
    ) !void {
        const arena = self.arena.allocator();
        const root = group.provider.root_path;
        const relative = relativeLabel(resource.source_path, root);
        const split = std.fs.path.dirname(relative);
        const name = std.fs.path.basename(relative);
        // Upstream `hidePath` is true in tree mode: the folder rows already
        // describe the directory chain.
        const description: ?[]const u8 = if (self.view_mode == .list)
            if (split) |directory|
                if (directory.len == 0 or std.mem.eql(u8, directory, ".")) null else try arena.dupe(u8, directory)
            else
                null
        else
            null;
        const actions = if (self.items.get(@constCast(repository))) |item|
            if (item.listeners.get(@constCast(group))) |entry| entry.actions else null
        else
            null;
        try self.rows.append(self.allocator, .{
            .kind = .resource,
            .resource_menu = if (actions) |group_actions| try group_actions.getResourceMenu(resource) else null,
            .group = group,
            .key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ repository.id, resource.source_path }),
            .path = try arena.dupe(u8, resource.source_path),
            .label = try arena.dupe(u8, if (name.len > 0) name else relative),
            .description = description,
            .depth = depth,
            .letter = if (resource.decorations.letter) |letter| try arena.dupe(u8, letter) else null,
            .color = if (resource.decorations.color) |color| try arena.dupe(u8, color) else null,
            .strike_through = resource.decorations.strike_through,
            .faded = resource.decorations.faded,
        });
    }

    fn appendTreeGroup(
        self: *SCMViewPane,
        repository: *const ISCMRepository,
        group: *const ISCMResourceGroup,
        resources: []const ISCMResource,
        depth: usize,
    ) !void {
        const arena = self.arena.allocator();
        var tree = try resource_tree.ResourceTree(usize, void).init(arena, {}, "/");
        const root_path = group.provider.root_path orelse "";
        for (resources, 0..) |resource, index| {
            const relative = relativeLabel(resource.source_path, root_path);
            if (relative.len == 0) continue;
            _ = tree.add(relative, index) catch continue;
        }
        try self.appendTreeChildren(repository, group, resources, depth, tree.root, false);
    }

    fn appendTreeChildren(
        self: *SCMViewPane,
        repository: *const ISCMRepository,
        group: *const ISCMResourceGroup,
        resources: []const ISCMResource,
        depth: usize,
        node: *resource_tree.ResourceTree(usize, void).NodeType,
        compress_folders: bool,
    ) !void {
        const arena = self.arena.allocator();
        const TreeNode = resource_tree.ResourceTree(usize, void).NodeType;
        const children = node.childNodes();
        if (children.len == 0) return;
        const sorted = try arena.alloc(*TreeNode, children.len);
        @memcpy(sorted, children);
        support_sort.stable(*TreeNode, sorted, {}, treeChildLessThan);

        for (sorted) |child| {
            const is_folder = child.childrenCount() > 0;
            if (!is_folder) {
                if (child.element) |resource_index| {
                    if (resource_index < resources.len) {
                        try self.appendResourceRow(repository, group, &resources[resource_index], depth);
                    }
                }
                continue;
            }

            var current = child;
            var label = try arena.dupe(u8, child.name);
            // `SCMTreeCompressionDelegate.isIncompressible` treats a
            // top-level folder as incompressible (its parent is the resource
            // tree root); deeper single-child folder chains compress.
            if (self.config.compact_folders and compress_folders) {
                while (current.childrenCount() == 1) {
                    const only = current.childNodes()[0];
                    if (only.childrenCount() == 0) break;
                    label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ label, only.name });
                    current = only;
                }
            }
            const key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{s}", .{ repository.id, group.id, current.relative_path });
            const collapsed = self.collapsed_folders.contains(key);
            try self.rows.append(self.allocator, .{
                .kind = .folder,
                .group = group,
                .key = key,
                .label = label,
                .depth = depth,
                .collapsible = true,
                .collapsed = collapsed,
            });
            if (collapsed) continue;
            try self.appendTreeChildren(repository, group, resources, depth + 1, current, true);
        }
    }

    fn sortedResourceIndices(self: *SCMViewPane, resources: []const ISCMResource) ![]usize {
        const arena = self.arena.allocator();
        const order = try arena.alloc(usize, resources.len);
        for (order, 0..) |*value, index| value.* = index;
        support_sort.unstable(usize, order, SortContext{
            .key = self.effectiveSortKey(),
            .resources = resources,
        }, resourceLessThan);
        return order;
    }

    const SortContext = struct {
        key: ViewSortKey,
        resources: []const ISCMResource,
    };

    fn resourceLessThan(context: SortContext, a: usize, b: usize) bool {
        const one = context.resources[a];
        const other = context.resources[b];
        const result: i32 = switch (context.key) {
            .name => comparers.compareFileNames(std.fs.path.basename(one.source_path), std.fs.path.basename(other.source_path)),
            .status => blk: {
                const one_text = one.decorations.tooltip orelse "";
                const other_text = other.decorations.tooltip orelse "";
                const order = std.mem.order(u8, one_text, other_text);
                if (order != .eq) break :blk if (order == .lt) -1 else 1;
                break :blk comparers.comparePaths(one.source_path, other.source_path);
            },
            .path => comparers.comparePaths(one.source_path, other.source_path),
        };
        if (result != 0) return result < 0;
        // Stable order for equal names/paths, like Array.prototype.sort.
        return a < b;
    }

    fn treeChildLessThan(_: void, a: *resource_tree.ResourceTree(usize, void).NodeType, b: *resource_tree.ResourceTree(usize, void).NodeType) bool {
        const a_folder = a.childrenCount() > 0;
        const b_folder = b.childrenCount() > 0;
        if (a_folder != b_folder) return a_folder;
        return comparers.compareFileNames(a.name, b.name) < 0;
    }

    fn restoreSelection(self: *SCMViewPane, previous: ?RowIdentity) void {
        if (self.rows.items.len == 0 or self.selection == null) {
            if (self.rows.items.len == 0) {
                self.selection = null;
                self.focus_index = null;
            }
            self.ensureSelectionVisible();
            return;
        }
        if (previous) |identity| {
            for (self.rows.items, 0..) |row, index| {
                if (identity.matches(row)) {
                    self.selection = index;
                    self.focus_index = index;
                    self.ensureSelectionVisible();
                    return;
                }
            }
        }
        if (self.selection) |index| {
            if (index >= self.rows.items.len) {
                self.selection = self.rows.items.len - 1;
                self.focus_index = self.selection;
            }
        }
        self.ensureSelectionVisible();
    }

    // ------------------------------------------------------------------
    // Selection
    // ------------------------------------------------------------------

    pub fn resourceCount(self: *const SCMViewPane) usize {
        var count: usize = 0;
        for (self.rows.items) |row| {
            if (row.kind == .resource) count += 1;
        }
        return count;
    }

    pub fn selectedRowIndex(self: *const SCMViewPane) ?usize {
        const index = self.selection orelse return null;
        if (index >= self.rows.items.len) return null;
        return index;
    }

    pub fn selectedResource(self: *SCMViewPane) ?*ISCMResource {
        const index = self.selectedRowIndex() orelse return null;
        const row = &self.rows.items[index];
        if (row.kind != .resource) return null;
        return resolveResource(row);
    }

    /// Moves the selection by `delta` rows. With no selection a positive delta
    /// selects the first row and a negative delta the last, matching the tree
    /// widget's focus handling.
    pub fn moveSelection(self: *SCMViewPane, delta: isize) bool {
        if (self.rows.items.len == 0) return false;
        self.multi_selection.clearRetainingCapacity();
        if (self.selection) |current| {
            self.selection = offsetClamped(current, delta, self.rows.items.len - 1);
        } else {
            self.selection = if (delta >= 0) 0 else self.rows.items.len - 1;
        }
        self.focus_index = self.selection;
        self.ensureSelectionVisible();
        self.notifySelectionChanged();
        return true;
    }

    fn selectFirst(self: *SCMViewPane) bool {
        if (self.rows.items.len == 0) return false;
        self.multi_selection.clearRetainingCapacity();
        self.selection = 0;
        self.focus_index = 0;
        self.ensureSelectionVisible();
        self.notifySelectionChanged();
        return true;
    }

    fn selectLast(self: *SCMViewPane) bool {
        if (self.rows.items.len == 0) return false;
        self.multi_selection.clearRetainingCapacity();
        self.selection = self.rows.items.len - 1;
        self.focus_index = self.selection;
        self.ensureSelectionVisible();
        self.notifySelectionChanged();
        return true;
    }

    fn notifySelectionChanged(self: *SCMViewPane) void {
        self.list_focus.notifySelectionChanged();
    }

    fn ensureSelectionVisible(self: *SCMViewPane) void {
        defer self.focusSelection();
        const selected = (self.selection orelse return) + self.input_rows;
        if (self.visible_rows == 0) return;
        if (selected < self.scroll) {
            self.scroll = selected;
        } else if (selected >= self.scroll + self.visible_rows) {
            self.scroll = selected - self.visible_rows + 1;
        }
        self.clampScroll();
    }

    fn focusSelection(self: *SCMViewPane) void {
        const service = self.scm_view_service orelse return;
        const index = self.selectedRowIndex() orelse return;
        const row = self.rows.items[index];
        const id = if (row.repository) |repository| repository.id else if (row.group) |group| group.provider.id else return;
        const repository = self.service.getRepository(id) orelse return;
        service.focus(repository);
    }

    fn clampScroll(self: *SCMViewPane) void {
        const max_scroll = self.contentRowCount() -| self.visible_rows;
        if (self.scroll > max_scroll) {
            self.scroll = max_scroll;
            self.list_focus.notifyScrollChanged();
        }
    }

    fn contentRowCount(self: *const SCMViewPane) usize {
        return self.input_rows + self.rows.items.len;
    }

    fn toggleSelected(self: *SCMViewPane) bool {
        const index = self.selectedRowIndex() orelse return false;
        const row = self.rows.items[index];
        if (!row.collapsible) return false;
        self.setRowCollapsed(row) catch return false;
        return true;
    }

    fn setRowCollapsed(self: *SCMViewPane, row: Row) !void {
        const collapsed = !row.collapsed;
        switch (row.kind) {
            .repository => {
                _ = row.repository orelse return;
                try setMapOwned(&self.collapsed_repositories, self.allocator, row.key, collapsed);
            },
            .group => {
                _ = row.group orelse return;
                try setMapOwned(&self.collapsed_groups, self.allocator, row.key, collapsed);
            },
            .folder => {
                try setMapOwned(&self.collapsed_folders, self.allocator, row.key, collapsed);
            },
            .resource, .welcome => return,
        }
        self.refresh();
    }

    // ------------------------------------------------------------------
    // Interaction
    // ------------------------------------------------------------------

    pub fn registerList(self: *SCMViewPane, service: *list_service.ListService) !void {
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .focus_context_keys = &.{"scmViewFocus"},
            .run = runListCommand,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .scroll_boundary = listScrollBoundary,
            .clear_selection = clearListSelection,
            .has_focus = listHasFocus,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .select_all = selectAllList,
        });
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        if (self.multi_selection.items.len > 0) return self.multi_selection.items.len;
        return if (self.selectedRowIndex() != null) 1 else 0;
    }

    fn listHasFocus(context: *anyopaque) bool {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        return if (self.focus_index) |index| index < self.rows.items.len else false;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        if (self.rows.items.len == 0) return null;
        const index = self.focus_index orelse return null;
        return if (index < self.rows.items.len) index else null;
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        if (self.multi_selection.items.len > 0) return self.multi_selection.items;
        if (self.selection) |index| {
            if (index < self.rows.items.len) {
                self.selection_slice[0] = index;
                return self.selection_slice[0..1];
            }
        }
        return &.{};
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        if (indices.len == 0) {
            if (self.selection != null or self.multi_selection.items.len > 0) {
                self.selection = null;
                self.multi_selection.clearRetainingCapacity();
                self.notifySelectionChanged();
            }
        } else if (indices.len > 1) {
            self.multi_selection.clearRetainingCapacity();
            self.multi_selection.appendSlice(self.allocator, indices) catch return;
            self.notifySelectionChanged();
        } else if (indices[0] < self.rows.items.len) {
            if (self.selection == null or self.selection.? != indices[0] or self.multi_selection.items.len > 0) {
                self.selection = indices[0];
                self.multi_selection.clearRetainingCapacity();
                self.notifySelectionChanged();
            }
        }
    }

    fn clearListSelection(context: *anyopaque, _: bool) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        self.selection = null;
        self.multi_selection.clearRetainingCapacity();
        self.focus_index = null;
        self.notifySelectionChanged();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        if (self.rows.items.len == 0) return;
        self.multi_selection.clearRetainingCapacity();
        for (0..self.rows.items.len) |index| {
            self.multi_selection.append(self.allocator, index) catch break;
        }
        self.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        return list_service.scrollBoundaryFor(
            @floatFromInt(self.scroll),
            @floatFromInt(self.contentRowCount()),
            @floatFromInt(self.visible_rows),
        );
    }

    pub fn setPaneFocused(self: *SCMViewPane, focused: bool) void {
        self.pane_focused = focused;
        self.list_focus.setFocused(focused and !self.input_focused);
        if (self.input_box.currentNode()) |input| {
            if (focused and self.input_focused) {
                _ = input.focus();
            } else input.blur();
        }
    }

    fn setInputFocused(self: *SCMViewPane, focused: bool) void {
        self.input_focused = focused;
        self.list_focus.setFocused(self.pane_focused and !focused);
        if (self.input_box.currentNode()) |input| {
            if (focused) {
                _ = input.focus();
            } else input.blur();
        }
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        self.blurInput();
        var event = ui.KeyEvent{ .key = operation.key() };
        _ = try self.handleKey(&event);
    }

    pub fn handleBodyKey(self: *SCMViewPane, event: *ui.KeyEvent) !bool {
        return self.handleKey(event);
    }

    pub fn onBodyMouse(self: *SCMViewPane, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        return self.handleMouse(@constCast(event), rect);
    }

    pub fn bodyPointer(self: *SCMViewPane, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        return self.pointerAt(event, rect);
    }

    pub fn handleKey(self: *SCMViewPane, event: *ui.KeyEvent) !bool {
        self.ensureInputConfigured();

        // Ctrl-Enter is the upstream `scm.acceptInput` shortcut and commits
        // from the list as well as from the message box.
        if (event.mods.ctrl and !event.mods.alt and event.key == .enter) return self.commitInput();

        if (self.input_focused and self.inputVisible()) {
            self.input_box.focused = true;
            if (self.input_box.handleKey(event)) {
                self.input_rows = self.inputRowCount();
                self.clampScroll();
                return true;
            }
            switch (event.key) {
                .up => {
                    self.setInputFocused(false);
                    self.input_box.focused = false;
                    return self.moveSelection(-1);
                },
                .down => {
                    self.setInputFocused(false);
                    self.input_box.focused = false;
                    return self.moveSelection(1);
                },
                .page_up, .page_down => {
                    self.setInputFocused(false);
                    self.input_box.focused = false;
                    return self.handleKey(event);
                },
                else => return false,
            }
        }

        switch (event.key) {
            .tab => {
                // Tab reveals and focuses the message row.
                if (self.inputVisible()) {
                    const input = self.activeInput() orelse return false;
                    if (!input.enabled()) return false;
                    self.scroll = 0;
                    self.list_focus.notifyScrollChanged();
                    self.setInputFocused(true);
                    self.input_box.focused = true;
                    return true;
                }
                return false;
            },
            .up => return self.moveSelection(-1),
            .down => return self.moveSelection(1),
            .home => return self.selectFirst(),
            .end => return self.selectLast(),
            .page_up => return self.moveSelection(-@as(isize, @intCast(@max(self.visible_rows, 1)))),
            .page_down => return self.moveSelection(@intCast(@max(self.visible_rows, 1))),
            .left => return self.collapseOrSelectParent(),
            .right => return self.expandOrSelectChild(),
            .enter => {
                if (self.selectedResource()) |resource| {
                    try self.openResource(resource);
                    return true;
                }
                return false;
            },
            .escape => {
                const layout = self.host.layout orelse return false;
                layout.focusPart(.editor);
                return true;
            },
            .char => |ch| {
                if (ch == ' ') return self.toggleSelected();
                if (ch == 'r' or ch == 'R') {
                    // Terminal shortcut for the current provider's refresh action.
                    if (self.activeRepository()) |repo| repo.provider.refresh();
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    fn collapseOrSelectParent(self: *SCMViewPane) bool {
        const index = self.selectedRowIndex() orelse return false;
        const row = self.rows.items[index];
        if (row.collapsible and !row.collapsed) {
            self.setRowCollapsed(row) catch return false;
            return true;
        }
        if (row.depth == 0) return false;
        var parent = index;
        while (parent > 0) {
            parent -= 1;
            if (self.rows.items[parent].depth < row.depth) {
                self.selection = parent;
                self.multi_selection.clearRetainingCapacity();
                self.focus_index = parent;
                self.ensureSelectionVisible();
                self.notifySelectionChanged();
                return true;
            }
        }
        return false;
    }

    fn expandOrSelectChild(self: *SCMViewPane) bool {
        const index = self.selectedRowIndex() orelse return false;
        const row = self.rows.items[index];
        if (!row.collapsible) return false;
        if (row.collapsed) {
            self.setRowCollapsed(row) catch return false;
            return true;
        }
        if (index + 1 < self.rows.items.len and self.rows.items[index + 1].depth > row.depth) {
            self.selection = index + 1;
            self.multi_selection.clearRetainingCapacity();
            self.focus_index = index + 1;
            self.ensureSelectionVisible();
            self.notifySelectionChanged();
            return true;
        }
        return false;
    }

    /// Mouse handling for the view body. A move tracks the hovered row, a
    /// wheel scrolls the list, and a press selects the row it lands on.
    pub fn handleMouse(self: *SCMViewPane, event: *ui.MouseEvent, rect: ui.Rect) !bool {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (event.x < x or event.x >= x + width) return false;
        if (event.y < y or event.y >= y + height) return false;
        const list_top = y + self.header_rows;
        if (event.y < list_top) return false;
        const list_height = height -| self.header_rows;
        const list_width = ui.ScrollView.contentWidth(width, list_height, self.contentRowCount());
        const col = event.x - x;
        const offset = event.y - list_top;
        // The multiline commit input occupies its own region above the
        // list. Empty list space must not resolve to a resource behind it.
        const row = if (event.target == null or self.scroll + offset < self.input_rows)
            self.scroll + offset
        else
            dom_list.getRowIndexFromEventTarget(event) orelse self.contentRowCount();
        if (col < list_width and row < self.input_rows and event.kind != .wheel) {
            var local = event.*;
            local.x = col;
            local.y = row;
            self.clearHover();
            return self.handleInputMouse(&local, list_width, event);
        }
        // A wheel scroll moves the viewport without changing keyboard focus.
        self.hovered_input_action = null;

        switch (event.kind) {
            .move => {
                const hovered = if (col < list_width) self.resourceRowAt(row) else null;
                const changed = !self.list_hovered or hovered != self.hovered_row or col != self.hovered_col;
                self.list_hovered = true;
                self.hovered_row = hovered;
                self.hovered_col = col;
                return changed;
            },
            .wheel => {
                const changed = if (self.row_host) |*host|
                    host.scroll_view.handleWheel(event)
                else
                    self.scrollBy(event.delta_y, list_height);
                if (!changed) return false;
                self.list_hovered = true;
                self.hovered_row = if (col < list_width) self.resourceRowAt(self.scroll + offset) else null;
                self.hovered_col = col;
                return true;
            },
            .down, .click => {
                if (col >= list_width) return false;
                if (event.button == .middle) {
                    const row_index = self.resourceRowAt(row) orelse return false;
                    const resource = resolveResource(&self.rows.items[row_index]) orelse return false;
                    return self.openResourceInMultiDiff(resource);
                }
                if (event.button != .left) return false;
                self.setInputFocused(false);
                self.input_box.focused = false;
                const row_index = self.resourceRowAt(row) orelse {
                    const changed = self.selection != null;
                    self.selection = null;
                    self.multi_selection.clearRetainingCapacity();
                    self.focus_index = null;
                    if (changed) self.notifySelectionChanged();
                    return changed;
                };
                if (self.groupActionColumn(row_index, list_width)) |start| {
                    if (col >= start and col < start + css.inline_action_width) {
                        const row_item = self.rows.items[row_index];
                        if (self.groupAction(row_item)) |action| {
                            if (action.enabled) try action.runWithArgument(@import("../../../../platform/commands/common/commands.zig").CommandArgument.from(ISCMResourceGroup, row_item.group.?));
                        }
                        return true;
                    }
                }
                if (self.inlineActions(row_index, list_width).hit(col)) |action| {
                    if (resolveResource(&self.rows.items[row_index])) |resource| {
                        if (!action.enabled) return true;
                        // Selection can refresh the menu. Keep the invoked command
                        // independently of the menu's action arena.
                        const command = action.*;
                        self.selection = row_index;
                        self.multi_selection.clearRetainingCapacity();
                        self.focus_index = row_index;
                        self.notifySelectionChanged();
                        defer self.focusSelection();
                        try command.runWithArgument(.from(ISCMResource, resource));
                        return true;
                    }
                }
                self.selection = row_index;
                self.multi_selection.clearRetainingCapacity();
                self.focus_index = row_index;
                self.notifySelectionChanged();
                defer self.focusSelection();
                const resource_row = self.rows.items[row_index];
                if (resource_row.collapsible) {
                    try self.setRowCollapsed(resource_row);
                    return true;
                }
                if (resource_row.kind == .resource) {
                    if (resolveResource(&self.rows.items[row_index])) |resource| {
                        try self.openResource(resource);
                    }
                }
                return true;
            },
            else => return false,
        }
    }

    /// Upstream's middle-click on an open/diff resource opens the whole
    /// resource group and reveals the corresponding diff without taking
    /// focus from the SCM list. Native Git supplies the same URI pair directly.
    fn openResourceInMultiDiff(self: *SCMViewPane, resource: *ISCMResource) !bool {
        const service = self.host.editor_service orelse return false;
        if (resource.command) |command| {
            if (!isEditorCommand(command.id)) return false;
        }
        const original = if (resource.multi_diff_original_uri) |uri| try std.Uri.parse(uri) else null;
        const modified = if (resource.multi_diff_modified_uri) |uri| try std.Uri.parse(uri) else null;
        if (original == null and modified == null) return false;
        const group = resource.resource_group;
        const root = group.provider.root_path orelse return false;
        var uri = try @import("../../../../base/common/uri.zig").URI.file(self.allocator, root);
        defer uri.deinit();
        const encoded = try uri.toStringEncoded(self.allocator);
        defer self.allocator.free(encoded);
        const title = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ group.provider.label, group.label });
        defer self.allocator.free(title);
        const action = @import("../../multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").OpenScmGroupAction;
        try action.openMultiFileDiffEditor(self.allocator, service, .{
            .title = title,
            .repositoryUri = try std.Uri.parse(encoded),
            .resourceGroupId = group.id,
            .editorOptions = .{
                .preserveFocus = true,
                .viewState = .{ .revealData = .{ .resource = .{ .original = original, .modified = modified } } },
            },
        });
        return true;
    }

    fn isEditorCommand(id: []const u8) bool {
        const editor_commands = @import("../../../browser/parts/editor/editorCommands.zig");
        return std.mem.eql(u8, id, editor_commands.API_OPEN_EDITOR_COMMAND_ID) or
            std.mem.eql(u8, id, editor_commands.API_OPEN_DIFF_EDITOR_COMMAND_ID);
    }

    pub fn openResource(self: *SCMViewPane, resource: *const ISCMResource) !void {
        if (resource.command) |command| {
            if (isEditorCommand(command.id)) {
                const service = self.host.command_service orelse return error.CommandNotFound;
                return service.execute(service.context, command);
            }
        }
        try resource.open(false);
    }

    pub const open_group_changes_glyph: u21 = '▤';

    fn groupAction(self: *const SCMViewPane, row: Row) ?*const @import("../../../../platform/actions/common/menuService.zig").MenuItemAction {
        if (row.kind != .group) return null;
        const repository = self.items.get(@constCast(row.repository.?)) orelse return null;
        const entry = repository.listeners.get(@constCast(row.group.?)) orelse return null;
        return (entry.actions orelse return null).primaryAction();
    }

    fn groupActionColumn(self: *const SCMViewPane, index: usize, width: usize) ?usize {
        const row = self.rows.items[index];
        if (self.groupAction(row) == null) return null;
        if (!self.config.always_show_actions and self.hovered_row != index and !(self.list_focused and self.selection == index)) return null;
        const badge = countBadgeStart(0, width, row.count orelse 0) orelse return null;
        const start = badge -| (1 + css.inline_action_width);
        if (start <= 3 + row.depth * 2) return null;
        return start;
    }

    const InlineActions = struct {
        items: [3]*const MenuItemAction = undefined,
        count: usize = 0,
        start: usize = 0,

        fn hit(self: InlineActions, col: usize) ?*const MenuItemAction {
            if (col < self.start) return null;
            const slot = (col - self.start) / css.inline_action_width;
            return if (slot < self.count) self.items[slot] else null;
        }
    };

    fn inlineActions(self: *const SCMViewPane, index: usize, width: usize) InlineActions {
        const row = self.rows.items[index];
        var actions = InlineActions{};
        const menu = row.resource_menu orelse return actions;
        if (!self.config.always_show_actions and self.hovered_row != index and
            !(self.list_focused and self.selection == index)) return actions;
        for (menu.getActions()) |section| {
            if (!std.mem.eql(u8, section.id, "inline")) continue;
            for (section.actions) |candidate| {
                const action = MenuItemAction.from(candidate) orelse continue;
                if (action.hidden) continue;
                actions.items[actions.count] = action;
                actions.count += 1;
                if (actions.count == actions.items.len) break;
            }
            break;
        }
        const end = self.resourceLabelEnd(row, width);
        const label_start = 3 + row.depth * 2;
        const fit = @min(actions.count, (end -| (label_start + 2)) / css.inline_action_width);
        if (fit < actions.count) {
            std.mem.copyForwards(*const MenuItemAction, actions.items[0..fit], actions.items[actions.count - fit .. actions.count]);
            actions.count = fit;
        }
        actions.start = end - actions.count * css.inline_action_width;
        return actions;
    }

    pub fn pointerAt(self: *const SCMViewPane, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        const col = event.x -| rect.x.snap();
        const width = rect.w.snap();
        const list_width = ui.ScrollView.contentWidth(width, self.visible_rows, self.contentRowCount());
        const top = rect.y.snap() + self.header_rows;
        if (event.y < top or col >= list_width) return .default;
        const row = self.scroll + event.y - top;
        if (row < self.input_rows) {
            if (self.actionAt(col, row, list_width) != null) return .pointer;
            return if (self.scroll == 0 and row < self.inputLineCount() and self.inputVisible()) .text else .default;
        }
        if (self.hovered_row) |index| {
            if (index < self.rows.items.len) {
                if (self.inlineActions(index, list_width).hit(col) != null) return .pointer;
                if (self.groupActionColumn(index, list_width)) |start| if (col >= start and col < start + css.inline_action_width) return .pointer;
            }
        }
        return .default;
    }

    const InputAction = enum { commit, dropdown };

    fn actionAt(self: *const SCMViewPane, x: usize, row: usize, width: usize) ?InputAction {
        if (!self.showActionButton() or row != self.actionButtonRow()) return null;
        const right = width -| css.right_inset;
        if (x < css.gutter or x >= right) return null;
        if (self.showCommitDropdown(right - css.gutter) and x >= right - css.dropdown_width) return .dropdown;
        return .commit;
    }

    fn actionButtonRow(self: *const SCMViewPane) usize {
        return self.inputAreaHeight();
    }

    fn handleInputMouse(
        self: *SCMViewPane,
        local: *ui.MouseEvent,
        width: usize,
        event: *const ui.MouseEvent,
    ) !bool {
        const action = self.actionAt(local.x, local.y, width);
        const input_lines = self.inputLineCount();
        const over_input = self.scroll == 0 and self.inputVisible() and local.y < input_lines and
            local.x >= css.gutter and local.x < width -| css.right_inset;

        var mouse = event.*;
        switch (local.kind) {
            .move => {
                self.hovered_input_action = action;
                if (over_input) _ = self.input_box.handleMouse(&mouse);
            },
            .down, .click => {
                if (local.button != .left) return false;
                if (action) |target| {
                    switch (target) {
                        .commit => {
                            if (self.providerButton()) |button| {
                                const provider = self.activeRepository().?.provider;
                                if (button.enabled) if (provider.execute_command) |execute| try execute(provider.context, button.command);
                            } else if (self.canCommit()) {
                                _ = self.commitInput();
                            }
                        },
                        .dropdown => try self.showCommitMenu(.mouse(event)),
                    }
                } else {
                    const enabled = if (self.activeInput()) |input| input.enabled() else false;
                    self.setInputFocused(over_input and enabled);
                    self.input_box.focused = self.input_focused;
                    if (self.input_focused) _ = self.input_box.handleMouse(&mouse);
                }
            },
            else => {},
        }
        return true;
    }

    fn resourceRowAt(self: *const SCMViewPane, row: usize) ?usize {
        if (row < self.input_rows) return null;
        const index = row - self.input_rows;
        if (index >= self.rows.items.len) return null;
        return index;
    }

    fn scrollBy(self: *SCMViewPane, delta: i32, list_height: usize) bool {
        if (delta == 0 or self.contentRowCount() <= list_height) return false;
        const next = offsetClamped(self.scroll, delta, self.contentRowCount() - list_height);
        if (next == self.scroll) return false;
        self.scroll = next;
        self.list_focus.notifyScrollChanged();
        return true;
    }

    fn onRowHostScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context orelse return));
        if (top == self.scroll) return;
        self.scroll = top;
        self.list_focus.notifyScrollChanged();
        if (self.list_body.element) |element| if (element.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    pub fn clearHover(self: *SCMViewPane) void {
        self.hovered_row = null;
        self.hovered_col = null;
        self.list_hovered = false;
        self.hovered_input_action = null;
    }

    /// Drops commit-message focus without touching the text. The workbench
    /// calls this when focus leaves the side bar so stale input focus cannot
    /// capture keys when the SCM view becomes active again.
    pub fn blurInput(self: *SCMViewPane) void {
        self.setInputFocused(false);
        self.input_box.focused = false;
        self.hovered_input_action = null;
    }

    fn buttonIconFallback(name: []const u8) []const u8 {
        return if (std.mem.eql(u8, name, "check")) "✓" else if (std.mem.eql(u8, name, "sync")) "↻" else if (std.mem.eql(u8, name, "cloud-upload")) "⇧" else if (std.mem.eql(u8, name, "arrow-up")) "↑" else if (std.mem.eql(u8, name, "arrow-down")) "↓" else "";
    }

    fn appendActionLabelText(doc: *ui.Document, parent: *ui.Node, pending: *std.ArrayList(u8)) !void {
        if (pending.items.len == 0) return;
        const node = try doc.createText(pending.items);
        _ = try parent.appendChild(node);
        pending.clearRetainingCapacity();
    }

    fn appendActionButtonLabel(self: *SCMViewPane, doc: *ui.Document, parent: *ui.Node, title: []const u8) !void {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(self.allocator);

        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, title, offset, "$(")) |open| {
            const close = std.mem.indexOfScalarPos(u8, title, open + 2, ')') orelse break;
            const token = title[open + 2 .. close];
            const parsed = themables.parseIconName(token) orelse {
                try pending.appendSlice(self.allocator, title[offset .. open + 2]);
                offset = open + 2;
                continue;
            };

            const escaped = open > offset and title[open - 1] == '\\';
            if (escaped) {
                try pending.appendSlice(self.allocator, title[offset .. open - 1]);
                try pending.appendSlice(self.allocator, title[open .. close + 1]);
                offset = close + 1;
                continue;
            }

            try pending.appendSlice(self.allocator, title[offset..open]);
            if (parsed.modifier) |modifier| {
                if (std.mem.eql(u8, modifier, "spin")) {
                    try appendActionLabelText(doc, parent, &pending);
                    const spinner = try doc.createElement(.spinner);
                    _ = try parent.appendChild(spinner);
                    try spinner.setSpinnerVariant(.circle);
                    try spinner.setAnimate(true);
                    offset = close + 1;
                    continue;
                }
            }

            const glyph = self.iconText(icon_presentation.icon(parsed.name, buttonIconFallback(parsed.name)));
            try pending.appendSlice(self.allocator, glyph);
            offset = close + 1;
        }
        try pending.appendSlice(self.allocator, title[offset..]);
        try appendActionLabelText(doc, parent, &pending);
    }

    fn updateActionButtonLabel(self: *SCMViewPane, label: *ui.Node, title: []const u8) !void {
        if (self.action_button_label_title) |current| {
            if (std.mem.eql(u8, current, title)) return;
        }
        const snapshot = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(snapshot);
        label.clearChildren();
        try self.appendActionButtonLabel(label.ownerDocument(), label, title);
        if (self.action_button_label_title) |old| self.allocator.free(old);
        self.action_button_label_title = snapshot;
    }

    fn iconText(self: *const SCMViewPane, value: icon_presentation.Icon) []const u8 {
        return if (self.theme) |palette| palette.icon(value) else value.fallback;
    }

    pub fn setThemeColors(self: *SCMViewPane, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        if (self.action_button_label_title) |title| self.allocator.free(title);
        self.action_button_label_title = null;
    }

    // ------------------------------------------------------------------
    // Rendering
    // ------------------------------------------------------------------

    const Colors = struct {
        background: ui.Color,
        foreground: ui.Color,
        dim: ui.Color,
        hover: ui.Color,
        active_selection: ui.Color,
        inactive_selection: ui.Color,
        selection_foreground: ui.Color,
        badge_background: ui.Color,
        badge_foreground: ui.Color,
        input_background: ui.Color,
        input_foreground: ui.Color,
        input_placeholder: ui.Color,
        input_border: ui.Color,
        focus_border: ui.Color,
        icon_foreground: ui.Color,
        toolbar_hover: ui.Color,
        button_background: ui.Color,
        button_foreground: ui.Color,
        button_hover: ui.Color,
        button_secondary: ui.Color,
        button_separator: ui.Color,
        disabled_foreground: ui.Color,
    };

    fn colors(self: *const SCMViewPane) Colors {
        var result = Colors{
            .background = .{ .r = 30, .g = 30, .b = 33 },
            .foreground = .{ .r = 190, .g = 190, .b = 190 },
            .dim = .{ .r = 150, .g = 150, .b = 150 },
            .hover = .{ .r = 42, .g = 45, .b = 46 },
            .active_selection = .{ .r = 4, .g = 57, .b = 94 },
            .inactive_selection = .{ .r = 55, .g = 55, .b = 61 },
            .selection_foreground = .{ .r = 255, .g = 255, .b = 255 },
            .badge_background = .{ .r = 77, .g = 77, .b = 77 },
            .badge_foreground = .{ .r = 255, .g = 255, .b = 255 },
            .input_background = .{ .r = 60, .g = 60, .b = 60 },
            .input_foreground = .{ .r = 204, .g = 204, .b = 204 },
            .input_placeholder = .{ .r = 150, .g = 150, .b = 150 },
            .input_border = .{ .r = 70, .g = 70, .b = 70 },
            .focus_border = .{ .r = 0, .g = 122, .b = 204 },
            .icon_foreground = .{ .r = 197, .g = 197, .b = 197 },
            .toolbar_hover = .{ .r = 90, .g = 93, .b = 94 },
            .button_background = .{ .r = 14, .g = 99, .b = 156 },
            .button_foreground = .{ .r = 255, .g = 255, .b = 255 },
            .button_hover = .{ .r = 17, .g = 119, .b = 187 },
            .button_secondary = .{ .r = 42, .g = 45, .b = 46 },
            .button_separator = .{ .r = 150, .g = 150, .b = 150 },
            .disabled_foreground = .{ .r = 120, .g = 120, .b = 120 },
        };
        if (self.theme) |palette| {
            result.background = palette.colorOr("sideBar.background", result.background);
            result.foreground = palette.colorOr("sideBar.foreground", result.foreground);
            result.dim = palette.colorOr("descriptionForeground", result.dim);
            result.hover = palette.colorOr("list.hoverBackground", result.hover);
            result.active_selection = palette.colorOr("list.activeSelectionBackground", result.active_selection);
            result.inactive_selection = palette.colorOr("list.inactiveSelectionBackground", result.inactive_selection);
            result.selection_foreground = palette.colorOr("list.activeSelectionForeground", result.selection_foreground);
            result.badge_background = palette.colorOr("badge.background", result.badge_background);
            result.badge_foreground = palette.colorOr("badge.foreground", result.badge_foreground);
            result.input_background = palette.colorOr("input.background", result.input_background);
            result.input_foreground = palette.colorOr("input.foreground", result.input_foreground);
            result.input_placeholder = palette.colorOr("input.placeholderForeground", result.input_placeholder);
            result.input_border = palette.colorOr("input.border", result.input_border);
            result.focus_border = palette.colorOr("focusBorder", result.focus_border);
            result.icon_foreground = palette.colorOr("icon.foreground", result.icon_foreground);
            result.toolbar_hover = palette.colorOr("toolbar.hoverBackground", result.toolbar_hover);
            result.button_background = palette.colorOr("button.background", result.button_background);
            result.button_foreground = palette.colorOr("button.foreground", result.button_foreground);
            result.button_separator = palette.colorOr("button.separator", result.button_separator);
            result.button_hover = palette.colorOr("button.hoverBackground", result.button_hover);
            result.button_secondary = palette.colorOr("button.secondaryBackground", result.button_secondary);
            result.disabled_foreground = palette.colorOr("disabledForeground", result.disabled_foreground);
        }
        return result;
    }

    /// Terminal view options. The side bar part owns the title area, so the
    /// workbench renders the content without the view's own section header.
    pub const RenderOptions = struct {
        show_header: bool = true,
    };

    pub fn render(self: *SCMViewPane, rect: ui.Rect, focused: bool, options: RenderOptions) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;

        self.ensureInputConfigured();
        self.input_box_width = width -| (css.gutter + css.right_inset) -| 2;
        self.syncInput();
        const palette = self.colors();

        self.header_rows = if (options.show_header) 2 else 0;
        if (options.show_header) {
            try self.renderHeaderDom(x, y, width, height, focused, palette);
        } else if (self.header_body.element) |element| {
            try element.setStyle(.{ .display = .none });
        }

        self.input_rows = self.inputRowCount();
        const list_top = y + self.header_rows;
        const list_height = height -| self.header_rows;
        var total_rows = self.contentRowCount();
        var list_width = ui.ScrollView.contentWidth(width, list_height, total_rows);
        const list_box_width = list_width -| (css.gutter + css.right_inset) -| 2;
        if (list_box_width != self.input_box_width) {
            self.input_box_width = list_box_width;
            self.input_rows = self.inputRowCount();
            total_rows = self.contentRowCount();
            list_width = ui.ScrollView.contentWidth(width, list_height, total_rows);
        }
        const resized = self.visible_rows != list_height;
        self.visible_rows = list_height;
        self.list_focused = focused and !self.input_focused;
        self.clampScroll();
        if (resized) {
            self.ensureSelectionVisible();
            self.list_focus.notifyScrollChanged();
        }

        const visible_input_rows = @min(list_height, self.input_rows -| self.scroll);
        if (visible_input_rows > 0) {
            try self.renderInput(x, list_top, list_width, self.scroll, visible_input_rows, palette, focused);
        } else if (self.input_area) |area| {
            try area.setStyle(.{ .display = .none });
        }
        try self.renderDomRows(
            x,
            list_top,
            width,
            list_height,
            visible_input_rows,
            focused,
            total_rows,
        );
    }

    const ActiveGuide = struct { depth: usize, first: usize, end: usize };

    fn activeGuide(self: *const SCMViewPane) ?ActiveGuide {
        var parent = self.selectedRowIndex() orelse return null;
        const rows = self.rows.items;
        if (parent + 1 >= rows.len or rows[parent + 1].depth <= rows[parent].depth) {
            const depth = rows[parent].depth;
            if (depth == 0) return null;
            while (parent > 0 and rows[parent].depth >= depth) parent -= 1;
        }
        const depth = rows[parent].depth;
        var end = parent + 1;
        while (end < rows.len and rows[end].depth > depth) : (end += 1) {}
        return .{ .depth = depth, .first = parent + 1, .end = end };
    }

    /// The section header keeps its two DOM rows across layouts. The divider
    /// text is updated in place when the width changes.
    fn renderHeaderDom(
        self: *SCMViewPane,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        palette: Colors,
    ) !void {
        const rows = @min(height, 2);
        if (rows == 0) return;
        const root = try self.header_body.layout(x, y, width, rows, palette.background);
        const doc = root.ownerDocument();
        var title = root.firstChild();
        if (title == null) {
            const span = try doc.createElement(.span);
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = 0 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
            });
            const text = try doc.createText("SOURCE CONTROL");
            _ = try span.appendChild(text);
            _ = try root.appendChild(span);
            title = span;
        }
        const title_text = title.?.firstChild() orelse return error.MissingHeaderTitle;
        try title_text.setStyle(.{ .color = palette.foreground, .bold = focused });

        const divider = title.?.nextSibling();
        if (rows > 1 and width > 0) {
            const divider_node = divider orelse blk: {
                const span = try doc.createElement(.span);
                try span.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 1 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                });
                const text = try doc.createText("");
                try text.setStyle(.{ .color = palette.dim });
                _ = try span.appendChild(text);
                _ = try root.appendChild(span);
                break :blk span;
            };
            try divider_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 1 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
            });
            const divider_text = divider_node.firstChild() orelse return error.MissingHeaderDivider;
            var buffer: std.ArrayList(u8) = .empty;
            defer buffer.deinit(self.allocator);
            var index: usize = 0;
            while (index < width) : (index += 1) try buffer.appendSlice(self.allocator, "─");
            try divider_text.setTextContent(buffer.items);
            try divider_text.setStyle(.{ .color = palette.dim });
        } else if (divider) |node| {
            try node.setStyle(.{ .display = .none });
        }
    }

    pub fn mountInput(self: *SCMViewPane, parent: *ui.Node) !void {
        try self.header_body.mount(parent);
        try self.list_body.mount(parent);
        if (self.input_area) |area| {
            if (area.parent != parent) _ = try parent.appendChild(area);
            return;
        }
        const doc = parent.ownerDocument();
        _ = try doc.registerSheet(css.sheet);
        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.setTestId("sidepanel.scm.input");
        const editor = try doc.createElement(.div);
        try editor.addClass(css.Class.scm_editor);
        _ = try root.appendChild(editor);
        const holder = try doc.createElement(.div);
        _ = try editor.appendChild(holder);
        _ = try parent.appendChild(root);
        self.input_area = root.retain();
        self.input_editor = editor;
        self.input_holder = holder;
    }

    /// The input and Git action button use the same horizontal inset. The
    /// input area is retained across layouts; its position is relative to the
    /// mounted parent so a pane at a nonzero viewport origin still lines up.
    fn renderInput(
        self: *SCMViewPane,
        x: usize,
        list_top: usize,
        width: usize,
        first_row: usize,
        rows: usize,
        palette: Colors,
        focused: bool,
    ) !void {
        const control_width = width -| (css.gutter + css.right_inset);
        if (control_width == 0) return;
        self.input_box_width = control_width -| 2;
        const root = self.input_area orelse return;
        const doc = root.ownerDocument();
        const window = doc.defaultView();
        if (window) |value| try value.ensureLayout();
        const origin = if (root.parent) |parent| parent.boundingRect() else ui.Rect{};
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x -| origin.x.snap()) },
            .top = .{ .cells = @floatFromInt(list_top -| origin.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(rows) },
            .overflow = .hidden,
            .background = palette.background,
        });
        const cell_borders = if (window) |value| value.cellBorders() else false;

        if (first_row == 0 and self.inputVisible()) {
            const input_lines = @max(self.inputLineCount(), 1);
            const editor = self.input_editor.?;
            try editor.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = css.gutter },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(control_width) },
                .height = .{ .cells = @floatFromInt(input_lines) },
                .overflow = .hidden,
                .background = palette.input_background,
                .border = if (cell_borders) ui.EdgeDecl.all(1) else null,
                .border_color = if (self.input_focused) palette.focus_border else palette.input_border,
            });
            self.input_box.color = palette.input_foreground;
            self.input_box.placeholder_color = palette.input_placeholder;
            self.input_box.selection_background = palette.active_selection;
            self.input_box.selection_foreground = palette.selection_foreground;
            const holder = self.input_holder.?;
            try holder.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(control_width -| 2) },
                .height = .{ .cells = @floatFromInt(input_lines) },
            });
            if (self.input_box.currentNode() == null) {
                const node = try self.input_box.build(doc, control_width -| 2);
                _ = try holder.appendChild(node);
                if (focused and self.input_focused) _ = node.focus();
            } else try self.input_box.render(control_width -| 2);
        } else try self.input_editor.?.setStyle(.{ .display = .none });

        const button_row = self.actionButtonRow();
        if (self.showActionButton() and button_row >= first_row and button_row - first_row < rows) {
            const descriptor = self.providerButton();
            const enabled = if (descriptor) |button| button.enabled else self.canCommit();
            const background = if (enabled) palette.button_background else palette.button_secondary;
            const title = if (descriptor) |button| button.command.title else "$(check) Commit";
            const nodes = try self.ensureActionButton(root);
            try nodes.split.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = css.gutter },
                .top = .{ .cells = @floatFromInt(button_row - first_row) },
                .width = .{ .cells = @floatFromInt(control_width) },
                .background = background,
                .color = if (enabled) palette.button_foreground else palette.disabled_foreground,
                .border = if (cell_borders) ui.EdgeDecl.all(1) else null,
                .border_color = background,
            });
            try self.updateActionButtonLabel(nodes.primary_label, title);
            try nodes.primary.setStyle(.{
                .pointer = if (enabled) .pointer else .default,
                .background = if (enabled and self.hovered_input_action == .commit) palette.button_hover else null,
            });

            if (self.showCommitDropdown(control_width)) {
                try nodes.dropdown.setStyle(.{
                    .pointer = .pointer,
                    .background = if (self.hovered_input_action == .dropdown) palette.button_hover else null,
                });
                try nodes.divider.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .color = palette.button_separator });
                try nodes.dropdown_icon.setTextContent(self.iconText(icon_presentation.codicon(codicons.Codicon.chevronDown, "⌄")));
            } else try nodes.dropdown.setStyle(.{ .display = .none });
        } else if (self.action_button) |button| {
            try button.setStyle(.{ .display = .none });
        }
        if (window) |value| try value.ensureLayout();
    }

    const ActionButtonNodes = struct {
        split: *ui.Node,
        primary: *ui.Node,
        primary_label: *ui.Node,
        dropdown: *ui.Node,
        divider: *ui.Node,
        dropdown_icon: *ui.Node,
    };

    fn ensureActionButton(self: *SCMViewPane, root: *ui.Node) !ActionButtonNodes {
        if (self.action_button) |split| {
            return .{
                .split = split,
                .primary = self.action_button_primary.?,
                .primary_label = self.action_button_primary_label.?,
                .dropdown = self.action_button_dropdown.?,
                .divider = self.action_button_divider.?,
                .dropdown_icon = self.action_button_dropdown_icon.?,
            };
        }
        const doc = root.ownerDocument();
        const split = try doc.createElement(.div);
        try split.addClass(css.Class.button_container);
        const primary = try doc.createElement(.span);
        try primary.addClass(css.Class.primary_button);
        const primary_label = try doc.createElement(.span);
        try primary_label.setStyle(.{
            .display = .block,
            .white_space = .pre,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
        });
        _ = try primary.appendChild(primary_label);
        const dropdown = try doc.createElement(.span);
        try dropdown.addClass(css.Class.dropdown_button);
        const divider = try doc.createElement(.span);
        _ = try divider.appendText("│");
        const dropdown_icon = try doc.createText("");
        _ = try dropdown.appendChild(divider);
        _ = try dropdown.appendChild(dropdown_icon);
        _ = try split.appendChild(primary);
        _ = try split.appendChild(dropdown);
        _ = try root.appendChild(split);
        self.action_button = split;
        self.action_button_primary = primary;
        self.action_button_primary_label = primary_label;
        self.action_button_dropdown = dropdown;
        self.action_button_divider = divider;
        self.action_button_dropdown_icon = dropdown_icon;
        return .{
            .split = split,
            .primary = primary,
            .primary_label = primary_label,
            .dropdown = dropdown,
            .divider = divider,
            .dropdown_icon = dropdown_icon,
        };
    }

    fn renderDomRows(
        self: *SCMViewPane,
        x: usize,
        list_top: usize,
        width: usize,
        list_height: usize,
        visible_input_rows: usize,
        focused: bool,
        total_rows: usize,
    ) !void {
        if (list_height == 0 or width == 0) {
            if (self.list_body.element) |element| try element.setStyle(.{ .display = .none });
            return;
        }
        const palette = self.colors();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        const root = try self.list_body.layout(x, list_top, width, list_height, palette.background);
        const doc = root.ownerDocument();
        if (self.row_host) |*host| {
            if (host.doc != doc or host.parent != root) {
                host.destroy();
                host.deinit();
                self.row_host = null;
            }
        }
        if (self.row_host == null) {
            self.row_host = try ui.RowHost.init(self.allocator, doc, root, scmDomRenderer(self), .{
                .left = 0,
                .top = 0,
                .width = width,
                .height = list_height,
                .content_height = @floatFromInt(total_rows),
                .initial_scroll = @min(self.scroll, total_rows),
                .scrollbar = true,
                .round_thumb = true,
                .background = palette.background,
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
        host.options.height = list_height;
        host.options.background = palette.background;
        host.options.track_color = scrollbar.track;
        host.options.thumb_color = scrollbar.thumb;
        host.options.thumb_hover_color = scrollbar.hover;
        host.options.thumb_active_color = scrollbar.active;
        host.options.handle_mouse_wheel = true;
        host.options.wheel_scroll_scale = 1;
        host.options.initial_scroll = @min(self.scroll, total_rows);

        var placements: std.ArrayList(ui.RowPlacement) = .empty;
        defer placements.deinit(self.allocator);
        var screen_row = visible_input_rows;
        while (screen_row < list_height) : (screen_row += 1) {
            const content_row = self.scroll + screen_row;
            const row_index = self.resourceRowAt(content_row) orelse break;
            try placements.append(self.allocator, .{
                .index = row_index,
                .element = @ptrCast(&self.rows.items[row_index]),
                .top = @floatFromInt(content_row),
                .height = 1,
            });
        }
        try host.render(@floatFromInt(total_rows), self.scroll, placements.items, .{
            .selected = self.selection,
            .focused = focused and self.list_focused,
            .hovered = self.hovered_row,
            .list_hovered = self.list_hovered,
            .render_indent_guides = self.config.indent_guides == .always or (self.config.indent_guides == .on_hover and self.list_hovered),
        });
        for (host.rows.items) |row| try dom_list.setRowIndex(row.node, row.index + self.input_rows);
    }

    fn appendTextAt(
        doc: *ui.Document,
        parent: *ui.Node,
        text: []const u8,
        left: usize,
        width: usize,
        color: ui.Color,
        bold: bool,
        strike: bool,
        background: ?ui.Color,
    ) !void {
        if (width == 0 or text.len == 0) return;
        const node = try doc.createElement(.div);
        var style_value: ui.Style = .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .color = color,
            .white_space = .pre,
            .overflow = .hidden,
        };
        if (bold) style_value.bold = true;
        if (strike) style_value.strikethrough = true;
        if (background) |bg| style_value.background = bg;
        try node.setStyle(style_value);
        _ = try node.appendText(text);
        _ = try parent.appendChild(node);
    }

    fn appendGlyphAt(
        doc: *ui.Document,
        parent: *ui.Node,
        glyph: u21,
        left: usize,
        color: ui.Color,
        background: ?ui.Color,
    ) !void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(glyph, &buffer) catch return;
        try appendTextAt(doc, parent, buffer[0..len], left, 1, color, false, false, background);
    }

    fn appendCountBadgeDom(
        doc: *ui.Document,
        parent: *ui.Node,
        width: usize,
        count: usize,
        palette: Colors,
    ) !void {
        var buffer: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{count}) catch return;
        const badge_width = text.len + 2;
        if (width < badge_width + 2) return;
        const start = width - 2 - badge_width;
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(start) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(badge_width) },
            .height = .{ .cells = 1 },
            .background = palette.badge_background,
            .color = palette.badge_foreground,
            .text_align = .center,
            .white_space = .pre,
        });
        _ = try node.appendText(text);
        _ = try parent.appendChild(node);
    }

    const ScmDomTemplate = struct {
        row: *ui.Node,
        surface: *ui.Node,
        guides: *ui.Node,
        active_guide: *ui.Node,
        twistie: *ui.Node,
        icon: *ui.Node,
        label: *ui.Node,
        description: *ui.Node,
        badge: *ui.Node,
        actions: [3]*ui.Node,
    };

    fn scmRowSurfaceStyle(background: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = background,
        };
    }

    fn scmRowTextStyle(left: usize, width: usize, color: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = color,
        };
    }

    /// A fixed-width label line: the shared text ellipsis trims the tail.
    fn scmRowClippedTextStyle(left: usize, width: usize, color: ui.Color) ui.Style {
        var value = scmRowTextStyle(left, width, color);
        value.text_overflow = .ellipsis;
        return value;
    }

    fn scmRowBadgeStyle(left: usize, width: usize, background: ui.Color, foreground: ui.Color) ui.Style {
        return .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .text_align = .center,
            .white_space = .pre,
            .background = background,
            .color = foreground,
        };
    }

    fn scmHiddenStyle() ui.Style {
        return .{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 0 }, .height = .{ .cells = 0 }, .display = .none };
    }

    fn scmDomRenderer(view: *SCMViewPane) list_mod.DomRenderer {
        return .{
            .context = view,
            .template_id = 0,
            .render_template = renderScmTemplate,
            .render_element = renderScmElement,
            .dispose_template = disposeScmTemplate,
        };
    }

    fn disposeScmTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *ScmDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.row.ownerDocument().allocator.destroy(template);
    }

    fn renderScmTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(ScmDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try doc.createElement(.div);
        try surface.setStyle(scmRowSurfaceStyle(.{ .r = 0, .g = 0, .b = 0 }));
        _ = try container.appendChild(surface);
        const guides = try doc.createElement(.div);
        try guides.setStyle(scmHiddenStyle());
        _ = try surface.appendChild(guides);
        const active_guide = try doc.createElement(.div);
        try active_guide.setStyle(scmHiddenStyle());
        _ = try surface.appendChild(active_guide);
        const twistie = try doc.createElement(.div);
        _ = try surface.appendChild(twistie);
        const icon = try doc.createElement(.div);
        _ = try surface.appendChild(icon);
        const label = try doc.createElement(.div);
        _ = try surface.appendChild(label);
        const description = try doc.createElement(.div);
        _ = try surface.appendChild(description);
        const badge = try doc.createElement(.div);
        _ = try surface.appendChild(badge);
        var actions: [3]*ui.Node = undefined;
        for (&actions) |*action| {
            const node = try doc.createElement(.div);
            _ = try surface.appendChild(node);
            action.* = node;
        }
        template.* = .{
            .row = container,
            .surface = surface,
            .guides = guides,
            .active_guide = active_guide,
            .twistie = twistie,
            .icon = icon,
            .label = label,
            .description = description,
            .badge = badge,
            .actions = actions,
        };
        return @ptrCast(template);
    }

    fn renderScmElement(
        context: *anyopaque,
        _: list_mod.Element,
        index: usize,
        template_ptr: *anyopaque,
        details: list_mod.DomRowDetails,
    ) anyerror!void {
        const self: *SCMViewPane = @ptrCast(@alignCast(context));
        const template: *ScmDomTemplate = @ptrCast(@alignCast(template_ptr));
        if (index >= self.rows.items.len) {
            try template.row.setTestId(null);
            return;
        }
        const row = self.rows.items[index];
        try template.row.setTestId(scmRowTestId(row));
        const palette = self.colors();
        const selected = details.selected;
        const background = if (selected)
            (if (details.focused) palette.active_selection else palette.inactive_selection)
        else if (details.hovered)
            palette.hover
        else
            palette.background;
        const active_foreground = if (selected and details.focused) palette.selection_foreground else palette.foreground;
        const base_fg = if (row.faded) mix(background, active_foreground, 0.7) else active_foreground;
        const dim_fg = if (selected)
            active_foreground
        else if (row.faded)
            mix(background, palette.dim, 0.7)
        else
            palette.dim;
        const width_f = template.row.style().width.?.cells;
        const width: usize = @intFromFloat(@max(0, width_f));
        try template.surface.setStyle(scmRowSurfaceStyle(background));

        template.guides.setTextContent("") catch {};
        template.active_guide.setTextContent("") catch {};
        var guide_text: std.ArrayList(u8) = .empty;
        defer guide_text.deinit(self.allocator);
        var guide_cells: usize = 0;
        var has_inactive_guide = false;
        var active_depth: ?usize = null;
        if (self.config.indent_guides != .none) {
            const active_guide = self.activeGuide();
            const show_inactive = self.config.indent_guides == .always or (self.config.indent_guides == .on_hover and details.list_hovered);
            for (0..row.depth) |depth| {
                const col = 1 + depth * 2;
                if (col >= width) break;
                const active = if (active_guide) |g| g.depth == depth and index >= g.first and index < g.end else false;
                if (!active and !show_inactive) continue;
                // Guides occupy one cell every two columns, aligned with the
                // twisties of the rows they descend from.
                while (guide_cells < depth * 2) : (guide_cells += 1) try guide_text.append(self.allocator, ' ');
                if (active) {
                    active_depth = depth;
                    try guide_text.append(self.allocator, ' ');
                } else {
                    try guide_text.appendSlice(self.allocator, "│");
                    has_inactive_guide = true;
                }
                guide_cells += 1;
            }
        }
        const scm_doc = template.guides.ownerDocument();
        if (scm_doc.viewport.mode == .gui) {
            template.guides.clearChildren();
            template.active_guide.clearChildren();
            if (has_inactive_guide) {
                const fallback = ui.Color{ .r = 57, .g = 57, .b = 57 };
                const color = if (self.theme) |theme| theme.colorOr("tree.inactiveIndentGuidesStroke", fallback) else fallback;
                const cell_w: f32 = @max(1.0, @as(f32, @floatCast(scm_doc.viewport.cell_width.toFloat())));
                try template.guides.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 1 },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(guide_cells) },
                    .height = .{ .percent = 100 },
                    .pointer_events = .none,
                });
                const active_guide = self.activeGuide();
                for (0..row.depth) |depth| {
                    const col = 1 + depth * 2;
                    if (col >= width) break;
                    const active = if (active_guide) |g| g.depth == depth and index >= g.first and index < g.end else false;
                    if (active) continue;
                    const guide = try scm_doc.createElement(.div);
                    try guide.setStyle(.{
                        .position = .absolute,
                        .left = .{ .px = @as(f32, @floatFromInt(depth * 2)) * cell_w + cell_w * 0.5 },
                        .top = .{ .px = 0 },
                        .width = .{ .px = 1 },
                        .height = .{ .percent = 100 },
                        .border = .{ .left = 1 },
                        .border_style = .single,
                        .border_color = color,
                        .pointer_events = .none,
                    });
                    _ = try template.guides.appendChild(guide);
                }
            } else {
                try template.guides.setStyle(scmHiddenStyle());
            }
            if (active_depth) |depth| {
                const fallback = ui.Color{ .r = 88, .g = 88, .b = 88 };
                const color = if (self.theme) |theme| theme.colorOr("tree.indentGuidesStroke", fallback) else fallback;
                const cell_w: f32 = @max(1.0, @as(f32, @floatCast(scm_doc.viewport.cell_width.toFloat())));
                try template.active_guide.setStyle(.{
                    .position = .absolute,
                    .left = .{ .px = @as(f32, @floatFromInt(1 + depth * 2)) * cell_w + cell_w * 0.5 },
                    .top = .{ .px = 0 },
                    .width = .{ .px = 1 },
                    .height = .{ .percent = 100 },
                    .border = .{ .left = 1 },
                    .border_style = .single,
                    .border_color = color,
                    .pointer_events = .none,
                });
            } else {
                try template.active_guide.setStyle(scmHiddenStyle());
            }
        } else {
            if (has_inactive_guide) {
                const fallback = ui.Color{ .r = 57, .g = 57, .b = 57 };
                const color = if (self.theme) |theme| theme.colorOr("tree.inactiveIndentGuidesStroke", fallback) else fallback;
                try template.guides.setTextContent(guide_text.items);
                try template.guides.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 1 },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(guide_cells) },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .color = color,
                });
            } else {
                try template.guides.setStyle(scmHiddenStyle());
            }
            if (active_depth) |depth| {
                const fallback = ui.Color{ .r = 88, .g = 88, .b = 88 };
                const color = if (self.theme) |theme| theme.colorOr("tree.indentGuidesStroke", fallback) else fallback;
                try template.active_guide.setTextContent("│");
                try template.active_guide.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(1 + depth * 2) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = 1 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .color = color,
                });
            } else {
                try template.active_guide.setStyle(scmHiddenStyle());
            }
        }

        const label_col = 3 + row.depth * 2;
        try template.twistie.setStyle(scmHiddenStyle());
        try template.icon.setStyle(scmHiddenStyle());
        try template.label.setStyle(scmHiddenStyle());
        try template.description.setStyle(scmHiddenStyle());
        try template.badge.setStyle(scmHiddenStyle());
        for (&template.actions) |action| try action.setStyle(scmHiddenStyle());

        const show_twistie = row.kind == .repository or row.kind == .group or row.kind == .folder;
        if (show_twistie) {
            const twistie = icon_presentation.disclosureIcon(!row.collapsed);
            try template.twistie.setTextContent(self.iconText(twistie));
            try template.twistie.setStyle(scmRowTextStyle(1 + row.depth * 2, 1, palette.dim));
        }

        switch (row.kind) {
            .welcome => {
                try template.label.setTextContent(row.label);
                try template.label.setStyle(scmRowClippedTextStyle(1, width -| 2, palette.dim));
            },
            .repository => {
                const badge = if (self.showProviderCount(row.count orelse 0)) row.count else null;
                const badge_start = if (badge) |count| countBadgeStart(0, width, count) else null;
                const right = if (badge_start) |start| start -| 1 else width -| 2;
                if (label_col < right) {
                    try template.label.setTextContent(row.label);
                    try template.label.setStyle(scmRowClippedTextStyle(label_col, right - label_col, base_fg));
                }
                if (badge) |count| try self.setScmBadge(template, width, count, palette);
            },
            .group => {
                const count = row.count orelse 0;
                const badge_start = countBadgeStart(0, width, count) orelse (width -| 2);
                const action = self.groupActionColumn(index, width);
                const right = if (action) |start| start else badge_start -| 1;
                if (label_col < right) {
                    try template.label.setTextContent(row.label);
                    try template.label.setStyle(scmRowClippedTextStyle(label_col, right - label_col, base_fg));
                }
                if (action) |start| {
                    const hovered = self.hovered_row == index and if (self.hovered_col) |col| col >= start and col < start + css.inline_action_width else false;
                    try template.actions[0].setTextContent(self.iconText(icon_presentation.codicon(codicons.Codicon.gitCompare, "▤")));
                    const enabled = self.groupAction(row).?.enabled;
                    try template.actions[0].setStyle(scmRowTextStyle(start + css.inline_action_width / 2, 1, if (enabled) palette.icon_foreground else palette.disabled_foreground));
                    if (hovered and enabled) try template.actions[0].setStyle(.{
                        .position = .absolute,
                        .left = .{ .cells = @floatFromInt(start + css.inline_action_width / 2) },
                        .top = .{ .cells = 0 },
                        .width = .{ .cells = 1 },
                        .height = .{ .cells = 1 },
                        .background = palette.toolbar_hover,
                        .color = palette.icon_foreground,
                    });
                }
                try self.setScmBadge(template, width, count, palette);
            },
            .folder => {
                const right = width -| 2;
                if (label_col < right) {
                    const name_col = try self.renderFileIcon(template, row, label_col);
                    try template.label.setTextContent(row.label);
                    try template.label.setStyle(scmRowClippedTextStyle(name_col, right -| name_col, base_fg));
                }
            },
            .resource => try self.renderScmResourceTemplate(template, index, width, background, dim_fg, palette, base_fg, selected and details.focused),
        }
    }

    fn scmRowTestId(row: Row) ?[]const u8 {
        if (row.kind == .repository or row.kind == .welcome) return null;
        const group = row.group orelse return null;
        if (std.mem.eql(u8, group.id, "index")) return "sidepanel.scm.staged";
        if (std.mem.eql(u8, group.id, "working") or std.mem.eql(u8, group.id, "workingTree")) return "sidepanel.scm.changes";
        if (std.mem.eql(u8, group.id, "merge")) return "sidepanel.scm.merge";
        if (std.mem.eql(u8, group.id, "untracked")) return "sidepanel.scm.untracked";
        return null;
    }

    fn renderFileIcon(self: *SCMViewPane, template: *ScmDomTemplate, row: Row, col: usize) !usize {
        const icon = (if (row.kind == .folder)
            self.file_icons.forFolder(std.fs.path.basename(row.label), !row.collapsed)
        else
            self.file_icons.forFile(row.label, null)) orelse return col;
        var buffer: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(icon.glyph, &buffer);
        try template.icon.setTextContent(buffer[0..len]);
        try template.icon.setStyle(scmRowTextStyle(col, 1, icon.color));
        return col + 2;
    }

    fn setScmBadge(self: *SCMViewPane, template: *ScmDomTemplate, width: usize, count: usize, palette: Colors) !void {
        _ = self;
        var buffer: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{count}) catch return;
        const badge_width = text.len + 2;
        if (width < badge_width + 2) return;
        const start = width - 2 - badge_width;
        try template.badge.setTextContent(text);
        try template.badge.setStyle(scmRowBadgeStyle(start, badge_width, palette.badge_background, palette.badge_foreground));
    }

    fn renderScmResourceTemplate(
        self: *SCMViewPane,
        template: *ScmDomTemplate,
        index: usize,
        width: usize,
        background: ui.Color,
        dim_fg: ui.Color,
        palette: Colors,
        base_fg: ui.Color,
        active_selection: bool,
    ) !void {
        const row = self.rows.items[index];
        const icon_col = 1 + row.depth * 2;
        const badge_col: ?usize = if (self.resourceBadgeColumn(row, width)) |col| col else null;
        const actions = self.inlineActions(index, width);
        const right = if (actions.count != 0) actions.start else self.resourceLabelEnd(row, width);
        if (icon_col >= right) return;
        const label_col = try self.renderFileIcon(template, row, icon_col);
        if (label_col >= right) return;

        var name_color = base_fg;
        if (self.config.decoration_colors and !active_selection) {
            if (row.color) |id| {
                const color = self.decorationColor(id);
                name_color = if (row.faded) mix(background, color, 0.7) else color;
            }
        }
        const name_width = right - label_col;
        const label_width = ui.text.width(row.label);
        try template.label.setTextContent(row.label);
        var label_style = scmRowClippedTextStyle(label_col, name_width, name_color);
        if (row.strike_through) label_style.strikethrough = true;
        try template.label.setStyle(label_style);
        if (label_width <= name_width) {
            if (row.description) |description| {
                const description_col = label_col + label_width + 1;
                if (description_col < right) {
                    try template.description.setTextContent(description);
                    var detail_style = scmRowClippedTextStyle(description_col, right - description_col, dim_fg);
                    if (row.strike_through) detail_style.strikethrough = true;
                    try template.description.setStyle(detail_style);
                }
            }
        }

        for (actions.items[0..actions.count], 0..) |action, slot| {
            const start = actions.start + slot * css.inline_action_width;
            const hovered = self.hovered_row == index and if (self.hovered_col) |col|
                col >= start and col < start + css.inline_action_width
            else
                false;
            var buffer: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(resourceActionGlyph(action), &buffer) catch 0;
            if (len > 0) try template.actions[slot].setTextContent(buffer[0..len]);
            var style_value = scmRowTextStyle(start + css.inline_action_width / 2, 1, if (action.enabled) palette.icon_foreground else palette.disabled_foreground);
            if (hovered) style_value.background = palette.toolbar_hover;
            try template.actions[slot].setStyle(style_value);
        }

        if (badge_col) |column| {
            var color = if (row.color) |id| self.decorationColor(id) else ui.Color{ .r = 226, .g = 192, .b = 141 };
            if (active_selection) {
                color = palette.selection_foreground;
            } else {
                color = mix(background, color, 0.75);
            }
            if (row.faded) color = mix(background, color, 0.7);
            if (row.letter) |letter| {
                var letter_buf: [4]u8 = undefined;
                const letter_len = std.unicode.utf8Encode(@intCast(letter[0]), &letter_buf) catch 0;
                if (letter_len > 0) {
                    try template.badge.setTextContent(letter_buf[0..letter_len]);
                    try template.badge.setStyle(scmRowTextStyle(column, 1, color));
                }
            }
        }
    }

    fn resourceBadgeColumn(self: *const SCMViewPane, row: Row, width: usize) ?usize {
        return if (self.config.decoration_badges and row.letter != null and width >= 5) width - 3 else null;
    }

    fn resourceLabelEnd(self: *const SCMViewPane, row: Row, width: usize) usize {
        return if (self.resourceBadgeColumn(row, width)) |column| column - 1 else width -| 2;
    }

    /// Resolves a resource decoration color id. The git extension contributes
    /// the `gitDecoration.*` defaults; the terminal theme bridge only sees the
    /// active color theme, so it carries the upstream dark defaults as its
    /// fallbacks instead of turning every badge into the modified color.
    fn decorationColor(self: *const SCMViewPane, id: []const u8) ui.Color {
        const fallback = if (std.mem.eql(u8, id, "gitDecoration.untrackedResourceForeground"))
            ui.Color{ .r = 115, .g = 201, .b = 145 }
        else if (std.mem.eql(u8, id, "gitDecoration.addedResourceForeground"))
            ui.Color{ .r = 129, .g = 184, .b = 139 }
        else if (std.mem.eql(u8, id, "gitDecoration.deletedResourceForeground") or
            std.mem.eql(u8, id, "gitDecoration.stageDeletedResourceForeground"))
            ui.Color{ .r = 199, .g = 78, .b = 57 }
        else if (std.mem.eql(u8, id, "gitDecoration.renamedResourceForeground"))
            ui.Color{ .r = 115, .g = 201, .b = 145 }
        else if (std.mem.eql(u8, id, "gitDecoration.conflictingResourceForeground"))
            ui.Color{ .r = 228, .g = 103, .b = 107 }
        else if (std.mem.eql(u8, id, "gitDecoration.ignoredResourceForeground"))
            ui.Color{ .r = 140, .g = 140, .b = 140 }
        else if (std.mem.eql(u8, id, "gitDecoration.submoduleResourceForeground"))
            ui.Color{ .r = 141, .g = 185, .b = 226 }
        else
            ui.Color{ .r = 226, .g = 192, .b = 141 };
        if (self.theme) |palette| return palette.colorOr(id, fallback);
        return fallback;
    }

    fn showProviderCount(self: *const SCMViewPane, count: usize) bool {
        return switch (self.config.provider_count_badge) {
            .hidden => false,
            .auto => count > 0,
            .visible => true,
        };
    }
};

fn countBadgeStart(x: usize, width: usize, count: usize) ?usize {
    var buffer: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{count}) catch return null;
    const badge_width = text.len + 2;
    if (width < badge_width + 2) return null;
    return x + width - 2 - badge_width;
}

fn freeMapKeys(map: *std.StringHashMap(void), allocator: Allocator) void {
    var iterator = map.keyIterator();
    while (iterator.next()) |key| allocator.free(key.*);
}

fn setMapOwned(map: *std.StringHashMap(void), allocator: Allocator, key: []const u8, present: bool) !void {
    if (present) {
        if (map.contains(key)) return;
        const owned = try allocator.dupe(u8, key);
        errdefer allocator.free(owned);
        try map.put(owned, {});
    } else {
        if (map.fetchRemove(key)) |entry| allocator.free(entry.key);
    }
}

fn resolveResource(row: *const Row) ?*ISCMResource {
    const group = row.group orelse return null;
    const resources = group.resources();
    for (resources) |*resource| {
        if (std.mem.eql(u8, resource.source_path, row.path)) return @constCast(resource);
    }
    return null;
}

fn repositoryResourceCount(repository: *const ISCMRepository) usize {
    if (repository.provider.countValue()) |count| return count;
    var total: usize = 0;
    for (repository.provider.groups()) |group| total += group.resources().len;
    return total;
}

fn relativeLabel(path: []const u8, root: ?[]const u8) []const u8 {
    const base = root orelse return path;
    const trimmed = std.mem.trimEnd(u8, base, "/\\");
    if (trimmed.len == 0) return path;
    if (path.len <= trimmed.len + 1) return path;
    if (!std.mem.startsWith(u8, path, trimmed)) return path;
    if (path[trimmed.len] != '/' and path[trimmed.len] != '\\') return path;
    return path[trimmed.len + 1 ..];
}

fn mix(background: ui.Color, foreground: ui.Color, alpha: f32) ui.Color {
    return .{
        .r = mixChannel(background.r, foreground.r, alpha),
        .g = mixChannel(background.g, foreground.g, alpha),
        .b = mixChannel(background.b, foreground.b, alpha),
    };
}

fn mixChannel(background: u8, foreground: u8, alpha: f32) u8 {
    const blended = @as(f32, @floatFromInt(foreground)) * alpha +
        @as(f32, @floatFromInt(background)) * (1 - alpha);
    return @intFromFloat(@round(std.math.clamp(blended, 0, 255)));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const scm_service_mod = @import("../common/scmService.zig");

const test_root = "/repo";

const ResourceSpec = struct {
    relative: []const u8,
    letter: u8 = 0,
    tooltip: []const u8 = "",
    color: ?[]const u8 = null,
    strike_through: bool = false,
    faded: bool = false,
};

const GroupSpec = struct {
    id: []const u8,
    label: []const u8,
    hide_when_empty: bool = false,
    resources: []const ResourceSpec = &.{},
};

const TestHost = struct {
    opened: usize = 0,
    action_path: ?[]const u8 = null,
    committed: usize = 0,
    commit_should_fail: bool = false,
    last_opened: ?[]const u8 = null,
    commit_buf: [128]u8 = undefined,
    last_commit: ?[]const u8 = null,

    fn openChange(context: *anyopaque, preserve_focus: bool) anyerror!void {
        try testing.expect(!preserve_focus);
        const resource: *ISCMResource = @ptrCast(@alignCast(context));
        const group: *TestGroup = @ptrCast(@alignCast(resource.resource_group.context));
        const self = group.provider.host.?;
        self.opened += 1;
        self.last_opened = resource.source_path;
    }

    fn runAction(context: *anyopaque, argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.action_path = (argument.as(ISCMResource) orelse return error.InvalidArgument).source_path;
    }

    fn commit(self: *TestHost, message: []const u8) anyerror!void {
        const length = @min(message.len, self.commit_buf.len);
        @memcpy(self.commit_buf[0..length], message[0..length]);
        self.last_commit = self.commit_buf[0..length];
        if (self.commit_should_fail) return error.CommitFailed;
        self.committed += 1;
    }
};

const TestGroup = struct {
    allocator: Allocator,
    base: scm.ISCMResourceGroup = undefined,
    provider: *TestProvider = undefined,
    resources: std.ArrayList(scm.ISCMResource),
    letters: [16]u8 = @splat(0),
    resources_changed: Emitter(void) = undefined,
    changed: Emitter(void) = undefined,

    fn init(self: *TestGroup, allocator: Allocator, provider: *TestProvider, spec: GroupSpec) !void {
        self.allocator = allocator;
        self.provider = provider;
        self.resources = .empty;
        self.resources_changed = Emitter(void).init(allocator);
        self.changed = Emitter(void).init(allocator);
        errdefer {
            for (self.resources.items) |resource| allocator.free(resource.source_path);
            self.resources.deinit(self.allocator);
        }
        for (spec.resources, 0..) |resource_spec, index| {
            const absolute = try std.fs.path.join(allocator, &.{ test_root, resource_spec.relative });
            errdefer allocator.free(absolute);
            const has_letter = resource_spec.letter != 0 and index < self.letters.len;
            if (has_letter) self.letters[index] = resource_spec.letter;
            try self.resources.append(self.allocator, .{
                .context = self,
                .resource_group = &self.base,
                .source_path = absolute,
                .decorations = .{
                    .tooltip = if (resource_spec.tooltip.len > 0) resource_spec.tooltip else null,
                    .strike_through = resource_spec.strike_through,
                    .faded = resource_spec.faded,
                    .letter = if (has_letter) self.letters[index..][0..1] else null,
                    .color = resource_spec.color,
                },
            });
        }
        for (self.resources.items) |*resource| {
            resource.context = resource;
            resource.open_fn = TestHost.openChange;
        }
        self.base = .{
            .context = self,
            .id = spec.id,
            .provider = &provider.base,
            .label = spec.label,
            .hide_when_empty = spec.hide_when_empty,
            .resources_fn = resourcesThunk,
            .on_did_change_resources = &self.resources_changed,
            .on_did_change = &self.changed,
        };
    }

    fn deinit(self: *TestGroup) void {
        for (self.resources.items) |resource| self.allocator.free(resource.source_path);
        self.resources.deinit(self.allocator);
        self.resources_changed.deinit();
        self.changed.deinit();
    }

    fn interfaceResources(context: *anyopaque) []const scm.ISCMResource {
        const self: *TestGroup = @ptrCast(@alignCast(context));
        return self.resources.items;
    }

    fn resourcesThunk(context: *anyopaque) []const scm.ISCMResource {
        return interfaceResources(context);
    }
};

const TestProvider = struct {
    allocator: Allocator,
    base: scm.ISCMProvider = undefined,
    groups: [4]TestGroup = undefined,
    group_slice: [4]*scm.ISCMResourceGroup = undefined,
    group_count: usize = 0,
    host: ?*TestHost = null,
    refreshed: usize = 0,
    input: ?ISCMInput = null,

    groups_changed: Emitter(void) = undefined,
    resources_changed: Emitter(void) = undefined,

    fn init(self: *TestProvider, allocator: Allocator, specs: []const GroupSpec) !void {
        self.allocator = allocator;
        self.refreshed = 0;
        self.group_count = specs.len;
        self.groups_changed = Emitter(void).init(allocator);
        self.resources_changed = Emitter(void).init(allocator);
        errdefer {
            self.groups_changed.deinit();
            self.resources_changed.deinit();
        }
        self.base = .{
            .context = self,
            .id = "git",
            .provider_id = "git",
            .label = "Git",
            .name = "repo",
            .root_path = test_root,
            .detail = "main",
            .groups_fn = groupsThunk,
            .refresh_fn = refresh,
            .on_did_change_resource_groups = &self.groups_changed,
            .on_did_change_resources = &self.resources_changed,
        };
        errdefer {
            for (self.groups[0..self.group_count]) |*group| group.deinit();
        }
        for (specs, 0..) |spec, index| {
            try self.groups[index].init(allocator, self, spec);
            self.group_slice[index] = &self.groups[index].base;
        }
    }

    fn refresh(context: *anyopaque) void {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        self.refreshed += 1;
    }

    fn deinit(self: *TestProvider) void {
        for (self.groups[0..self.group_count]) |*group| group.deinit();
        self.groups_changed.deinit();
        self.resources_changed.deinit();
    }

    fn execute(context: *anyopaque, command: scm.Command) !void {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        try testing.expectEqualStrings("test.accept", command.id);
        try self.host.?.commit(self.input.?.value());
    }

    fn groupsThunk(context: *anyopaque) []const *scm.ISCMResourceGroup {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        return self.group_slice[0..self.group_count];
    }
};

const Fixture = struct {
    allocator: Allocator,
    window: ui.Window,
    service: scm_service_mod.SCMService = undefined,
    provider: TestProvider = undefined,
    host: TestHost = .{},
    interface: ISCMService = undefined,
    view: SCMViewPane = undefined,

    fn init(self: *Fixture, allocator: Allocator, specs: []const GroupSpec, config: Config) !void {
        try self.initInternal(allocator, specs, config, null, false, null);
    }

    fn initWithMenus(self: *Fixture, allocator: Allocator, specs: []const GroupSpec, config: Config, services: ?Host.Menus) !void {
        try self.initInternal(allocator, specs, config, services, false, null);
    }

    fn initWithTestIds(self: *Fixture, allocator: Allocator, specs: []const GroupSpec, config: Config) !void {
        try self.initInternal(allocator, specs, config, null, true, null);
    }

    fn initWithActionButton(
        self: *Fixture,
        allocator: Allocator,
        specs: []const GroupSpec,
        config: Config,
        action_button: observable.Observable(?*const scm.ActionButton),
    ) !void {
        try self.initInternal(allocator, specs, config, null, false, action_button);
    }

    fn initInternal(
        self: *Fixture,
        allocator: Allocator,
        specs: []const GroupSpec,
        config: Config,
        services: ?Host.Menus,
        test_ids: bool,
        action_button: ?observable.Observable(?*const scm.ActionButton),
    ) !void {
        self.allocator = allocator;
        self.window = try ui.Window.init(allocator, .{ .cols = 120, .rows = 40, .test_ids = test_ids });
        errdefer self.window.deinit();
        self.window.document().setRoot(try self.window.document().createElement(.div));
        self.host = .{};
        self.service = scm_service_mod.SCMService.init(allocator);
        errdefer self.service.deinit();
        try self.provider.init(allocator, specs);
        errdefer self.provider.deinit();
        self.provider.host = &self.host;
        self.provider.base.accept_input_command = .{ .id = "test.accept" };
        self.provider.base.execute_command = TestProvider.execute;
        if (action_button) |value| self.provider.base.action_button = value;
        _ = try self.service.registerSCMProvider(&self.provider.base);
        self.provider.input = self.service.interfaces.items[0].input;
        const repositories = self.service.interfaces.items;
        if (repositories.len > 0) {
            var input = repositories[0].input;
            input.setVisible(false);
        }
        self.interface = self.service.interface();
        self.view = SCMViewPane.init(allocator, &self.interface, .{
            .group_menus = services,
        });
        try self.view.attachRepositories();
        try self.view.mountInput(self.window.document().root.?);
        self.view.setConfig(config);
    }

    fn deinit(self: *Fixture) void {
        self.view.deinit();
        self.window.deinit();
        self.service.deinit();
        self.provider.deinit();
        self.* = undefined;
    }
};

fn rowText(allocator: Allocator, window: *ui.Window, row: usize) ![]u8 {
    return window.grid().rowText(allocator, row);
}

fn resourceLabels(allocator: Allocator, view: *SCMViewPane) ![]const []const u8 {
    var labels: std.ArrayList([]const u8) = .empty;
    errdefer labels.deinit(allocator);
    for (view.rows.items) |row| {
        if (row.kind == .resource) try labels.append(allocator, row.label);
    }
    return labels.toOwnedSlice(allocator);
}

fn clickAt(view: *SCMViewPane, rect: ui.Rect, x: usize, y: usize) !bool {
    var event = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
    return view.handleMouse(&event, rect);
}

fn moveAt(view: *SCMViewPane, rect: ui.Rect, x: usize, y: usize) !bool {
    var event = ui.MouseEvent{ .kind = .move, .x = x, .y = y, .button = .none };
    return view.handleMouse(&event, rect);
}

test "scmView: hover reveals ancestor guides and resource actions" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    var registry = menus.MenuRegistry.init(allocator);
    defer registry.deinit();
    var commands = @import("../../../../platform/commands/common/commands.zig").CommandRegistry.init(allocator);
    defer commands.deinit();
    var context_keys = keys.ContextKeyService.init(allocator);
    defer context_keys.deinit();
    var menu_provider = MenuService.init(allocator, &registry, &commands);
    defer menu_provider.deinit();
    const busy = try context_keys.createKey("busy", .{ .boolean = false });
    const available = keys.Expr{ .Not = "busy" };
    const tracked = keys.Expr{ .NotEquals = .{ .key = "scmResourceState", .value = .{ .string = "untracked" } } };
    for ([_][]const u8{ "go-to-file", "discard", "add" }, 1..) |icon, order| {
        try registry.appendMenuItem(menus.menu_ids.SCMResourceContext, .{
            .command = .{ .id = icon, .title = icon, .icon = icon, .precondition = if (order == 3) &available else null },
            .when = if (order == 2) &tracked else null,
            .group = "inline",
            .order = @floatFromInt(order),
        });
    }
    try commands.register(.{ .id = "add", .context = &fixture.host, .run = struct {
        fn run(_: *anyopaque) !void {
            return error.ExpectedResource;
        }
    }.run, .run_with_argument = TestHost.runAction });
    try fixture.initWithMenus(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "long-file-name-for-test.js", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "other.js", .letter = 'U', .tooltip = "Untracked" },
        } },
    }, .{}, .{ .service = &menu_provider, .keys = context_keys.interface() });
    defer fixture.deinit();
    const view = &fixture.view;
    try testing.expect(view.rows.items[1].resource_menu != null);
    const generic = view.rows.items[1].resource_menu;
    try testing.expectEqual(generic, view.rows.items[2].resource_menu);
    const group = &fixture.provider.groups[0];
    var state = "untracked".*;
    group.resources.items[1].context_value = &state;
    try group.resources_changed.fire({});
    const contextual = view.rows.items[2].resource_menu.?;
    try testing.expect(generic != contextual);
    // The provider can release its previous state immediately after splice.
    group.resources.items[1].context_value = "untracked";
    @memset(&state, 'x');
    try group.resources_changed.fire({});
    try testing.expectEqual(contextual, view.rows.items[2].resource_menu.?);
    try testing.expectEqual(generic, view.rows.items[1].resource_menu);
    const rect = ui.Rect.fromFloats(0, 0, 30, 5);
    try view.render(rect, false, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expect(fixture.window.grid().cluster[fixture.window.grid().index(1, 1)] != '│');
    try testing.expect(view.inlineActions(1, 30).count == 0);

    try testing.expect(try moveAt(view, rect, 10, 1));
    try view.render(rect, false, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, '│'), fixture.window.grid().cluster[fixture.window.grid().index(1, 1)]);
    try testing.expectEqual(@as(u32, '│'), fixture.window.grid().cluster[fixture.window.grid().index(1, 2)]);
    const actions = view.inlineActions(1, 30);
    try testing.expectEqual(@as(usize, 3), actions.count);
    try testing.expectEqual(@as(u32, '+'), fixture.window.grid().cluster[fixture.window.grid().index(actions.start + 2 * css.inline_action_width + 1, 1)]);
    try testing.expectEqual(@as(u32, 'M'), fixture.window.grid().cluster[fixture.window.grid().index(27, 1)]);
    try testing.expect(try clickAt(view, rect, actions.start + 2 * css.inline_action_width, 1));
    try testing.expectEqualStrings(view.rows.items[1].path, fixture.host.action_path.?);
    fixture.host.action_path = null;
    busy.set(.{ .boolean = true });
    try testing.expect(try moveAt(view, rect, 10, 2));
    const disabled = view.inlineActions(2, 30);
    try testing.expectEqual(@as(usize, 2), disabled.count);
    try testing.expect(!disabled.items[1].enabled);
    try testing.expect(try clickAt(view, rect, disabled.start + css.inline_action_width, 2));
    try testing.expectEqual(null, fixture.host.action_path);
    try testing.expectEqual(@as(usize, 0), fixture.host.opened);

    view.config.indent_guides = .none;
    try view.render(rect, false, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expect(fixture.window.grid().cluster[fixture.window.grid().index(1, 1)] != '│');
}

test "scmView: indent guides align with ancestor twisties at every depth" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "src/a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "src/b.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{
        .always_show_repositories = true,
        .default_view_mode = .tree,
        .indent_guides = .always,
    });
    defer fixture.deinit();
    const view = &fixture.view;
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    // Selecting the expanded Changes group marks its guide as active.
    view.selection = 1;
    const rect = ui.Rect.fromFloats(0, 0, 40, 5);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const grid = fixture.window.grid();
    // Repository, group, folder and resource rows place guides at columns
    // 1, 3 and 5, aligned with the twisties two cells apart.
    try testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(1, 3)]);
    try testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(3, 3)]);
    try testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(5, 3)]);
    try testing.expect(grid.cluster[grid.index(2, 3)] != '│');
    try testing.expect(grid.cluster[grid.index(4, 3)] != '│');
    const active_guide = ui.cell.packColor(.{ .r = 88, .g = 88, .b = 88 });
    const inactive_guide = ui.cell.packColor(.{ .r = 57, .g = 57, .b = 57 });
    try testing.expectEqual(active_guide, grid.fg[grid.index(3, 3)]);
    try testing.expectEqual(inactive_guide, grid.fg[grid.index(1, 3)]);
    try testing.expectEqual(inactive_guide, grid.fg[grid.index(5, 3)]);

    // On hover reveals the inactive guides, but the active guide stays visible.
    view.config.indent_guides = .on_hover;
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(3, 3)]);
    try testing.expect(grid.cluster[grid.index(1, 3)] != '│');
    try testing.expect(grid.cluster[grid.index(5, 3)] != '│');
}

test "scmView: welcome text without providers" {
    const allocator = testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var service = scm_service_mod.SCMService.init(allocator);
    defer service.deinit();
    var interface = service.interface();
    var view = SCMViewPane.init(allocator, &interface, .{});
    defer view.deinit();
    try view.mountInput(parent);
    try testing.expect(ui_window.document().findByAttribute("data-testid", "sidepanel.scm.input") == null);
    view.refresh();
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);
    try testing.expectEqual(RowKind.welcome, view.rows.items[0].kind);

    try view.render(ui.Rect.fromFloats(0, 0, 30, 6), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const text = try rowText(allocator, &ui_window, 0);
    defer allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "No source control providers") != null);
}

test "scmView: DOM row host reuses templates across scroll at a nonzero origin" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "c.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "d.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const window = &fixture.window;
    const rect = ui.Rect.fromFloats(3, 2, 30, 3);
    try view.render(rect, true, .{ .show_header = false });
    try window.paintFrame();
    try testing.expectEqual(@as(usize, 3), view.row_host.?.rowCount());
    const group_row = try window.grid().rowText(allocator, 2);
    defer allocator.free(group_row);
    try testing.expect(std.mem.indexOf(u8, group_row, "Changes") != null);

    var row_one_node: ?*ui.Node = null;
    var row_one_template: ?*anyopaque = null;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            row_one_node = row.node;
            row_one_template = row.template;
        }
    }
    try testing.expect(row_one_node != null);
    try testing.expectEqualStrings("1", row_one_node.?.getAttribute("data-index") orelse return error.TestExpectedRowIndex);

    // The mounted rows sit at the assigned viewport origin, not at (0, 0).
    var hover = ui.MouseEvent{ .kind = .move, .x = rect.x.snap() + 4, .y = rect.y.snap() + 1, .button = .none };
    _ = try window.dispatchMouseAt(&hover);
    try testing.expect(hover.target != null);
    try testing.expect(try view.handleMouse(&hover, rect));
    try testing.expectEqual(@as(?usize, 1), view.hovered_row);

    var press = ui.MouseEvent{ .kind = .down, .x = hover.x, .y = hover.y, .button = .left };
    _ = try window.dispatchMouseAt(&press);
    try testing.expect(try view.handleMouse(&press, rect));
    try testing.expectEqual(@as(?usize, 1), view.selection);
    try testing.expectEqual(@as(usize, 1), fixture.host.opened);

    var wheel = ui.MouseEvent{ .kind = .wheel, .x = rect.x.snap() + 2, .y = rect.y.snap() + 1, .delta_y = 1, .button = .none };
    try testing.expect(try view.handleMouse(&wheel, rect));
    try testing.expectEqual(@as(usize, 1), view.scroll);
    try view.render(rect, true, .{ .show_header = false });
    try window.paintFrame();
    try testing.expectEqual(@as(usize, 3), view.row_host.?.rowCount());
    var reused = false;
    var dropped = true;
    for (view.row_host.?.rows.items) |row| {
        if (row.index == 1) {
            try testing.expect(row_one_node.? == row.node);
            try testing.expect(row_one_template.? == row.template);
            reused = true;
        }
        if (row.index == 0) dropped = false;
    }
    try testing.expect(reused);
    try testing.expect(dropped);
}

test "scmView: test ids follow SCM group and resource rows" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.initWithTestIds(allocator, &.{
        .{ .id = "index", .label = "Staged Changes", .resources = &.{
            .{ .relative = "staged.zig", .letter = 'M', .tooltip = "Modified" },
        } },
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "working.zig", .letter = 'M', .tooltip = "Modified" },
        } },
        .{ .id = "untracked", .label = "Untracked Changes", .resources = &.{
            .{ .relative = "new.zig", .letter = 'U', .tooltip = "Untracked" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const window = &fixture.window;
    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    try view.render(rect, true, .{ .show_header = false });
    try window.paintFrame();
    try testing.expect(window.document().findByTestId("sidepanel.scm.input") != null);
    var saw_staged = false;
    var saw_changes = false;
    var saw_untracked = false;
    for (view.row_host.?.rows.items) |host_row| {
        const row = view.rows.items[host_row.index];
        const expected = SCMViewPane.scmRowTestId(row);
        if (expected) |id| {
            try testing.expectEqualStrings(id, host_row.node.getTestId() orelse return error.MissingTestId);
            if (std.mem.eql(u8, id, "sidepanel.scm.staged")) saw_staged = true;
            if (std.mem.eql(u8, id, "sidepanel.scm.changes")) saw_changes = true;
            if (std.mem.eql(u8, id, "sidepanel.scm.untracked")) saw_untracked = true;
        } else try testing.expect(host_row.node.getTestId() == null);
    }
    try testing.expect(saw_staged and saw_changes and saw_untracked);
    const rects = try window.testIdRects(allocator);
    defer allocator.free(rects);
    var found_changes = false;
    for (rects) |entry| {
        if (std.mem.eql(u8, entry.test_id, "sidepanel.scm.changes")) found_changes = true;
    }
    try testing.expect(found_changes);
}

test "scmView: list rows, labels, badges and file decorations" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "index", .label = "Staged Changes", .hide_when_empty = true, .resources = &.{
            .{ .relative = "src/a.zig", .letter = 'M', .tooltip = "Index Modified", .color = "gitDecoration.stageModifiedResourceForeground" },
        } },
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "b.zig", .letter = 'U', .tooltip = "Untracked", .color = "gitDecoration.untrackedResourceForeground" },
            .{ .relative = "src/a.zig", .letter = 'M', .tooltip = "Modified", .color = "gitDecoration.modifiedResourceForeground" },
            .{ .relative = "src/gone.zig", .letter = 'D', .tooltip = "Deleted", .color = "gitDecoration.deletedResourceForeground", .strike_through = true },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;

    // A single repository hides the repository header (upstream
    // `scm.alwaysShowRepositories` defaults to false). Groups sit at depth 0
    // and resources below them, sorted by path.
    try testing.expectEqual(@as(usize, 6), view.rows.items.len);
    try testing.expectEqual(RowKind.group, view.rows.items[0].kind);
    try testing.expectEqualStrings("Staged Changes", view.rows.items[0].label);
    try testing.expectEqual(@as(usize, 1), view.rows.items[0].count.?);
    try testing.expectEqual(@as(usize, 0), view.rows.items[0].depth);
    try testing.expectEqual(RowKind.resource, view.rows.items[1].kind);
    try testing.expectEqualStrings("a.zig", view.rows.items[1].label);
    try testing.expectEqualStrings("src", view.rows.items[1].description.?);
    try testing.expectEqual(@as(usize, 1), view.rows.items[1].depth);
    try testing.expectEqualStrings("Changes", view.rows.items[2].label);
    try testing.expectEqual(@as(usize, 3), view.rows.items[2].count.?);
    try testing.expectEqualStrings("b.zig", view.rows.items[3].label);
    try testing.expectEqualStrings("a.zig", view.rows.items[4].label);
    try testing.expectEqualStrings("gone.zig", view.rows.items[5].label);
    try testing.expectEqualStrings("src", view.rows.items[5].description.?);
    try testing.expect(view.rows.items[5].strike_through);
    try testing.expectEqual(@as(usize, 4), view.resourceCount());
    try testing.expect(view.selection == null);

    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();

    const group_row = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(group_row);
    try testing.expect(std.mem.indexOf(u8, group_row, "▾ Staged Changes") != null);
    // Count badge: one digit, two cells of padding, two cells of right margin.
    const badge_start = 40 - 2 - 3;
    try testing.expectEqual(@as(u32, '1'), fixture.window.grid().cluster[fixture.window.grid().index(badge_start + 1, 0)]);

    const resource_row = try rowText(allocator, &fixture.window, 1);
    defer allocator.free(resource_row);
    try testing.expect(std.mem.indexOf(u8, resource_row, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, resource_row, "src") != null);
    try testing.expectEqual(@as(u32, 'M'), fixture.window.grid().cluster[fixture.window.grid().index(40 - 3, 1)]);

    // Deleted resources are struck through; untracked files use the upstream
    // `U` letter instead of porcelain's `?`.
    try testing.expect((fixture.window.grid().attrs[fixture.window.grid().index(5, 5)] & ui.cell.Attr.strikethrough) != 0);
    try testing.expectEqual(@as(u32, 'U'), fixture.window.grid().cluster[fixture.window.grid().index(40 - 3, 3)]);
    // The decoration colors differ per Git status (modified, untracked,
    // deleted) instead of all falling back to the modified color.
    const modified_badge = fixture.window.grid().fg[fixture.window.grid().index(40 - 3, 1)];
    const untracked_badge = fixture.window.grid().fg[fixture.window.grid().index(40 - 3, 3)];
    const deleted_badge = fixture.window.grid().fg[fixture.window.grid().index(40 - 3, 5)];
    try testing.expect(modified_badge != untracked_badge);
    try testing.expect(modified_badge != deleted_badge);
    try testing.expect(untracked_badge != deleted_badge);

    // Keyboard: Down selects the first row, Enter opens a resource.
    const down = ui.KeyEvent{ .key = .down };
    try testing.expect(try view.handleKey(@constCast(&down)));
    try testing.expectEqual(@as(usize, 0), view.selection.?);
    try testing.expect(try view.handleKey(@constCast(&down)));
    try testing.expectEqual(@as(usize, 1), view.selection.?);
    const enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(try view.handleKey(@constCast(&enter)));
    try testing.expectEqual(@as(usize, 1), fixture.host.opened);
    const expected_a = try std.fs.path.join(allocator, &.{ test_root, "src/a.zig" });
    defer allocator.free(expected_a);
    try testing.expectEqualStrings(expected_a, fixture.host.last_opened.?);

    // Left on a resource selects its parent group; Left again collapses it;
    // Right expands it, matching the tree widget.
    const left = ui.KeyEvent{ .key = .left };
    try testing.expect(try view.handleKey(@constCast(&left)));
    try testing.expectEqual(@as(?usize, 0), view.selection);
    try testing.expectEqual(@as(usize, 4), view.resourceCount());
    try testing.expect(try view.handleKey(@constCast(&left)));
    try testing.expectEqual(@as(usize, 3), view.resourceCount());
    const right = ui.KeyEvent{ .key = .right };
    try testing.expect(try view.handleKey(@constCast(&right)));
    try testing.expectEqual(@as(usize, 4), view.resourceCount());

    // Clicking a group toggles it; clicking a resource selects and opens it.
    try testing.expect(try clickAt(view, rect, 4, 2));
    try testing.expectEqual(@as(usize, 1), view.resourceCount());
    try testing.expect(try clickAt(view, rect, 4, 2));
    try testing.expectEqual(@as(usize, 4), view.resourceCount());
    try testing.expect(try clickAt(view, rect, 4, 4));
    try testing.expectEqual(@as(usize, 2), fixture.host.opened);
    try testing.expectEqualStrings(expected_a, fixture.host.last_opened.?);
}

test "scmView: C# resource follows the active file icon theme" {
    const allocator = testing.allocator;
    const registry = @import("../../../services/extensions/common/extensionsRegistry.zig");
    std.Io.Dir.cwd().access(testing.io, "vscode/extensions/theme-seti/package.json", .{}) catch return error.SkipZigTest;
    var catalog = try registry.scan(allocator, testing.io, &.{ "vscode/extensions/theme-seti", "vscode/extensions/csharp" });
    defer catalog.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{.{ .id = "working", .label = "Changes", .resources = &.{
        .{ .relative = "src/Program.cs", .letter = 'M', .tooltip = "Modified" },
    } }}, .{});
    defer fixture.deinit();
    var icons = file_icon.FileIconThemeData.load(arena.allocator(), testing.io, &catalog, "vs-seti", "", .{ .r = 0, .g = 0, .b = 0 });

    fixture.view.file_icons = &icons;
    const rect = ui.Rect.fromFloats(0, 0, 40, 4);
    try fixture.view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, 0xE648), fixture.window.grid().cluster[fixture.window.grid().index(3, 1)]);

    icons = .{ .disabled = true };
    try fixture.view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, 'P'), fixture.window.grid().cluster[fixture.window.grid().index(3, 1)]);
    try testing.expectEqual(@as(u32, 'M'), fixture.window.grid().cluster[fixture.window.grid().index(37, 1)]);
}

test "scmView: list sort keys follow scm.defaultViewSortKey" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "dir/a.zig", .letter = 'U', .tooltip = "Untracked" },
            .{ .relative = "c.zig", .letter = 'D', .tooltip = "Deleted" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;

    var labels = try resourceLabels(allocator, view);
    defer allocator.free(labels);
    try testing.expectEqualStrings("b.zig", labels[0]);
    try testing.expectEqualStrings("c.zig", labels[1]);
    try testing.expectEqualStrings("a.zig", labels[2]);

    allocator.free(labels);
    view.setConfig(.{ .default_view_sort_key = .name });
    labels = try resourceLabels(allocator, view);
    try testing.expectEqualStrings("a.zig", labels[0]);
    try testing.expectEqualStrings("b.zig", labels[1]);
    try testing.expectEqualStrings("c.zig", labels[2]);

    allocator.free(labels);
    view.setConfig(.{ .default_view_sort_key = .status });
    labels = try resourceLabels(allocator, view);
    try testing.expectEqualStrings("c.zig", labels[0]);
    try testing.expectEqualStrings("b.zig", labels[1]);
    try testing.expectEqualStrings("a.zig", labels[2]);

    allocator.free(labels);
    view.setViewSortKey(.path);
    labels = try resourceLabels(allocator, view);
    try testing.expectEqualStrings("b.zig", labels[0]);
    try testing.expectEqualStrings("c.zig", labels[1]);
    try testing.expectEqualStrings("a.zig", labels[2]);
}

test "scmView: sorting by name keeps provider order for equal basenames" {
    var paths: [32][16]u8 = undefined;
    var resources: [paths.len]ResourceSpec = undefined;
    for (&resources, &paths, 0..) |*resource, *path, i| {
        const name = if (i % 2 == 0) "b.zig" else "a.zig";
        resource.* = .{ .relative = try std.fmt.bufPrint(path, "{d}/{s}", .{ i, name }) };
    }
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &resources },
    }, .{ .default_view_sort_key = .name });
    defer fixture.deinit();

    const order = try fixture.view.sortedResourceIndices(fixture.provider.groups[0].resources.items);
    for (0..resources.len / 2) |i| {
        try testing.expectEqual(i * 2 + 1, order[i]);
        try testing.expectEqual(i * 2, order[resources.len / 2 + i]);
    }
}

test "scmView: tree mode groups folders, compacts chains and sorts folders first" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "b.zig", .letter = 'U', .tooltip = "Untracked" },
            .{ .relative = "lib/core/deep/a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{ .default_view_mode = .tree });
    defer fixture.deinit();
    const view = &fixture.view;
    try testing.expectEqual(scm.ViewMode.tree, view.viewMode());

    // Folders sort before files. A top-level folder stays uncompressed (its
    // parent is the resource tree root); the deeper `core/deep` chain is
    // compressed.
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    try testing.expectEqual(RowKind.group, view.rows.items[0].kind);
    try testing.expectEqual(RowKind.folder, view.rows.items[1].kind);
    try testing.expectEqualStrings("lib", view.rows.items[1].label);
    try testing.expectEqual(@as(usize, 1), view.rows.items[1].depth);
    try testing.expectEqualStrings("core/deep", view.rows.items[2].label);
    try testing.expectEqual(@as(usize, 2), view.rows.items[2].depth);
    try testing.expectEqualStrings("a.zig", view.rows.items[3].label);
    try testing.expectEqual(@as(usize, 3), view.rows.items[3].depth);
    try testing.expectEqualStrings("b.zig", view.rows.items[4].label);

    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const folder_row = try rowText(allocator, &fixture.window, 1);
    defer allocator.free(folder_row);
    try testing.expect(std.mem.indexOf(u8, folder_row, "lib") != null);
    try testing.expectEqual(@as(u32, 0xF07C), fixture.window.grid().cluster[fixture.window.grid().index(5, 1)]);
    const compressed_row = try rowText(allocator, &fixture.window, 2);
    defer allocator.free(compressed_row);
    try testing.expect(std.mem.indexOf(u8, compressed_row, "core/deep") != null);

    // Collapsing the compressed folder keeps its header and hides the file.
    var folder_click = ui.MouseEvent{ .kind = .down, .x = 6, .y = 2, .button = .left };
    try testing.expect(try view.handleMouse(&folder_click, rect));
    try testing.expectEqual(@as(usize, 4), view.rows.items.len);
    try testing.expect(view.rows.items[2].collapsed);
    try testing.expectEqual(@as(usize, 1), view.resourceCount());
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const collapsed_row = try rowText(allocator, &fixture.window, 2);
    defer allocator.free(collapsed_row);
    try testing.expect(std.mem.indexOf(u8, collapsed_row, "core/deep") != null);

    // Right expands, Left collapses, matching the tree widget.
    view.selection = 2;
    const right = ui.KeyEvent{ .key = .right };
    try testing.expect(try view.handleKey(@constCast(&right)));
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    const left = ui.KeyEvent{ .key = .left };
    try testing.expect(try view.handleKey(@constCast(&left)));
    try testing.expectEqual(@as(usize, 4), view.rows.items.len);

    // Without compact folders each directory is its own row; the deep folder
    // keeps its collapse state.
    view.setConfig(.{ .default_view_mode = .tree, .compact_folders = false });
    try testing.expectEqual(@as(usize, 5), view.rows.items.len);
    try testing.expectEqualStrings("lib", view.rows.items[1].label);
    try testing.expectEqualStrings("core", view.rows.items[2].label);
    try testing.expectEqualStrings("deep", view.rows.items[3].label);
    try testing.expect(view.rows.items[3].collapsed);
}

test "scmView: follow extension repository changes without a configuration refresh" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{}, .{ .always_show_repositories = true });
    defer fixture.deinit();
    const view = &fixture.view;
    var other: TestProvider = undefined;
    try other.init(allocator, &.{.{ .id = "working", .label = "Changes", .resources = &.{
        .{ .relative = "tracked.txt", .letter = 'M' },
    } }});
    defer other.deinit();
    other.base.id = "extension";
    other.base.root_path = "/other";
    {
        const repo = try fixture.service.registerSCMProvider(&other.base);
        defer repo.dispose();
        try testing.expectEqual(@as(usize, 4), view.rows.items.len);
        const group = &other.groups[0];
        const removed = group.resources.pop().?;
        defer allocator.free(removed.source_path);
        try group.resources_changed.fire({});
        try testing.expectEqual(@as(usize, 3), view.rows.items.len);
        try testing.expectEqual(@as(usize, 0), view.rows.items[2].count.?);
        group.base.hide_when_empty = true;
        try group.changed.fire({});
        try testing.expectEqual(@as(usize, 2), view.rows.items.len);
        other.group_count = 0;
        try other.groups_changed.fire({});
        try testing.expect(!group.resources_changed.hasListeners());
        other.group_count = 1;
        try other.groups_changed.fire({});
        try testing.expectEqual(@as(usize, 1), group.resources_changed.listenerCount());
    }
    try testing.expect(!other.groups_changed.hasListeners());
    try testing.expect(!other.groups[0].resources_changed.hasListeners());
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);
}

test "scmView: queued updates preserve unrelated rows and detach on removal" {
    const a = testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    var fixture: Fixture = undefined;
    try fixture.init(a, &.{}, .{ .always_show_repositories = true });
    defer fixture.deinit();
    const view = &fixture.view;
    view.window = &queue;
    var other: TestProvider = undefined;
    try other.init(a, &.{.{ .id = "workingTree", .label = "Changes", .resources = &.{} }});
    defer other.deinit();
    other.base.id = "other";
    const repo = try fixture.service.registerSCMProvider(&other.base);
    const unchanged = view.rows.items[0].key.ptr;
    view.selection = 0;
    const group = &other.groups[0];
    group.base.label = "Updated";
    try group.changed.fire({});
    try group.resources_changed.fire({});
    try testing.expectEqualStrings("Changes", view.rows.items[2].label);
    _ = queue.dispatch(std.math.maxInt(i64));
    try testing.expectEqualStrings("Updated", view.rows.items[2].label);
    try testing.expectEqual(unchanged, view.rows.items[0].key.ptr);
    try testing.expectEqual(@as(?usize, 0), view.selection);
    try testing.expect(queue.scheduled.first == null);
    repo.iface.input.setVisible(false);
    try testing.expect(queue.scheduled.first != null);
    repo.dispose();
    try testing.expect(queue.scheduled.first == null);
    try testing.expect(!group.changed.hasListeners());
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);
}

test "scmView: repository header and provider count badges" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "b.zig", .letter = 'U', .tooltip = "Untracked" },
        } },
    }, .{ .always_show_repositories = true, .provider_count_badge = .visible });
    defer fixture.deinit();
    const view = &fixture.view;

    try testing.expectEqual(@as(usize, 4), view.rows.items.len);
    try testing.expectEqual(RowKind.repository, view.rows.items[0].kind);
    try testing.expectEqualStrings("repo", view.rows.items[0].label);
    try testing.expectEqual(@as(usize, 2), view.rows.items[0].count.?);
    try testing.expectEqual(RowKind.group, view.rows.items[1].kind);
    try testing.expectEqual(@as(usize, 1), view.rows.items[1].depth);
    try testing.expectEqual(RowKind.resource, view.rows.items[2].kind);
    try testing.expectEqual(@as(usize, 2), view.rows.items[2].depth);

    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const repository_row = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(repository_row);
    try testing.expect(std.mem.indexOf(u8, repository_row, "repo") != null);
    try testing.expectEqual(@as(u32, '2'), fixture.window.grid().cluster[fixture.window.grid().index(40 - 2 - 3 + 1, 0)]);

    // `hidden` paints no count badge; `auto` paints a non-zero count.
    view.setConfig(.{ .always_show_repositories = true, .provider_count_badge = .hidden });
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, ' '), fixture.window.grid().cluster[fixture.window.grid().index(40 - 2 - 3 + 1, 0)]);
    view.setConfig(.{ .always_show_repositories = true, .provider_count_badge = .auto });
    try testing.expectEqual(@as(usize, 4), view.rows.items.len);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(u32, '2'), fixture.window.grid().cluster[fixture.window.grid().index(40 - 2 - 3 + 1, 0)]);

    // Collapsing the repository hides its groups.
    try testing.expect(try clickAt(view, rect, 4, 0));
    try testing.expectEqual(@as(usize, 1), view.rows.items.len);
    try testing.expectEqual(@as(usize, 0), view.resourceCount());
}

test "scmView: hover, selection colors, wheel scrolling and paging" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "c.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "d.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "e.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "f.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const rect = ui.Rect.fromFloats(0, 0, 30, 4);

    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(usize, 4), view.visible_rows);
    const scrollbar_thumb = ui.cell.packColor(.{ .r = 96, .g = 102, .b = 128 });
    const scrollbar_track = ui.cell.packColor(.{ .r = 30, .g = 30, .b = 33 });
    try testing.expectEqual(scrollbar_thumb, fixture.window.grid().bg[fixture.window.grid().index(29, 0)]);
    try testing.expectEqual(scrollbar_track, fixture.window.grid().bg[fixture.window.grid().index(29, 3)]);
    try testing.expectEqual(@as(u32, ' '), fixture.window.grid().cluster[fixture.window.grid().index(29, 3)]);

    // Hover paints `list.hoverBackground`; there is no selection yet.
    try testing.expect(try moveAt(view, rect, 3, 2));
    try testing.expectEqual(@as(?usize, 2), view.hovered_row);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), fixture.window.grid().bg[fixture.window.grid().index(0, 2)]);

    // Pressing selects the row; focused and unfocused lists use the active and
    // inactive selection colors.
    try testing.expect(try clickAt(view, rect, 3, 2));
    try testing.expectEqual(@as(?usize, 2), view.selection);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(ui.cell.packColor(.{ .r = 4, .g = 57, .b = 94 }), fixture.window.grid().bg[fixture.window.grid().index(0, 2)]);
    try view.render(rect, false, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(ui.cell.packColor(.{ .r = 55, .g = 55, .b = 61 }), fixture.window.grid().bg[fixture.window.grid().index(0, 2)]);

    // Wheel scrolling moves the window without moving the selection, and
    // re-tracks the row under the pointer.
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = 3, .y = 2, .delta_y = 3 };
    try testing.expect(try view.handleMouse(&wheel, rect));
    try testing.expectEqual(@as(usize, 3), view.scroll);
    try testing.expectEqual(@as(?usize, 5), view.hovered_row);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(?usize, 2), view.selection);
    try testing.expectEqual(scrollbar_track, fixture.window.grid().bg[fixture.window.grid().index(29, 0)]);
    try testing.expectEqual(scrollbar_thumb, fixture.window.grid().bg[fixture.window.grid().index(29, 3)]);
    try testing.expectEqual(@as(u32, ' '), fixture.window.grid().cluster[fixture.window.grid().index(29, 0)]);

    // PageDown/PageUp move by the visible row count; Home/End jump.
    const page_down = ui.KeyEvent{ .key = .page_down };
    try testing.expect(try view.handleKey(@constCast(&page_down)));
    try testing.expectEqual(@as(?usize, 6), view.selection);
    const page_up = ui.KeyEvent{ .key = .page_up };
    try testing.expect(try view.handleKey(@constCast(&page_up)));
    try testing.expectEqual(@as(?usize, 2), view.selection);
    const end = ui.KeyEvent{ .key = .end };
    try testing.expect(try view.handleKey(@constCast(&end)));
    try testing.expectEqual(@as(?usize, 6), view.selection);
    const home = ui.KeyEvent{ .key = .home };
    try testing.expect(try view.handleKey(@constCast(&home)));
    try testing.expectEqual(@as(?usize, 0), view.selection);
    try testing.expectEqual(@as(usize, 0), view.scroll);
}

test "scmView: selection survives refresh and the title keeps its primary actions" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;

    view.selection = 2;
    view.refresh();
    try testing.expectEqual(@as(usize, 2), view.selection.?);
    try testing.expectEqualStrings("b.zig", view.rows.items[2].label);

    const actions = view.titleActions();
    try testing.expectEqual(@as(usize, 3), actions.len);
    try testing.expectEqualStrings(COMMIT_ACTION_ID, actions[0].id);
    try testing.expectEqualStrings(REFRESH_ACTION_ID, actions[1].id);
    try testing.expectEqualStrings(CHANGES_MENU_ACTION_ID, actions[2].id);

    var char_event = ui.KeyEvent{ .key = .{ .char = 'r' } };
    try testing.expect(try view.handleKey(&char_event));
    try testing.expectEqual(@as(usize, 1), fixture.provider.refreshed);
    char_event = .{ .key = .{ .char = 'R' } };
    try testing.expect(try view.handleKey(&char_event));
    try testing.expectEqual(@as(usize, 2), fixture.provider.refreshed);

    fixture.provider.base.refresh_fn = null;
    char_event = .{ .key = .{ .char = 'r' } };
    try testing.expect(try view.handleKey(&char_event));
    try testing.expectEqual(@as(usize, 2), fixture.provider.refreshed);
}

test "scmView: long and wide labels are clipped with an ellipsis" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "a-very-long-file-name-that-does-not-fit.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "文档文档文档文档.zig", .letter = 'U', .tooltip = "Untracked" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;

    try view.render(ui.Rect.fromFloats(0, 0, 20, 6), true, .{ .show_header = false });
    try fixture.window.paintFrame();

    var truncated = false;
    var saw_wide = false;
    var row: usize = 0;
    while (row < 6) : (row += 1) {
        const text = try rowText(allocator, &fixture.window, row);
        defer allocator.free(text);
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        if (std.mem.indexOf(u8, text, "\u{2026}") != null) truncated = true;
        if (std.mem.indexOf(u8, text, "文档") != null) saw_wide = true;
    }
    try testing.expect(truncated);
    try testing.expect(saw_wide);
}

test "scmView: the message and commit rows are part of the scroll range" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.txt", .letter = 'M' },
            .{ .relative = "b.txt", .letter = 'M' },
            .{ .relative = "c.txt", .letter = 'M' },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const input = fixture.service.interfaces.items[0].input;
    input.setVisible(true);
    input.setPlaceholder("Message");

    const rect = ui.Rect.fromFloats(0, 0, 30, 4);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const scrollbar_thumb = ui.cell.packColor(.{ .r = 96, .g = 102, .b = 128 });
    const scrollbar_track = ui.cell.packColor(.{ .r = 30, .g = 30, .b = 33 });
    try testing.expectEqual(scrollbar_thumb, fixture.window.grid().bg[fixture.window.grid().index(29, 0)]);
    try testing.expectEqual(scrollbar_track, fixture.window.grid().bg[fixture.window.grid().index(29, 3)]);

    var wheel = ui.MouseEvent{ .kind = .wheel, .x = 5, .y = 0, .delta_y = 1 };
    try testing.expect(try view.handleMouse(&wheel, rect));
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const shifted_button = try rowText(allocator, &fixture.window, 1);
    defer allocator.free(shifted_button);
    try testing.expect(std.mem.indexOf(u8, shifted_button, "✓ Commit") != null);
    input.setValue("scroll test", false);
    try testing.expect(try clickAt(view, rect, 8, 1));
    try testing.expectEqual(@as(usize, 1), fixture.host.committed);

    wheel.delta_y = 2;
    try testing.expect(try view.handleMouse(&wheel, rect));
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const first_row = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(first_row);
    try testing.expect(std.mem.indexOf(u8, first_row, "Changes") != null);
    try testing.expectEqual(scrollbar_track, fixture.window.grid().bg[fixture.window.grid().index(29, 0)]);
    try testing.expectEqual(scrollbar_thumb, fixture.window.grid().bg[fixture.window.grid().index(29, 3)]);

    var tab = ui.KeyEvent{ .key = .tab };
    try testing.expect(try view.handleKey(&tab));
    try testing.expectEqual(@as(usize, 0), view.scroll);
    try testing.expect(view.input_focused);
}

test "scmView: commit message input and commit button" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;

    const repositories = fixture.service.interfaces.items;
    var input = repositories[0].input;
    input.setVisible(true);
    input.setPlaceholder("Message ({0} to commit on \"main\")");
    view.refresh();

    const rect = ui.Rect.fromFloats(0, 0, 40, 8);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();

    // The message row shares an inset with the split action button.
    const input_row = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(input_row);
    try testing.expect(std.mem.indexOf(u8, input_row, "Message (Ctrl+Enter to commit on") != null);
    const border_row = try rowText(allocator, &fixture.window, 1);
    defer allocator.free(border_row);
    try testing.expectEqualStrings("", std.mem.trim(u8, border_row, " "));
    const button_row = try rowText(allocator, &fixture.window, 2);
    defer allocator.free(button_row);
    try testing.expect(std.mem.indexOf(u8, button_row, "\u{2713} Commit") != null);
    try testing.expectEqual(RowKind.group, view.rows.items[0].kind);
    try testing.expectEqual(@as(usize, 3), view.input_rows);

    // Clicking the box focuses it and typing edits the SCM input model.
    try testing.expect(try clickAt(view, rect, 6, 0));
    try testing.expect(view.input_focused);
    for ("hello") |ch| {
        var event = ui.KeyEvent{ .key = .{ .char = ch } };
        try testing.expect(try view.handleKey(&event));
    }
    try testing.expectEqualStrings("hello", input.value());
    try testing.expectEqualStrings("hello", view.input_box.getValue());

    // Hovering (and scrolling) the list must not blur the input; its text and
    // focus stay active.
    try testing.expect(try moveAt(view, rect, 6, 3));
    try testing.expect(view.input_focused);
    try testing.expect(view.input_box.focused);
    var typed = ui.KeyEvent{ .key = .{ .char = '!' } };
    try testing.expect(try view.handleKey(&typed));
    try testing.expectEqualStrings("hello!", input.value());

    // Enter inserts a newline and grows the input instead of committing.
    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(try view.handleKey(&enter));
    try testing.expectEqual(@as(usize, 0), fixture.host.committed);
    try testing.expectEqualStrings("hello!\n", input.value());
    try testing.expectEqual(@as(usize, 4), view.input_rows);
    var line_two = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try testing.expect(try view.handleKey(&line_two));
    try testing.expectEqualStrings("hello!\nx", input.value());
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const second_input_row = try rowText(allocator, &fixture.window, 1);
    defer allocator.free(second_input_row);
    try testing.expect(std.mem.indexOf(u8, second_input_row, "x") != null);

    // Ctrl+Enter is `scm.acceptInput`; it dispatches the provider command.
    var accept = ui.KeyEvent{ .key = .enter, .mods = .{ .ctrl = true } };
    try testing.expect(try view.handleKey(&accept));
    try testing.expectEqual(@as(usize, 1), fixture.host.committed);
    try testing.expectEqualStrings("hello!\nx", fixture.host.last_commit.?);
    try testing.expectEqualStrings("hello!\nx", input.value());
    input.setValue("", false);
    view.refresh();
    // Accept does not force an unrelated refresh before completion.
    try testing.expectEqual(@as(usize, 0), fixture.provider.refreshed);
    try testing.expect(try clickAt(view, rect, 6, 3));
    try testing.expect(!view.input_focused);

    // The button below the input commits the current model value too.
    input.setValue("second", false);
    view.refresh();
    try testing.expect(try clickAt(view, rect, 6, 2));
    try testing.expectEqual(@as(usize, 2), fixture.host.committed);
    try testing.expectEqualStrings("second", fixture.host.last_commit.?);
    try testing.expectEqualStrings("second", input.value());
    input.setValue("", false);
    view.refresh();

    // An empty input can open the provider's commit message editor.
    try testing.expect(view.commitInput());
    try testing.expectEqualStrings("", fixture.host.last_commit.?);

    // A failed commit keeps the typed message so it can be retried.
    input.setValue("keep", false);
    view.refresh();
    fixture.host.commit_should_fail = true;
    try testing.expect(!view.commitInput());
    try testing.expectEqualStrings("keep", input.value());

    // `scm.showInputActionButton=false` hides only the button row.
    fixture.host.commit_should_fail = false;
    view.setConfig(.{ .show_input_action_button = false });
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(usize, 2), view.input_rows);
    const hidden_button_row = try rowText(allocator, &fixture.window, 2);
    defer allocator.free(hidden_button_row);
    try testing.expect(std.mem.indexOf(u8, hidden_button_row, "Commit") == null);

    // Hiding the input (`git.showCommitInput=false` in the workbench) removes
    // its rows and gives the space back to the list.
    input.setVisible(false);
    view.refresh();
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const first_row = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(first_row);
    try testing.expect(std.mem.indexOf(u8, first_row, "Changes") != null);
}

test "scmView: multiline commit input honors line limits and word wrap" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{ .input_min_line_count = 1, .input_max_line_count = 3 });
    defer fixture.deinit();
    const view = &fixture.view;
    var input = fixture.service.interfaces.items[0].input;
    input.setVisible(true);
    input.setPlaceholder("Message ({0} to commit on \"main\")");
    input.setValue("one\ntwo\nthree", false);
    view.refresh();

    const rect = ui.Rect.fromFloats(0, 0, 40, 8);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try testing.expectEqual(@as(usize, 5), view.input_rows);
    for ([_][]const u8{ "one", "two", "three" }, 0..) |expected, row| {
        const text = try rowText(allocator, &fixture.window, row);
        defer allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, expected) != null);
    }
    const newline_row = try rowText(allocator, &fixture.window, 3);
    defer allocator.free(newline_row);
    try testing.expectEqualStrings("", std.mem.trim(u8, newline_row, " "));

    // Growing past scm.inputMaxLineCount keeps the height capped while the
    // box scrolls to keep the newly inserted line visible.
    try testing.expect(try clickAt(view, rect, 6, 0));
    try testing.expect(view.input_focused);
    view.input_box.select(.{ .start = input.value().len, .end = input.value().len });
    var enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(try view.handleKey(&enter));
    try testing.expectEqualStrings("one\ntwo\nthree\n", input.value());
    try testing.expectEqual(@as(usize, 5), view.input_rows);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const scrolled_first = try rowText(allocator, &fixture.window, 0);
    defer allocator.free(scrolled_first);
    try testing.expect(std.mem.indexOf(u8, scrolled_first, "two") != null);

    var accept = ui.KeyEvent{ .key = .enter, .mods = .{ .ctrl = true } };
    try testing.expect(try view.handleKey(&accept));
    try testing.expectEqualStrings("one\ntwo\nthree\n", fixture.host.last_commit.?);

    // A wrapped message grows the input without explicit newlines.
    var wrapped_fixture: Fixture = undefined;
    try wrapped_fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{ .input_min_line_count = 1, .input_max_line_count = 4 });
    defer wrapped_fixture.deinit();
    var wrapped_input = wrapped_fixture.service.interfaces.items[0].input;
    wrapped_input.setVisible(true);
    wrapped_input.setValue("alpha beta gamma delta", false);
    wrapped_fixture.view.refresh();
    const narrow = ui.Rect.fromFloats(0, 0, 20, 8);
    try wrapped_fixture.view.render(narrow, true, .{ .show_header = false });
    try wrapped_fixture.window.paintFrame();
    // Two wrapped content rows, the row gap, and the commit button.
    try testing.expectEqual(@as(usize, 4), wrapped_fixture.view.input_rows);
    const wrapped_second = try rowText(allocator, &wrapped_fixture.window, 1);
    defer allocator.free(wrapped_second);
    try testing.expect(std.mem.indexOf(u8, wrapped_second, "gamma") != null);

    // `scm.inputMinLineCount` keeps empty inputs at the configured minimum.
    wrapped_fixture.view.setConfig(.{ .input_min_line_count = 3, .input_max_line_count = 4 });
    wrapped_input.setValue("", false);
    wrapped_fixture.view.refresh();
    try wrapped_fixture.view.render(narrow, true, .{ .show_header = false });
    try testing.expectEqual(@as(usize, 5), wrapped_fixture.view.input_rows);
}

test "scmView: nonzero-origin input keeps its mounted surface and caret" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const input = fixture.service.interfaces.items[0].input;
    input.setVisible(true);
    input.setPlaceholder("Message");
    view.refresh();

    const rect = ui.Rect.fromFloats(4, 3, 30, 6);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const input_row = try rowText(allocator, &fixture.window, 3);
    defer allocator.free(input_row);
    try testing.expect(std.mem.indexOf(u8, input_row, "Message") != null);

    var press = ui.MouseEvent{ .kind = .down, .x = rect.x.snap() + 7, .y = rect.y.snap(), .button = .left };
    _ = try fixture.window.dispatchMouseAt(&press);
    try testing.expect(press.target != null);
    try testing.expect(try view.handleMouse(&press, rect));
    try testing.expect(view.input_focused);
    for ("hi") |ch| {
        var event = ui.KeyEvent{ .key = .{ .char = ch } };
        try testing.expect(try view.handleKey(&event));
    }
    try testing.expectEqualStrings("hi", input.value());
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    const cursor = fixture.window.textCursor() orelse return error.TestExpectedInputCursor;
    try testing.expectEqual(rect.y.snap(), cursor.row);
    try testing.expect(cursor.col >= rect.x.snap() + 5);
}

test "scmView: cell border capabilities outline the input and commit button" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    const view = &fixture.view;
    const input = fixture.service.interfaces.items[0].input;
    input.setVisible(true);
    input.setPlaceholder("Message");
    view.refresh();

    fixture.window.border_capabilities = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect\x1b\\").?;
    fixture.window.setCellBorders(true);
    const rect = ui.Rect.fromFloats(0, 0, 40, 8);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    try std.testing.expect(!fixture.window.grid().borderSetAt(2, 0).isEmpty());
    try std.testing.expect(!fixture.window.grid().borderSetAt(2, 2).isEmpty());
}

test "scmView: action button animates sync spinner without resetting on rerender" {
    const allocator = testing.allocator;
    var button_value = try observableValueModule.observableValue(?*const scm.ActionButton, void, allocator, "test.actionButton", null, null);
    defer button_value.destroy();
    const spinning = scm.ActionButton{
        .command = .{ .id = "git.sync", .title = "$(sync~spin) Sync Changes" },
        .enabled = false,
        .secondary = &.{},
    };
    button_value.set(&spinning, null, null);
    var fixture: Fixture = undefined;
    try fixture.initWithActionButton(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.txt", .letter = 'M' },
        } },
    }, .{}, button_value.observable());
    defer fixture.deinit();
    const view = &fixture.view;
    const rect = ui.Rect.fromFloats(0, 0, 40, 4);

    try view.render(rect, true, .{ .show_header = false });
    const label = view.action_button_primary_label.?;
    const spinner = label.firstChild().?;
    try testing.expect(spinner.isSpinner());
    try testing.expectEqual(ui.SpinnerVariant.circle, spinner.spinnerVariant());
    try testing.expect(spinner.isAnimated());
    try fixture.window.paintFrame();
    var row = try rowText(allocator, &fixture.window, 0);
    try testing.expect(std.mem.indexOf(u8, row, "\u{25d0} Sync Changes") != null);

    // A sidebar repaint renders the same title again; the retained spinner node
    // and its phase survive, and ticking advances it.
    fixture.window.tickAnimations();
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    allocator.free(row);
    row = try rowText(allocator, &fixture.window, 0);
    try testing.expect(std.mem.indexOf(u8, row, "\u{25d3} Sync Changes") != null);
    try testing.expectEqual(spinner, label.firstChild().?);

    // Switching the provider title back to the static sync icon removes the
    // spinner and stops the animation.
    const idle = scm.ActionButton{
        .command = .{ .id = "git.sync", .title = "$(sync) Sync Changes" },
        .enabled = true,
        .secondary = &.{},
    };
    button_value.set(&idle, null, null);
    try view.render(rect, true, .{ .show_header = false });
    try fixture.window.paintFrame();
    allocator.free(row);
    row = try rowText(allocator, &fixture.window, 0);
    try testing.expect(std.mem.indexOf(u8, row, "\u{21bb} Sync Changes") != null);
    try testing.expect(!label.firstChild().?.isSpinner());
    try testing.expect(!fixture.window.document().hasActiveSpinnerAnimations());
    allocator.free(row);
}

test "scmView: commit without changes asks the provider" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{} },
    }, .{});
    defer fixture.deinit();
    const input = fixture.service.interfaces.items[0].input;
    input.setVisible(true);
    input.setValue("message", false);
    fixture.view.refresh();
    try testing.expect(fixture.view.commitInput());
    try testing.expectEqual(@as(usize, 1), fixture.host.committed);
    try testing.expectEqualStrings("message", fixture.host.last_commit.?);
    try testing.expectEqualStrings("message", input.value());
}

// Port the upstream ViewMode/SortKey actions here. Their existing terminal
// palette labels, categories and visibility are preserved during extraction;
// the full upstream f1/toggled/precondition metadata is not yet ported.
const viewAction = @import("../../../browser/parts/views/viewPane.zig").viewAction;
pub const view_actions = [_]@import("../../../../platform/actions/common/actions.zig").Action2{
    viewAction(SCMViewPane, .registered, .{ .id = SET_LIST_VIEW_MODE_ACTION_ID, .title = "View as List", .category = "Source Control" }, true, SCMViewPane.setViewMode, .{@as(scm.ViewMode, .list)}),
    viewAction(SCMViewPane, .registered, .{ .id = SET_TREE_VIEW_MODE_ACTION_ID, .title = "View as Tree", .category = "Source Control" }, true, SCMViewPane.setViewMode, .{@as(scm.ViewMode, .tree)}),
    viewAction(SCMViewPane, .registered, .{ .id = SET_SORT_BY_NAME_ACTION_ID, .title = "Sort Changes by Name", .category = "Source Control" }, true, SCMViewPane.setViewSortKey, .{@as(ViewSortKey, .name)}),
    viewAction(SCMViewPane, .registered, .{ .id = SET_SORT_BY_PATH_ACTION_ID, .title = "Sort Changes by Path", .category = "Source Control" }, true, SCMViewPane.setViewSortKey, .{@as(ViewSortKey, .path)}),
    viewAction(SCMViewPane, .registered, .{ .id = SET_SORT_BY_STATUS_ACTION_ID, .title = "Sort Changes by Status", .category = "Source Control" }, true, SCMViewPane.setViewSortKey, .{@as(ViewSortKey, .status)}),
};

pub const changes_menu_action = @import("../../../browser/parts/sidebar/sidebarPart.zig").viewMenuAction(CHANGES_MENU_ACTION_ID, "Changes More Actions", "changes");

test "scmView: scm.compactFolders observable refreshes the tree" {
    const allocator = testing.allocator;
    const configuration = @import("../../../../platform/configuration/common/configuration.zig");
    const ConfigService = struct {
        value: configuration.Value = .{ .bool = true },
        change: Emitter(configuration.Change),
        fn get(context: *anyopaque, _: []const u8) ?*const configuration.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            return &self.value;
        }
        fn interface(self: *@This()) configuration.IConfigurationService {
            return .{
                .context = self,
                .get_value = get,
                .on_did_change_configuration = &self.change,
            };
        }
    };

    var config = ConfigService{ .change = .init(allocator) };
    defer config.change.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "src/a.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{ .default_view_mode = .tree, .compact_folders = true });
    defer fixture.deinit();

    try fixture.view.setConfiguration(config.interface());
    try testing.expect(fixture.view.config.compact_folders);

    config.value = .{ .bool = false };
    try config.change.fire(.{ .source = .USER, .keys = &.{"scm.compactFolders"} });
    try testing.expect(!fixture.view.config.compact_folders);
}

test "scmView: selectAll exposes a multi-selection through the list service" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, &.{
        .{ .id = "working", .label = "Changes", .resources = &.{
            .{ .relative = "a.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "b.zig", .letter = 'M', .tooltip = "Modified" },
            .{ .relative = "c.zig", .letter = 'M', .tooltip = "Modified" },
        } },
    }, .{});
    defer fixture.deinit();
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    try fixture.view.registerList(&lists);
    fixture.view.setPaneFocused(true);
    const widget = lists.lastFocusedList().?;
    try testing.expect(widget.multiple_selection_support);
    try testing.expect(widget.select_all != null);

    widget.select_all.?(widget.context);
    try testing.expect(lists.hasMultiSelection());
    try testing.expectEqual(fixture.view.rows.items.len, lists.selectionCount());
    try testing.expectEqual(fixture.view.rows.items.len, widget.selection_indices.?(widget.context).len);

    lists.clearSelection();
    try testing.expectEqual(@as(usize, 0), lists.selectionCount());
}
