//! Terminal Explorer view over the ported list/tree layer.
//!
//! This replaces the ad-hoc visible-row painting with a `CompressibleObjectTree`
//! backed by `CompressedObjectTreeModel(*ExplorerItem)`: virtualization,
//! selection, focus, keyboard/mouse scrolling, collapse state and
//! `explorer.compactFolders` come from the ported base tree views. The portable
//! Explorer model, ignore filtering and lazy directory resolution are shared
//! with the upstream-shaped `FilesFilter` in
//! `vs/workbench/contrib/files/browser/views/explorerViewer.zig`.
//!
//! Sticky scroll comes from the tree view: ancestor folders pin above the list
//! and `workbench.tree.enableStickyScroll` / `stickyScrollMaxItemCount` are
//! read at construction. The sticky rows reuse the Explorer row renderer, so
//! they keep twisties, Nerd Font icons, compressed labels and indentation.
//!
//! Context menu: `ExplorerView.onContextMenu` is wired to the tree's
//! right-click and Shift+F10 (the terminal has key_down only and no
//! ContextMenu key). It selects unselected targets, preserves multi-selection,
//! ignores editable inline inputs, clears focus on background right-click,
//! updates the resource/explorer context keys and shows `MenuId.ExplorerContext`
//! with the same `arg`/action-context data as upstream. Terminal adaptations:
//! per-segment compressed folder navigation controllers are not ported, so a
//! compressed row's menu target is its final element; the context menu paints
//! through the shared `ui.ContextMenu` overlay. Reveal in OS and the web-only
//! Download/Upload entries belong to unported native/web contributions.
//!
//! File change events arrive as `file:` URIs while the Explorer model stores
//! canonical native paths. `recordFileChanges` converts them with
//! `FileChangesEvent.nativeFileChanges` before running the upstream
//! `ExplorerService` affect checks and debounced refresh.

const ViewBody = @import("../../../../../base/browser/ui/viewBody.zig").ViewBody;
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const explorer = @import("../../common/explorerModel.zig");
const workspace_context = @import("../../../../services/workspaces/common/workspaceContextService.zig");
const configuration_mod = @import("../../../../services/configuration/browser/configurationService.zig");
const explorer_viewer = @import("./explorerViewer.zig");
const async_tree = @import("../../../../../base/browser/ui/tree/asyncDataTree.zig");
const list = @import("../../../../../base/browser/ui/list/list.zig");
const tree = @import("../../../../../base/browser/ui/tree/tree.zig");
const abstract_tree = @import("../../../../../base/browser/ui/tree/abstractTree.zig");
const file_icon = @import("../../../../services/themes/browser/fileIconThemeData.zig");
const explorer_css = @import("../media/explorerviewlet_css.zig");
const tree_css = @import("../../../../../base/browser/ui/tree/media/tree_css.zig");
const workbench_views = @import("../../../../common/views.zig");
const inline_edit_mod = @import("../../../../browser/parts/views/inlineEditInputBox.zig");
const InlineEditInputBox = inline_edit_mod.InlineEditInputBox;
const severity_mod = @import("../../../../../base/common/severity.zig");
const async_mod = @import("../../../../../base/common/async.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const host_mod = @import("../../../../services/host/browser/host.zig");

const ExplorerItem = explorer.ExplorerItem;
const ExplorerModel = explorer.ExplorerModel;
const ExplorerInput = explorer.ExplorerInput;
const FilesFilter = explorer_viewer.FilesFilter;
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const ConfigurationService = configuration_mod.ConfigurationService;
const AsyncTree = async_tree.CompressibleAsyncDataTree(ExplorerInput, *ExplorerItem);
const AsyncNode = AsyncTree.Node;

const theme_colors_mod = @import("../../../../browser/themeColors.zig");

const header_fg = ui.Color{ .r = 200, .g = 200, .b = 200 };
const header_bg = ui.Color{ .r = 38, .g = 38, .b = 42 };

const domFileForeground = ui.Color{ .r = 190, .g = 190, .b = 190 };

fn sidebarBackgroundColor(palette: ?*const theme_colors_mod.ThemeColors) ui.Color {
    return if (palette) |theme| theme.color("sideBar.background", .{ 30, 30, 33 }) else .{ .r = 30, .g = 30, .b = 33 };
}

/// Background for pinned sticky rows. Upstream's `sideBarStickyScroll
/// .background` defaults to the side bar background, so fall back to the
/// section-header tint (and finally a derived shade) when the theme does not
/// separate the two. This keeps the pinned rows visible on terminals without
/// cell-border support, where the bottom border cannot be drawn.
fn stickyRowBackground(palette: ?*const theme_colors_mod.ThemeColors) ui.Color {
    const theme = palette orelse return .{ .r = 42, .g = 45, .b = 46 };
    const side_bar = theme.color("sideBar.background", .{ 30, 30, 33 });
    const sticky = theme.colorOr("sideBarStickyScroll.background", side_bar);
    if (!colorsEqual(sticky, side_bar)) return sticky;
    const section_header = theme.colorOr("sideBarSectionHeader.background", .{ .r = 38, .g = 38, .b = 42 });
    if (!colorsEqual(section_header, side_bar)) return section_header;
    return shiftColor(side_bar, 12);
}

/// Upstream registers `sideBarStickyScroll.border` with a null default, so the
/// sticky widget has no separator unless the active theme defines one. A null
/// return means "draw nothing": no cell border and no underline fallback.
fn stickyScrollBorderColor(palette: ?*const theme_colors_mod.ThemeColors) ?ui.Color {
    const theme = palette orelse return null;
    const raw = theme.rawColor("sideBarStickyScroll.border") orelse return null;
    return theme.compositeColor(raw);
}

fn colorsEqual(a: ui.Color, b: ui.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

/// Lightens dark colors and darkens light colors so the derived sticky
/// background always differs from the side bar background.
fn shiftColor(color: ui.Color, amount: i16) ui.Color {
    const luminance = @divTrunc(@as(i32, color.r) * 299 + @as(i32, color.g) * 587 + @as(i32, color.b) * 114, 1000);
    const delta: i32 = if (luminance < 128) amount else -amount;
    return .{
        .r = @intCast(std.math.clamp(@as(i32, color.r) + delta, 0, 255)),
        .g = @intCast(std.math.clamp(@as(i32, color.g) + delta, 0, 255)),
        .b = @intCast(std.math.clamp(@as(i32, color.b) + delta, 0, 255)),
    };
}

pub const Action = union(enum) {
    none,
    handled,
    open: []const u8,
};

/// Terminal view options. The side bar part owns the title area, so the
/// workbench renders the content without the view's own section header.
pub const RenderOptions = struct {
    show_header: bool = true,
    /// The terminal accepted the cell-border protocol. Sticky rows then get a
    /// bottom border as a cell attribute (no extra row); otherwise the row
    /// background alone distinguishes them.
    cell_borders: bool = false,
};

const list_service = @import("../../../../../platform/list/browser/listService.zig");
const SignalSubscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const IConfigurationService = @import("../../../../../platform/configuration/common/configuration.zig").IConfigurationService;
const IEditorService = @import("../../../../services/editor/common/editorService.zig").IEditorService;
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const file_system = @import("../../../../../platform/files/common/files.zig");
const files_configuration_mod = @import("../../../../services/filesConfiguration/common/filesConfigurationService.zig");
const menu_service_mod = @import("../../../../../platform/actions/common/menuService.zig");
const context_menus = @import("../../../../../platform/contextview/browser/contextMenuService.zig");
const editor_resolver_mod = @import("../../../../services/editor/common/editorResolverService.zig");
const clipboard_mod = @import("../../../../../platform/clipboard/common/clipboardService.zig");
const std_uri = @import("../../../../../base/common/stdUri.zig");
const context_keys_common = @import("../../../../common/contextkeys.zig");
const actions_mod = @import("../../../../../platform/actions/common/actions.zig");
const path_separators = if (std.fs.path.sep == '/') "/" else "/\\";

/// Explorer resource context keys bound by `ExplorerView` upstream.
/// `foldersViewVisible` is driven by the view container; the remaining keys
/// follow the selected/focused Explorer item.
pub const ExplorerContextKeys = struct {
    folders_view_visible: contextkey.IContextKey,
    resource_is_folder: contextkey.IContextKey,
    resource_is_root: contextkey.IContextKey,
    resource_readonly: contextkey.IContextKey,
    resource_parent_readonly: contextkey.IContextKey,
    resource_moveable_to_trash: contextkey.IContextKey,
    resource_available_editor_ids: contextkey.IContextKey,
    resource_cut: contextkey.IContextKey,
    file_copied: contextkey.IContextKey,
    resource_selected_for_compare: contextkey.IContextKey,
    resource: contextkey.IContextKey,
    resource_scheme: contextkey.IContextKey,
    resource_filename: contextkey.IContextKey,
    resource_dirname: contextkey.IContextKey,
    resource_path: contextkey.IContextKey,
    resource_extname: contextkey.IContextKey,
    has_resource: contextkey.IContextKey,
    is_file_system_resource: contextkey.IContextKey,

    pub fn create(service: contextkey.IContextKeyService) !ExplorerContextKeys {
        return .{
            .folders_view_visible = try service.createKey("foldersViewVisible", .{ .boolean = false }),
            .resource_is_folder = try service.createKey("explorerResourceIsFolder", .{ .boolean = false }),
            .resource_is_root = try service.createKey("explorerResourceIsRoot", .{ .boolean = false }),
            .resource_readonly = try service.createKey("explorerResourceReadonly", .{ .boolean = false }),
            .resource_parent_readonly = try service.createKey("explorerResourceParentReadonly", .{ .boolean = false }),
            .resource_moveable_to_trash = try service.createKey("explorerResourceMoveableToTrash", .{ .boolean = false }),
            .resource_available_editor_ids = try service.createKey("explorerResourceAvailableEditorIds", .{ .string = "" }),
            .resource_cut = try service.createKey("explorerResourceCut", .{ .boolean = false }),
            .file_copied = try service.createKey("fileCopied", .{ .boolean = false }),
            .resource_selected_for_compare = try service.createKey("resourceSelectedForCompare", .{ .boolean = false }),
            .resource = try service.createKey("resource", null),
            .resource_scheme = try service.createKey("resourceScheme", null),
            .resource_filename = try service.createKey("resourceFilename", null),
            .resource_dirname = try service.createKey("resourceDirname", null),
            .resource_path = try service.createKey("resourcePath", null),
            .resource_extname = try service.createKey("resourceExtname", null),
            .has_resource = try service.createKey("resourceSet", .{ .boolean = false }),
            .is_file_system_resource = try service.createKey("isFileSystemResource", .{ .boolean = false }),
        };
    }

    pub fn reset(self: *ExplorerContextKeys) void {
        inline for (@typeInfo(ExplorerContextKeys).@"struct".field_names) |field| {
            @field(self, field).reset();
        }
    }
};

pub const EditableState = struct {
    stat: *ExplorerItem,
    data: workbench_views.IEditableData,
};

/// Port of the compressed navigation controller surface `getContext` reads
/// upstream. Terminal compressed rows currently expose their final element,
/// but the portable helper keeps the exact upstream controller rules so
/// future per-segment navigation plugs in without changing this contract.
pub const CompressedNavigationController = struct {
    current: *ExplorerItem,
    items: []const *ExplorerItem,
};

pub const CompressedNavigationControllerProvider = struct {
    context: *anyopaque,
    get: *const fn (*anyopaque, *ExplorerItem) ?[]const CompressedNavigationController,
};

/// Port of `getContext` from `explorerView.ts`.
pub fn computeContext(
    allocator: Allocator,
    focus: []const *ExplorerItem,
    selection: []const *ExplorerItem,
    respect_multi_selection: bool,
    controllers: ?CompressedNavigationControllerProvider,
) ![]*ExplorerItem {
    var focused: ?*ExplorerItem = if (focus.len > 0) focus[0] else null;
    if (respect_multi_selection and selection.len > 1) focused = null;

    var focused_controller: ?*const CompressedNavigationController = null;
    if (focused) |item| {
        if (controllers) |provider| {
            if (provider.get(provider.context, item)) |controllers_list| {
                if (controllers_list.len > 0) {
                    focused_controller = &controllers_list[0];
                    focused = controllers_list[0].current;
                }
            }
        }
    }

    var selected: std.ArrayList(*ExplorerItem) = .empty;
    errdefer selected.deinit(allocator);
    for (selection) |stat| {
        var controller: ?*const CompressedNavigationController = null;
        if (controllers) |provider| {
            if (provider.get(provider.context, stat)) |controllers_list| {
                if (controllers_list.len > 0) controller = &controllers_list[0];
            }
        }
        if (controller != null and focused != null and controller == focused_controller) {
            if (focused.? == stat) try selected.append(allocator, stat);
            continue;
        }
        if (controller) |info| {
            try selected.appendSlice(allocator, info.items);
        } else {
            try selected.append(allocator, stat);
        }
    }

    if (focused == null) {
        if (respect_multi_selection) return selected.toOwnedSlice(allocator);
        selected.deinit(allocator);
        return allocator.alloc(*ExplorerItem, 0);
    }
    if (respect_multi_selection and std.mem.indexOfScalar(*ExplorerItem, selected.items, focused.?) != null) {
        return selected.toOwnedSlice(allocator);
    }
    selected.deinit(allocator);
    const result = try allocator.alloc(*ExplorerItem, 1);
    result[0] = focused.?;
    return result;
}

pub const getContext = computeContext;

/// Context object carried by an Explorer context menu. It mirrors the
/// delegate's `menuActionOptions` and `getActionsContext` payload while
/// supplying menu `when` evaluation with the live selection keys the scoped
/// tree service owns.
pub const ExplorerContextMenu = struct {
    sidebar: *Sidebar,
    target: ?*ExplorerItem = null,
    arg_resource: []const u8 = "",
    action_resources: []const std.Uri = &.{},
    selection_count: usize = 0,

    fn getValue(context: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
        const self: *ExplorerContextMenu = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, key, "listDoubleSelection")) return .{ .boolean = self.selection_count == 2 };
        if (std.mem.eql(u8, key, "listMultiSelection")) return .{ .boolean = self.selection_count > 1 };
        const service = self.sidebar.context_key_service orelse return .undefined_value;
        return service.getContextKeyValue(key);
    }

    fn run(_: *ExplorerContextMenu, _: []const u8) !void {}
};

pub const Sidebar = struct {
    pub const ID = "explorer";
    /// Upstream `ExplorerService.EXPLORER_FILE_CHANGES_REACT_DELAY`.
    const explorer_file_changes_react_delay_ms: i64 = 500;
    const FileChangesScheduler = async_mod.RunOnceScheduler(*Sidebar);
    allocator: Allocator,
    io: Io,
    model: *ExplorerModel,
    files_filter: FilesFilter,
    theme_service: ?*@import("../../../../services/themes/browser/workbenchThemeService.zig").ThemeService = null,
    data_source: explorer_viewer.ExplorerDataSource,
    tree: *AsyncTree,
    list_focus: list_service.ListFocus,
    resource_navigator: ?*list_service.ListResourceNavigator(*ExplorerItem) = null,
    list_editors: ?*const IEditorService = null,
    editor_listener: ?SignalSubscription = null,
    reveal_configuration: ?IConfigurationService = null,
    compression_enabled: bool = true,
    sort_order: explorer.SortOrder = .FilesFirst,
    show_roots: bool = false,
    last_rect: ui.Rect = .{},
    /// Visible tree rows mount inside a ScrollView in this body.
    list_body: ViewBody = .{},
    header_body: ViewBody = .{},
    /// Rows above the tree: one while the view paints its own section header,
    /// zero when the side bar part paints the title.
    header_rows: usize = 1,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    color_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    /// Cells per tree depth. Terminal unit for upstream's `workbench.tree.indent`
    /// pixels setting.
    indent_cells: usize = 2,
    render_indent_guides: abstract_tree.RenderIndentGuides = .on_hover,
    /// Set from `RenderOptions` for the current frame; controls whether a
    /// themed sticky border uses the terminal cell-border protocol.
    cell_borders: bool = false,
    /// Pending `explorer.autoReveal` target. The async tree loads ancestors on
    /// demand; the children-resolved callback resumes the walk.
    pending_reveal: ?[]u8 = null,
    context_keys: ?ExplorerContextKeys = null,
    files_configuration: ?*files_configuration_mod.FilesConfigurationService = null,
    file_service: ?*const file_system.IFileService = null,
    menus: ?*menu_service_mod.MenuService = null,
    context_menu: ?context_menus.IContextMenuService = null,
    context_key_service: ?contextkey.IContextKeyService = null,
    editor_resolver: ?editor_resolver_mod.IEditorResolverService = null,
    clipboard_service: ?clipboard_mod.IClipboardService = null,
    /// Cut items are dimmed like upstream `ExplorerService.cutItems`; paths
    /// are owned snapshots since model items can be replaced by refreshes.
    cut_paths: std.ArrayList([]u8) = .empty,
    copied_resources: std.ArrayList([]u8) = .empty,
    paste_should_move: bool = false,
    compare_resource: ?[]u8 = null,
    readonly_listener: ?SignalSubscription = null,
    file_changes_listener: ?SignalSubscription = null,
    /// File changes are collected and debounced like upstream
    /// `ExplorerService.fileChangeEvents` / `onFileChangesScheduler`.
    file_change_events: std.ArrayList(file_system.FileChangesEvent) = .empty,
    file_changes_scheduler: FileChangesScheduler = undefined,
    /// Old model items stay alive while a refresh's async listing is pending
    /// and the tree still references them. They are destroyed once the tree
    /// has no pending refresh and no inline edit holds one.
    retired_items: std.ArrayList(*ExplorerItem) = .empty,
    /// Port of `ExplorerService.editable`: one item is editable at a time.
    editable: ?EditableState = null,
    /// Bumped whenever a new editable payload is installed so row templates
    /// rebuild their inline input exactly when the editing transaction changes.
    editable_generation: u64 = 0,
    /// Set after the inline input finishes so a frame rendered before
    /// `on_finish` clears the editable state does not recreate the input.
    edit_finished: bool = false,
    active_inline_edit: ?*InlineEditInputBox = null,
    edit_message_node: ?*ui.Node = null,
    rendering_body: bool = false,
    disposing: bool = false,
    host_service: ?host_mod.IHostService = null,
    host_focus_listener: ?SignalSubscription = null,
    should_refresh_after_editing: bool = false,

    /// Test/standalone entry point: uses the caller's Io for both the model and
    /// the async listing jobs.
    pub fn init(
        allocator: Allocator,
        io: Io,
        context: *WorkspaceContextService,
        configuration: *ConfigurationService,
    ) !*Sidebar {
        return initWithAsyncIo(allocator, io, io, context, configuration.interface(), null);
    }

    pub fn initWithAsyncIo(
        allocator: Allocator,
        io: Io,
        async_io: Io,
        context: *WorkspaceContextService,
        configuration: IConfigurationService,
        window: ?*@import("../../../../../base/common/windowDispatch.zig").Queue,
    ) !*Sidebar {
        const self = try allocator.create(Sidebar);
        errdefer allocator.destroy(self);

        const explorer_model = try ExplorerModel.init(allocator, io, context);
        errdefer explorer_model.deinit();

        const compression_enabled = readCompactFolders(configuration, explorer_model);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .model = explorer_model,
            .files_filter = FilesFilter.init(allocator, io, configuration),
            .data_source = undefined,
            .tree = undefined,
            .list_focus = .init(allocator),
            .compression_enabled = compression_enabled,
            .sort_order = readSortOrder(configuration, explorer_model),
            .file_changes_scheduler = undefined,
        };
        self.file_changes_scheduler = FileChangesScheduler.init(
            self,
            onFileChangesDue,
            explorer_file_changes_react_delay_ms,
        );
        if (window) |queue| self.file_changes_scheduler.attachWindow(queue);
        errdefer self.file_changes_scheduler.cancel();
        errdefer self.files_filter.deinit();
        self.files_filter.editable_predicate = .{ .context = self, .is_editable = isItemEditable };
        try self.files_filter.attachConfiguration();
        errdefer self.list_focus.deinit();

        self.show_roots = context.getWorkbenchState() != .FOLDER or self.model.roots.items.len != 1;
        const tree_settings = list_service.WorkbenchTreeSettings.read(configuration);
        self.indent_cells = tree_settings.indent;
        self.render_indent_guides = tree_settings.render_indent_guides;
        self.reveal_configuration = configuration;
        self.data_source = explorer_viewer.ExplorerDataSource.init(
            allocator,
            async_io,
            &self.files_filter,
            self.sort_order,
        );
        self.data_source.delivery = .{ .queue = window, .context = self, .run = onChildrenResolved, .progress = true };
        self.tree = try AsyncTree.init(allocator, "explorer", self.data_source.interface(), .{
            .compression_enabled = compression_enabled,
            .auto_expand_compressed_children = true,
            .indent = self.indent_cells,
            .render_indent_guides = self.render_indent_guides,
            .expand_only_on_twistie_click = tree_settings.expand_only_on_twistie_click,
            .enable_sticky_scroll = tree_settings.enable_sticky_scroll,
            .sticky_scroll_max_item_count = readStickyScrollMaxItemCount(configuration),
        });
        self.tree.setIdentityProvider(.{ .context = @ptrCast(self), .get_id = treeItemId });
        self.tree.setDomRenderer(explorerDomRenderer(self));
        self.tree.tree.view.setFindLabelProvider(self, treeFindLabel);
        errdefer {
            self.tree.deinit();
            self.data_source.delivery.schedule(null);
        }
        self.tree.setCompressionDelegate(.{
            .context = @ptrCast(self),
            .is_incompressible = isIncompressibleItem,
        });
        self.tree.setCollapseByDefault(.{
            .context = @ptrCast(self),
            .callback = collapseByDefault,
        });
        try self.tree.setFilter(.{
            .context = &self.files_filter,
            .filter = filterItem,
        });

        const input: ExplorerInput = if (self.show_roots or self.model.roots.items.len != 1)
            .{ .roots = self.model.roots.items }
        else
            .{ .folder = self.model.roots.items[0] };
        _ = try self.tree.setInput(input);
        if (self.show_roots) {
            const expand_count = @min(self.model.roots.items.len, 5);
            for (self.model.roots.items[0..expand_count]) |root| {
                _ = self.tree.expand(root, false);
            }
        }
        return self;
    }

    pub fn deinit(self: *Sidebar) void {
        self.disposing = true;
        if (self.editable) |editing| {
            self.editable = null;
            self.edit_finished = false;
            editing.data.on_finish(editing.data.context, "", false);
        }
        self.files_filter.editable_predicate = null;
        if (self.file_changes_listener) |listener| listener.dispose();
        self.file_changes_listener = null;
        if (self.host_focus_listener) |listener| listener.dispose();
        self.host_focus_listener = null;
        self.file_changes_scheduler.cancel();
        if (self.color_listener) |listener| listener.dispose();
        if (self.editor_listener) |listener| listener.dispose();
        if (self.readonly_listener) |listener| listener.dispose();
        if (self.resource_navigator) |navigator| navigator.dispose();
        self.resource_navigator = null;
        self.list_focus.deinit();
        self.cancelLoad();
        if (self.pending_reveal) |path| self.allocator.free(path);
        self.tree.deinit();
        self.clearRetiredItems();
        self.list_body.deinit();
        self.header_body.deinit();
        self.data_source.delivery.schedule(null);
        self.freeQueuedFileChanges();
        self.files_filter.deinit();
        self.model.deinit();
        self.active_inline_edit = null;
        self.freePathList(&self.cut_paths);
        self.freePathList(&self.copied_resources);
        if (self.compare_resource) |resource| self.allocator.free(resource);
        self.compare_resource = null;
        self.allocator.destroy(self);
    }

    fn freePathList(self: *Sidebar, paths: *std.ArrayList([]u8)) void {
        for (paths.items) |path| self.allocator.free(path);
        paths.deinit(self.allocator);
        paths.* = .empty;
    }

    fn isItemEditable(context: *anyopaque, item: *ExplorerItem) bool {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.getEditableData(item) != null;
    }

    pub fn setEditable(self: *Sidebar, stat: *ExplorerItem, data: ?workbench_views.IEditableData) !void {
        if (self.disposing) {
            if (data == null) {
                self.editable = null;
                self.edit_finished = false;
            }
            return;
        }
        if (data) |value| {
            self.editable = .{ .stat = stat, .data = value };
            self.editable_generation +%= 1;
            self.edit_finished = false;
            self.file_changes_scheduler.cancel();
        } else {
            self.editable = null;
            self.edit_finished = false;
        }
        const is_editing = self.isEditable(stat);
        try self.viewSetEditable(stat, is_editing);
        if (self.editable == null) {
            if (self.should_refresh_after_editing) {
                self.should_refresh_after_editing = false;
                self.refresh(false) catch {};
            }
            if (self.file_change_events.items.len != 0 and !self.file_changes_scheduler.isScheduled()) {
                self.scheduleFileChanges();
            }
            self.maybeClearRetiredItems();
        }
    }

    pub fn getEditable(self: *const Sidebar) ?EditableState {
        return self.editable;
    }

    pub fn getEditableData(self: *const Sidebar, stat: *ExplorerItem) ?workbench_views.IEditableData {
        const editing = self.editable orelse return null;
        return if (editing.stat == stat) editing.data else null;
    }

    /// Upstream `isEditable(stat)` treats an omitted item as "any item is being
    /// edited"; Zig callers pass `null` for that form.
    pub fn isEditable(self: *const Sidebar, stat: ?*ExplorerItem) bool {
        const editing = self.editable orelse return false;
        if (stat) |item| return editing.stat == item;
        return true;
    }

    pub fn activeInlineEdit(self: *const Sidebar) ?*InlineEditInputBox {
        return self.active_inline_edit;
    }

    fn viewSetEditable(self: *Sidebar, stat: *ExplorerItem, is_editing: bool) !void {
        const parent = stat.parent;
        if (is_editing) {
            self.horizontalScrollingEditing();
            if (parent) |folder| self.expandFolderForEditing(folder);
            self.refreshEditingParent(parent) catch {};
            self.revealEditingItem(stat);
            self.rerenderBody();
        } else {
            self.restoreHorizontalScrollingEditing();
            self.refreshEditingParent(parent) catch {};
            self.rerenderBody();
            self.focusTreeDom();
        }
    }

    fn horizontalScrollingEditing(self: *Sidebar) void {
        _ = self;
        // The terminal tree does not paint horizontal overflow rows; the
        // upstream option toggle (`insert`/`remove('highlight')`) has no DOM
        // class counterpart. Editing keeps the tree visible on the same path.
    }

    fn restoreHorizontalScrollingEditing(self: *Sidebar) void {
        _ = self;
    }

    fn expandFolderForEditing(self: *Sidebar, folder: *ExplorerItem) void {
        if (!self.show_roots and folder.parent == null) return;
        if (!self.tree.hasNode(folder)) return;
        if (self.tree.isCollapsed(folder)) {
            _ = self.tree.expand(folder, false);
        }
    }

    fn refreshEditingParent(self: *Sidebar, parent: ?*ExplorerItem) !void {
        if (parent) |folder| {
            self.updateTreeForParent(folder);
        } else {
            _ = try self.tree.updateChildren(null, false, true);
        }
        self.updateContextKeys();
    }

    fn revealEditingItem(self: *Sidebar, stat: *ExplorerItem) void {
        if (self.editingRowIndex(stat)) |index| {
            self.tree.tree.view.widget.view.revealAt(index, 0);
        }
    }

    fn editingRowIndex(self: *Sidebar, stat: *ExplorerItem) ?usize {
        for (0..self.count()) |index| {
            const row = self.tree.renderedRow(index) orelse continue;
            for (row.elements) |node| {
                if (node.element == stat) return index;
            }
        }
        return null;
    }

    fn rerenderBody(self: *Sidebar) void {
        if (self.disposing) return;
        if (self.list_body.element == null) return;
        const rect = self.last_rect;
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height <= self.header_rows) return;
        const x = rect.x.snap();
        const y = rect.y.snap() + self.header_rows;
        self.renderDomBody(x, y, width, height - self.header_rows) catch return;
        if (self.list_body.element) |body| {
            if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
        }
    }

    fn focusTreeDom(self: *Sidebar) void {
        const host = if (self.tree.tree.view.widget.view.dom_host) |*mounted| mounted else return;
        var node: ?*ui.Node = host.parent;
        while (node) |candidate| : (node = candidate.parent) {
            if (candidate.isFocusableFlag()) {
                _ = candidate.focus();
                return;
            }
        }
        if (host.doc.root) |root| _ = root.focus();
    }

    fn inlineEditHasFocus(self: *const Sidebar) bool {
        const edit = self.active_inline_edit orelse return false;
        const node = edit.inputElement() orelse return false;
        return node.ownerDocument().focusedElement() == node;
    }

    /// Enables async interactive expansion. Initialization already starts with
    /// the workbench Io; this remains for callers that install it later.
    pub fn setAsyncIo(self: *Sidebar, io: Io) void {
        self.data_source.io = io;
    }

    fn treeItemId(_: *anyopaque, item: *ExplorerItem) []const u8 {
        return item.resource;
    }

    /// Port of `ExplorerService.onDidFilesChange`: collect the event and
    /// debounce a model/tree refresh. Editing cancels the scheduler and
    /// replays queued changes when editing ends.
    fn onDidFilesChange(event: file_system.FileChangesEvent, self: *Sidebar) !void {
        if (self.disposing) return;
        const added = try self.recordFileChanges(event);
        if (!added) return;
        if (self.editable != null) return;
        if (!self.file_changes_scheduler.isScheduled()) self.scheduleFileChanges();
    }

    fn scheduleFileChanges(self: *Sidebar) void {
        self.file_changes_scheduler.schedule(time_compat.milliTimestamp(self.io), null);
    }

    fn recordFileChanges(self: *Sidebar, event: file_system.FileChangesEvent) !bool {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const native = try event.nativeFileChanges(scratch.allocator());
        if (native.len == 0) return false;

        const changes = try self.allocator.alloc(file_system.FileChange, native.len);
        var initialized: usize = 0;
        errdefer {
            for (changes[0..initialized]) |change| self.allocator.free(change.resource);
            self.allocator.free(changes);
        }
        for (native, 0..) |change, index| {
            const resource = try self.allocator.dupe(u8, change.resource);
            changes[index] = .{ .type = change.type, .resource = resource, .cId = change.cId };
            initialized += 1;
        }
        var owned = file_system.FileChangesEvent.init(self.allocator, changes, event.ignore_path_casing) catch |err| {
            for (changes[0..initialized]) |change| self.allocator.free(change.resource);
            self.allocator.free(changes);
            return err;
        };
        self.allocator.free(changes);
        self.file_change_events.append(self.allocator, owned) catch |err| {
            self.freeFileChangeEvent(&owned);
            return err;
        };
        return true;
    }

    fn freeFileChangeEvent(self: *Sidebar, event: *file_system.FileChangesEvent) void {
        for (event.changes) |change| self.allocator.free(change.resource);
        event.deinit();
    }

    fn freeQueuedFileChanges(self: *Sidebar) void {
        for (self.file_change_events.items) |*event| self.freeFileChangeEvent(event);
        self.file_change_events.deinit(self.allocator);
        self.file_change_events = .empty;
    }

    fn onFileChangesDue(self: *Sidebar) void {
        var events = self.file_change_events;
        self.file_change_events = .empty;
        defer {
            for (events.items) |*event| self.freeFileChangeEvent(event);
            events.deinit(self.allocator);
        }
        self.processFileChanges(events.items) catch {};
        self.maybeClearRetiredItems();
    }

    /// Port of the `ExplorerService.onFileChangesScheduler` callback.
    fn processFileChanges(self: *Sidebar, events: []const file_system.FileChangesEvent) !void {
        const types: []const file_system.FileChangeType = if (self.sort_order == .Modified)
            &.{ .DELETED, .UPDATED }
        else
            &.{.DELETED};

        var should_refresh = false;
        for (self.model.roots.items) |root| {
            if (self.doesFileEventAffect(root, events, types)) {
                should_refresh = true;
                break;
            }
        }
        if (!should_refresh) {
            for (events) |event| {
                for (event.raw_added) |resource| {
                    for (self.model.roots.items) |root| {
                        if (file_system.pathEqual(root.resource, resource, explorer.ignore_path_case)) {
                            should_refresh = true;
                            break;
                        }
                    }
                    if (should_refresh) break;
                    const parent_path = std.fs.path.dirname(resource) orelse continue;
                    const parent = self.model.findClosest(parent_path) orelse continue;
                    if (parent.getChild(std.fs.path.basename(resource)) == null) {
                        should_refresh = true;
                        break;
                    }
                }
                if (should_refresh) break;
            }
        }
        if (should_refresh) try self.refresh(false);
    }

    fn doesFileEventAffect(
        self: *Sidebar,
        item: *ExplorerItem,
        events: []const file_system.FileChangesEvent,
        types: []const file_system.FileChangeType,
    ) bool {
        for (item.children.items) |child| {
            var is_affected = false;
            for (events) |*event| {
                if (event.contains(child.resource, types)) {
                    is_affected = true;
                    break;
                }
            }
            if (!is_affected and !(child.is_directory and child.is_directory_resolved and self.eventsAffect(events, child.resource, types))) {
                continue;
            }
            if (!self.isItemVisible(child)) continue;
            if (is_affected or self.doesFileEventAffect(child, events, types)) return true;
        }
        return false;
    }

    fn eventsAffect(
        _: *Sidebar,
        events: []const file_system.FileChangesEvent,
        resource: []const u8,
        types: []const file_system.FileChangeType,
    ) bool {
        for (events) |*event| {
            if (event.affects(resource, types)) return true;
        }
        return false;
    }

    fn isItemVisible(self: *Sidebar, item: *ExplorerItem) bool {
        return self.files_filter.filter(item, .visible);
    }

    /// Port of `ExplorerService.refresh`: forget the model roots' children and
    /// refresh the whole tree. Old model items are retired until the async
    /// refresh has completed so the tree never dereferences freed items.
    pub fn refresh(self: *Sidebar, reveal: bool) !void {
        if (self.disposing) return;
        var total: usize = 0;
        for (self.model.roots.items) |root| total += root.children.items.len;
        try self.retired_items.ensureUnusedCapacity(self.allocator, total);
        for (self.model.roots.items) |root| {
            if (root.children.items.len > 0) {
                self.retired_items.appendSliceAssumeCapacity(root.children.items);
                root.children.clearRetainingCapacity();
            }
            root.is_directory_resolved = false;
        }
        _ = try self.tree.updateChildren(null, true, false);
        if (reveal) self.selectActiveFile() catch {};
        self.updateContextKeys();
        self.list_focus.notifySelectionChanged();
        self.maybeClearRetiredItems();
    }

    fn maybeClearRetiredItems(self: *Sidebar) void {
        if (self.editable != null) return;
        if (self.tree.hasPending()) return;
        self.clearRetiredItems();
    }

    fn clearRetiredItems(self: *Sidebar) void {
        for (self.retired_items.items) |item| item.destroy();
        self.retired_items.deinit(self.allocator);
        self.retired_items = .empty;
    }

    /// Port of `ExplorerService`'s host focus refresh.
    pub fn attachHostService(self: *Sidebar, host: host_mod.IHostService) !void {
        if (self.host_focus_listener) |listener| listener.dispose();
        self.host_focus_listener = null;
        self.host_service = host;
        self.host_focus_listener = try host.on_did_change_focus.listenDisposable(self, onWindowFocusChanged);
    }

    fn onWindowFocusChanged(focused: bool, self: *Sidebar) !void {
        if (!focused) return;
        if (self.editable != null) {
            self.should_refresh_after_editing = true;
        } else {
            try self.refresh(false);
        }
    }

    pub fn attachContext(
        self: *Sidebar,
        keys: ExplorerContextKeys,
        files_configuration: *files_configuration_mod.FilesConfigurationService,
        file_service: *const file_system.IFileService,
    ) !void {
        if (self.readonly_listener) |listener| listener.dispose();
        if (self.file_changes_listener) |listener| listener.dispose();
        self.file_changes_listener = null;
        self.context_keys = keys;
        self.files_configuration = files_configuration;
        self.file_service = file_service;
        self.readonly_listener = try files_configuration.on_did_change_readonly.listenSignal(self, onReadonlyChanged);
        self.file_changes_listener = try file_service.on_did_files_change.listenDisposable(self, onDidFilesChange);
        self.updateContextKeys();
    }

    pub fn attachContextMenu(
        self: *Sidebar,
        menus: *menu_service_mod.MenuService,
        context_menu: context_menus.IContextMenuService,
        context_keys: contextkey.IContextKeyService,
        editor_resolver: editor_resolver_mod.IEditorResolverService,
        clipboard: clipboard_mod.IClipboardService,
    ) void {
        self.menus = menus;
        self.context_menu = context_menu;
        self.context_key_service = context_keys;
        self.editor_resolver = editor_resolver;
        self.clipboard_service = clipboard;
    }

    fn onReadonlyChanged(self: *Sidebar) !void {
        self.updateContextKeys();
    }

    fn updateContextKeys(self: *Sidebar) void {
        const focused = self.tree.focusedElement();
        self.setContextKeys(focused);
        self.updateMoveableToTrash(focused);
    }

    /// Port of `ExplorerView.setContextKeys`: updates the resource context keys
    /// (including `ResourceContextKey`) for the selected/focused item, falling
    /// back to the last workspace root like upstream.
    pub fn setContextKeys(self: *Sidebar, stat_arg: ?*ExplorerItem) void {
        const keys = self.context_keys orelse return;
        const workspace = self.model.context.getWorkspace();
        const folders = workspace.folders.items;
        var stat = stat_arg;
        var resource_path: ?[]const u8 = null;
        if (stat) |item| {
            resource_path = item.resource;
        } else if (folders.len > 0) {
            const fallback = folders[folders.len - 1].resource;
            stat = self.model.findClosest(fallback);
            resource_path = fallback;
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        if (resource_path) |path| {
            const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
            const uri_text = std.fmt.allocPrint(a, "{f}", .{uri}) catch path;
            keys.resource.set(.{ .string = uri_text });
            keys.resource_scheme.set(.{ .string = "file" });
            keys.resource_filename.set(.{ .string = std.fs.path.basename(path) });
            keys.resource_dirname.set(.{ .string = std.fs.path.dirname(path) orelse "" });
            keys.resource_path.set(.{ .string = path });
            keys.resource_extname.set(.{ .string = context_keys_common.ResourceContextKey.extnamePath(path) });
            keys.has_resource.set(.{ .boolean = true });
            keys.is_file_system_resource.set(.{ .boolean = if (self.file_service) |file_service| file_service.hasProvider(uri) else true });
            keys.resource_available_editor_ids.set(.{ .string = self.availableEditorIds(a, path) });
        } else {
            keys.resource.set(.undefined_value);
            keys.resource_scheme.set(.undefined_value);
            keys.resource_filename.set(.undefined_value);
            keys.resource_dirname.set(.undefined_value);
            keys.resource_path.set(.undefined_value);
            keys.resource_extname.set(.undefined_value);
            keys.has_resource.set(.{ .boolean = false });
            keys.is_file_system_resource.set(.{ .boolean = false });
            keys.resource_available_editor_ids.set(.{ .string = "" });
        }

        var is_readonly = false;
        var parent_readonly = false;
        if (stat) |item| {
            const resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = item.resource } };
            if (self.files_configuration) |files_configuration| {
                is_readonly = files_configuration.isReadonly(resource);
                if (item.parent) |parent| {
                    parent_readonly = files_configuration.isReadonly(.{ .scheme = "file", .path = .{ .raw = parent.resource } });
                }
            }
        }
        keys.resource_is_folder.set(.{ .boolean = if (stat) |item| item.is_directory else false });
        keys.resource_is_root.set(.{ .boolean = if (stat) |item| item.parent == null else false });
        keys.resource_readonly.set(.{ .boolean = if (stat != null) is_readonly else false });
        keys.resource_parent_readonly.set(.{ .boolean = if (stat != null) parent_readonly else false });
    }

    fn updateMoveableToTrash(self: *Sidebar, stat_arg: ?*ExplorerItem) void {
        const keys = self.context_keys orelse return;
        var moveable_to_trash = false;
        if (stat_arg) |item| {
            if (self.file_service) |file_service| {
                const enable_trash = if (self.reveal_configuration) |configuration|
                    configuration.getBool("files.enableTrash", true)
                else
                    true;
                const resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = item.resource } };
                moveable_to_trash = enable_trash and file_service.hasCapability(resource, file_system.FileSystemProviderCapabilities.Trash);
            }
        }
        keys.resource_moveable_to_trash.set(.{ .boolean = moveable_to_trash });
    }

    fn availableEditorIds(self: *const Sidebar, allocator: Allocator, resource: []const u8) []const u8 {
        const resolver = self.editor_resolver orelse return "";
        var matches = resolver.getEditorMatches(allocator, resource, .{}) catch return "";
        defer matches.deinit();
        if (matches.has_exclusive_match) return "";
        var ids: std.ArrayList([]const u8) = .empty;
        for (matches.matches) |match| ids.append(allocator, match.editor.id) catch return "";
        return std.mem.join(allocator, ",", ids.items) catch "";
    }

    pub fn hasPendingLoad(self: *const Sidebar) bool {
        return self.tree.hasPending();
    }

    /// Drains completed listings and resumes a pending reveal. Returns whether
    /// the rendered tree changed.
    fn onChildrenResolved(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *Sidebar = @ptrCast(@alignCast(ctx));
        return self.pollLoad();
    }

    pub fn pollLoad(self: *Sidebar) bool {
        var changed = self.tree.poll();
        if (self.pending_reveal) |path| {
            const done = self.continueReveal(path) catch false;
            if (done or !self.tree.hasPending()) {
                self.allocator.free(path);
                self.pending_reveal = null;
                changed = true;
            }
        }
        if (self.editable) |editing| {
            if (!self.edit_finished and self.active_inline_edit == null and self.editingRowIndex(editing.stat) != null) {
                self.revealEditingItem(editing.stat);
                self.rerenderBody();
                changed = true;
            }
        }
        self.maybeClearRetiredItems();
        return changed;
    }

    pub fn cancelLoad(self: *Sidebar) void {
        self.tree.cancelAllRefreshPromises(true);
        if (self.pending_reveal) |path| {
            self.allocator.free(path);
            self.pending_reveal = null;
        }
    }

    fn selectElement(self: *Sidebar, item: *ExplorerItem) void {
        self.tree.setSelectionElement(item);
    }

    fn toggle(self: *Sidebar, item: *ExplorerItem) !?[]const u8 {
        if (!item.is_directory) return item.resource;
        if (self.tree.isCollapsed(item)) {
            _ = self.tree.expand(item, false);
        } else {
            _ = self.tree.collapse(item, false);
        }
        self.selectElement(item);
        return null;
    }

    fn expandSelected(self: *Sidebar) !void {
        const node = self.tree.selectionNode() orelse return;
        const item = node.element orelse return;
        if (!item.is_directory) return;
        if (self.tree.isCollapsed(item)) {
            _ = try self.toggle(item);
        } else if (node.children.items.len > 0) {
            if (node.children.items[0].element) |child| self.selectElement(child);
        }
    }

    pub fn registerList(self: *Sidebar, service: *list_service.ListService, editors: *const IEditorService) !void {
        self.list_editors = editors;
        const list_widget = &self.tree.tree.view.widget;
        list_widget.selection_context = self;
        list_widget.on_selection = onListSelection;
        list_widget.on_focus = onListFocus;
        list_widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .focus_context_keys = &.{ "filesExplorerFocus", "explorerViewletFocus" },
            .run = runListCommand,
            .list_widget = list_widget,
            .update_tree_options = applyTreeOptions,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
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
            .type_navigation = .{
                .context = self,
                .count = typeNavigationCount,
                .label = typeNavigationLabel,
                .selected_index = typeNavigationSelected,
                .select_index = typeNavigationSelect,
            },
        });
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree.OptionsUpdate) !void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.updateOptions(update);
        if (update.indent) |value| self.indent_cells = value;
        if (update.render_indent_guides) |value| self.render_indent_guides = value;
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.selectAll();
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn treeFindLabel(_: *anyopaque, element: *const anyopaque) []const u8 {
        const item: *const ExplorerItem = @ptrCast(@alignCast(element));
        return item.name;
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *Sidebar = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
        self.updateContextKeys();
    }

    fn onListFocus(context: ?*anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context.?));
        self.updateContextKeys();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        const view = &self.tree.tree.view.widget.view;
        return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        if (!self.rendering_body) {
            if (self.editable) |editing| {
                const view = &self.tree.tree.view.widget.view;
                if (view.viewport_height > 0 and !self.isEditingItemVisible(editing.stat)) {
                    // Upstream `tree.onDidScroll` cancels editing when the
                    // edited row has been scrolled out of view.
                    editing.data.on_finish(editing.data.context, "", false);
                }
            }
        }
        self.list_focus.notifyScrollChanged();
    }

    fn isEditingItemVisible(self: *Sidebar, stat: *ExplorerItem) bool {
        const view = &self.tree.tree.view.widget.view;
        if (view.viewport_height <= 0) return true;
        const index = self.editingRowIndex(stat) orelse return false;
        const top = view.range_map.positionAt(@intCast(index));
        const height = view.elementHeight(index);
        return top + height > view.scroll_top and top < view.scroll_top + view.viewport_height;
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        self.tree.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }

    fn typeNavigationCount(context: *anyopaque) usize {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.count();
    }

    fn typeNavigationLabel(context: *anyopaque, index: usize) ?[]const u8 {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        const item = self.renderedItem(index) orelse return null;
        return item.name;
    }

    fn typeNavigationSelected(context: *anyopaque) ?usize {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        const selected = self.selectedNode() orelse return null;
        for (0..self.count()) |index| {
            if (self.renderedItem(index) == selected) return index;
        }
        return null;
    }

    fn typeNavigationSelect(context: *anyopaque, index: usize) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        const item = self.renderedItem(index) orelse return;
        self.tree.setFocus(true);
        self.selectElement(item);
    }

    /// Upstream ExplorerView subscribes to active editor changes when its
    /// tree is created. Resource override settings use the stable service,
    /// including when the native configuration source is replaced.
    pub fn attachEditorService(self: *Sidebar, editors: *const IEditorService, configuration: IConfigurationService) !void {
        if (self.editor_listener) |listener| listener.dispose();
        self.editor_listener = null;
        self.list_editors = editors;
        self.reveal_configuration = configuration;
        if (self.resource_navigator == null) {
            self.resource_navigator = try list_service.ListResourceNavigator(*ExplorerItem).init(
                self.allocator,
                &self.tree.tree.view.widget,
                self,
                resourceNavigatorElement,
                .{ .configuration = configuration },
            );
            _ = try self.resource_navigator.?.navigator.on_did_open.listen(self, onResourceNavigatorOpen);
        }
        try self.files_filter.attachEditors(self.model, editors);
        self.files_filter.setOnChange(.{ .context = self, .callback = onFilterChanged });
        self.editor_listener = try editors.on_did_active_editor_change.listenSignal(self, selectActiveFile);
        try self.selectActiveFile();
    }

    fn onFilterChanged(context: *anyopaque) void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        _ = self.tree.updateChildren(null, true, false) catch return;
        self.updateContextKeys();
    }

    pub fn selectActiveFile(self: *Sidebar) !void {
        const editors = self.list_editors orelse return;
        const input = editors.activeEditor() orelse return;
        const resource = input.resource orelse return;
        if (!self.model.context.isInsideWorkspace(resource)) return;
        if (self.reveal_configuration) |configuration| {
            if (configuration.getValueWithOverrides("explorer.autoReveal", .{ .resource = resource })) |value| {
                if (value.* == .bool and !value.bool) return;
            }
        }
        try self.revealPath(resource);
    }

    pub fn setPaneFocused(self: *Sidebar, focused: bool) void {
        self.tree.setFocus(focused);
        self.list_focus.setFocused(focused);
        self.updateContextKeys();
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        self.tree.setFocus(true);
        // Upstream `list.toggleExpand` only toggles collapsible tree elements;
        // on a file it selects without opening. The terminal's Space path
        // opens files, so keep the Vim `o` command from opening one.
        if (operation == .toggle_expand and !self.tree.stickyScrollFocused()) {
            if (self.tree.selectionNode()) |node| if (node.element) |item| {
                if (!item.is_directory) return;
            };
        }
        var event = operation.keyboardEvent(false, null);
        const action = try self.handleKey(&event);
        switch (action) {
            .open => |path| try self.openFromKeyboard(&event, path),
            else => {},
        }
        self.tree.setFocus(self.list_focus.focused);
    }

    pub fn handleBodyKey(self: *Sidebar, event: *ui.KeyEvent) !bool {
        switch (try self.handleKey(event)) {
            .open => |path| {
                try self.openFromKeyboard(event, path);
                return true;
            },
            .handled => return true,
            .none => return false,
        }
    }

    pub fn onBodyMouse(self: *Sidebar, event: *const ui.MouseEvent, rect: ui.Rect) !bool {
        _ = rect;
        return self.handleBodyMouse(event);
    }

    pub fn bodyPointer(self: *Sidebar, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        _ = event;
        _ = rect;
        return if (self.hasHoveredRow()) .pointer else .default;
    }

    pub fn handleKey(self: *Sidebar, event: *const ui.KeyEvent) !Action {
        // Keep editing keys and any unconsumed keys from the focused inline
        // input away from tree navigation, like the browser input focus.
        if (self.inlineEditHasFocus()) return .none;
        // ExplorerView listens to the tree's context-menu event; the terminal
        // has only key_down, so Shift+F10 opens the menu here.
        if (event.key == .f10 and event.mods.shift) {
            self.openKeyboardContextMenu() catch {};
            return .handled;
        }
        // While the sticky widget owns the focus, upstream's
        // `list.stickyScroll*` commands take priority over the Explorer's own
        // Enter/Space handling. Tab enters the widget (the terminal analogue of
        // DOM tab order) and Escape leaves it.
        if (self.tree.stickyScrollFocused()) {
            if (event.key == .escape or event.key == .backtab) {
                self.tree.clearStickyScrollFocus();
                return .handled;
            }
            if (self.tree.handleKey(event)) return .handled;
            return .none;
        }
        if (event.key == .tab and self.tree.focusStickyScroll()) return .handled;

        switch (event.key) {
            .right => {
                try self.expandSelected();
                return .handled;
            },
            .enter => {
                const node = self.tree.selectionNode() orelse return .handled;
                const item = node.element orelse return .handled;
                if (try self.toggle(item)) |path| return .{ .open = path };
                return .handled;
            },
            .char => |ch| {
                if (ch == ' ') {
                    const node = self.tree.selectionNode() orelse return .handled;
                    const item = node.element orelse return .handled;
                    if (try self.toggle(item)) |path| return .{ .open = path };
                    return .handled;
                }
            },
            else => {
                if (self.tree.handleKey(event)) return .handled;
                return .none;
            },
        }
        return .none;
    }

    /// ExplorerView's tree open listener. A single press can select a
    /// folder or a sticky row without producing an editor open request.
    pub fn handleBodyMouse(self: *Sidebar, event: *const ui.MouseEvent) !bool {
        if (self.active_inline_edit) |edit| {
            if (edit.inputElement()) |input| {
                if (event.target) |target| {
                    if (input.contains(target)) {
                        if (event.kind == .wheel) return self.handleMouse(event);
                        return true;
                    }
                }
            }
        }
        if ((event.kind == .down or event.kind == .dblclick) and (event.button == .left or event.button == .none)) {
            const detail = if (event.kind == .dblclick) @max(event.detail, 2) else event.detail;
            if (try self.handleClickInternal(event.x, event.y, event.target, detail, event.mods)) |path| {
                _ = path;
            }
            return true;
        }
        if (event.kind == .down and event.button == .right) {
            const rect = self.last_rect;
            if (event.x < rect.x.snap() or event.x >= rect.x.snap() + rect.w.snap() or
                event.y < rect.y.snap() + self.header_rows or event.y >= rect.y.snap() + rect.h.snap())
            {
                return false;
            }
            return self.openMouseContextMenu(event);
        }
        return switch (event.kind) {
            .move, .wheel => self.handleMouse(event),
            else => false,
        };
    }

    /// Routes wheel and other pointer events to the ported tree viewport.
    pub fn handleMouse(self: *Sidebar, event: *const ui.MouseEvent) bool {
        return self.tree.handleMouse(event);
    }

    /// Port of `ExplorerView.onContextMenu`'s tree event handling. The tree's
    /// context-menu event is produced for mouse right presses and keyboard
    /// Shift+F10; editable inputs suppress the menu and unselected targets are
    /// selected without forwarding the event.
    fn openMouseContextMenu(self: *Sidebar, event: *const ui.MouseEvent) bool {
        if (self.active_inline_edit) |edit| {
            if (edit.inputElement()) |input| {
                if (event.target) |target| if (input.contains(target)) return true;
            }
        }
        const widget = &self.tree.tree.view.widget;
        const index = widget.eventIndex(event);
        const stat: ?*ExplorerItem = if (index) |value| self.tree.renderedItem(value) else null;
        self.prepareContextMenuTarget(stat);
        self.showExplorerContextMenu(stat, context_menus.Anchor.mouse(event)) catch {};
        return true;
    }

    fn openKeyboardContextMenu(self: *Sidebar) !void {
        if (self.inlineEditHasFocus()) return;
        const focus_index = self.tree.tree.view.focusIndex();
        const stat: ?*ExplorerItem = if (focus_index) |index|
            self.tree.renderedItem(index)
        else
            self.tree.focusedElement();
        self.prepareContextMenuTarget(stat);
        const anchor = if (focus_index) |index|
            self.contextRowAnchor(index)
        else
            context_menus.Anchor{ .x = self.last_rect.x.snap(), .y = self.last_rect.y.snap() + self.header_rows };
        try self.showExplorerContextMenu(stat, anchor);
    }

    fn prepareContextMenuTarget(self: *Sidebar, stat: ?*ExplorerItem) void {
        if (stat) |item| {
            self.tree.setFocusElement(item);
            var included = false;
            for (self.tree.getSelection()) |selected| {
                if (selected == item) {
                    included = true;
                    break;
                }
            }
            if (!included) {
                self.tree.setSelection(&.{item});
                self.tree.setFocusElement(item);
            }
        } else {
            // Background context menu clears the focus trait but preserves the
            // selection, matching ListWidget.onContextMenu.
            self.tree.setFocusElement(null);
        }
    }

    fn contextRowAnchor(self: *Sidebar, index: usize) context_menus.Anchor {
        const widget = &self.tree.tree.view.widget;
        var rect = widget.last_rect;
        if (rect.floatW() <= 0 or rect.floatH() <= 0) {
            rect = ui.Rect.fromFloats(
                @floatFromInt(self.last_rect.x.snap()),
                @floatFromInt(self.last_rect.y.snap() + self.header_rows),
                @floatFromInt(self.last_rect.w.snap()),
                @floatFromInt(self.last_rect.h.snap() -| self.header_rows),
            );
        }
        const top = widget.view.range_map.positionAt(@intCast(@min(index, self.tree.count() -| 1))) - widget.view.scroll_top;
        const row_y = rect.y.snap() + (if (top <= 0) @as(usize, 0) else ui.cell.snap(top));
        return .{
            .x = rect.x.snap(),
            .y = @min(row_y, rect.y.snap() + rect.h.snap() -| 1),
            .width = rect.w.snap(),
            .height = 1,
        };
    }

    fn showExplorerContextMenu(self: *Sidebar, stat: ?*ExplorerItem, anchor: context_menus.Anchor) !void {
        const menus = self.menus orelse return;
        const popup = self.context_menu orelse return;
        const keys = self.context_keys orelse return;
        keys.file_copied.set(.{ .boolean = if (self.clipboard_service) |clipboard| clipboard.hasResources() else self.copied_resources.items.len > 0 });
        self.setContextKeys(stat);
        self.updateMoveableToTrash(stat);

        const selection = self.tree.getSelection();
        const menu = try context_menus.Menu.init(self.allocator, ExplorerContextMenu{
            .sidebar = self,
            .target = stat,
            .selection_count = selection.len,
        }, ExplorerContextMenu.run);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        const context = menu.getActionsContext(ExplorerContextMenu).?;
        var resources: std.ArrayList(std.Uri) = .empty;
        var selection_contains_target = false;
        if (stat) |item| {
            for (selection) |selected| {
                if (selected == item) {
                    selection_contains_target = true;
                    break;
                }
            }
        }
        if (selection_contains_target) {
            for (selection) |selected| {
                try resources.append(arena, .{
                    .scheme = try arena.dupe(u8, "file"),
                    .path = .{ .raw = try arena.dupe(u8, selected.resource) },
                });
            }
        } else if (stat) |item| {
            try resources.append(arena, .{
                .scheme = try arena.dupe(u8, "file"),
                .path = .{ .raw = try arena.dupe(u8, item.resource) },
            });
        }
        context.action_resources = resources.items;
        if (stat) |item| {
            context.arg_resource = try arena.dupe(u8, item.resource);
        } else if (self.model.roots.items.len == 1) {
            context.arg_resource = try arena.dupe(u8, self.model.roots.items[0].resource);
        }

        const evaluation: contextkey.IContext = .{ .context = context, .get_value = ExplorerContextMenu.getValue };
        try menu.appendMenuActionsWithOptions(menus, actions_mod.menu_ids.ExplorerContext, evaluation, false, .{
            .arg = context.arg_resource,
            .should_forward_args = true,
        });
        if (menu.items.items.len == 0) {
            menu.deinit();
            return;
        }
        menu.on_hide = onContextMenuHide;
        try popup.showContextMenu(menu, anchor);
    }

    fn onContextMenuHide(context: *anyopaque) void {
        const menu_context: *ExplorerContextMenu = @ptrCast(@alignCast(context));
        menu_context.sidebar.focusTreeDom();
    }

    pub fn isCut(self: *const Sidebar, item: *const ExplorerItem) bool {
        for (self.cut_paths.items) |path| {
            if (std.mem.eql(u8, path, item.resource)) return true;
        }
        return false;
    }

    /// Port of `ExplorerService.setToCopy` / `ExplorerView.itemsCopied`.
    pub fn itemsCopied(self: *Sidebar, items: []const *ExplorerItem, cut: bool, _: ?[]const *ExplorerItem) void {
        if (self.context_keys) |keys| {
            keys.file_copied.set(.{ .boolean = items.len > 0 });
            keys.resource_cut.set(.{ .boolean = cut and items.len > 0 });
        }
        self.freePathList(&self.cut_paths);
        if (cut) {
            for (items) |item| {
                const copy = self.allocator.dupe(u8, item.resource) catch continue;
                self.cut_paths.append(self.allocator, copy) catch self.allocator.free(copy);
            }
        }
        self.freePathList(&self.copied_resources);
        for (items) |item| {
            const copy = self.allocator.dupe(u8, item.resource) catch continue;
            self.copied_resources.append(self.allocator, copy) catch self.allocator.free(copy);
        }
        self.paste_should_move = cut;
        self.rerenderBody();
    }

    pub fn clearCut(self: *Sidebar) void {
        self.itemsCopied(&.{}, false, null);
    }

    pub fn clearHover(self: *Sidebar) void {
        self.tree.clearHover();
    }

    /// True while the pointer is over a file row (or a sticky pinned row);
    /// the workbench maps it to the hand pointer.
    pub fn hasHoveredRow(self: *const Sidebar) bool {
        return self.tree.hasHoveredRow();
    }

    pub fn handleClick(self: *Sidebar, x: usize, y: usize) !?[]const u8 {
        return self.handleClickInternal(x, y, null, 1, .{});
    }

    /// A single click in the Explorer opens a preview editor; Enter stays
    /// pinned. Tree toggling and selection behavior are unchanged.
    pub fn handleClickPreview(self: *Sidebar, x: usize, y: usize) !?[]const u8 {
        return self.handleClickInternal(x, y, null, 1, .{});
    }

    fn resourceNavigatorElement(context: *anyopaque, index: usize) ?*ExplorerItem {
        const self: *Sidebar = @ptrCast(@alignCast(context));
        return self.tree.renderedItem(index);
    }

    fn onResourceNavigatorOpen(event: list_service.OpenEvent(*ExplorerItem), self: *Sidebar) !void {
        if (event.element.is_directory) return;
        const editors = self.list_editors orelse return;
        const options: @import("../../../../services/editor/common/editorService.zig").OpenOptions = .{
            .pinned = event.editor_options.pinned,
            .preserve_focus = event.editor_options.preserve_focus,
            .reveal_if_visible = event.editor_options.reveal_if_visible,
            .preferred_group = if (event.side_by_side) .side else .active,
        };
        try editors.requestOpenEditor(event.element.resource, options, .active);
    }

    fn openFromKeyboard(self: *Sidebar, event: *const ui.KeyEvent, path: []const u8) !void {
        if (self.resource_navigator) |navigator| {
            var adjusted = event.*;
            const preserve_focus = event.selectionPreserveFocus() orelse false;
            const pinned = event.selectionPinned() orelse !preserve_focus;
            adjusted.setSelectionMetadata(preserve_focus, pinned, event.selectionForceEvent());
            navigator.navigator.onSelectionFromKeyboard(&adjusted);
            return;
        }
        const editors = self.list_editors orelse return;
        const preserve_focus = event.selectionPreserveFocus() orelse false;
        try editors.requestOpenEditor(path, .{
            .preserve_focus = preserve_focus,
            .pinned = event.selectionPinned() orelse !preserve_focus,
        }, .active);
    }

    fn handleClickInternal(self: *Sidebar, x: usize, y: usize, target: ?*ui.Node, detail: usize, mods: ui.Modifiers) !?[]const u8 {
        const rect = self.last_rect;
        const left = rect.x.snap();
        const top = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (x < left or x >= left + width or y < top + self.header_rows or y >= top + height) return null;

        const event = ui.MouseEvent{
            .target = target,
            .kind = .down,
            .x = x,
            .y = y,
            .button = .left,
            .detail = detail,
            .mods = mods,
        };
        const sticky_hit = self.tree.tree.view.stickyRowForEvent(&event) != null;
        if (!self.tree.handleMouse(&event)) return null;
        if (sticky_hit) {
            // Upstream's sticky click selects/reveals the node; a click on its
            // twistie additionally toggles the folder.
            const node = self.tree.selectionNode() orelse return null;
            const item = node.element orelse return null;
            if (item.is_directory) {
                const visual_depth = (self.tree.selectionDepth() orelse 1) -| 1;
                const twistie_x = left + 2 + visual_depth * self.indent_cells;
                if (x == twistie_x) return self.toggle(item);
            }
            return null;
        }

        if (target == null) {
            // Coordinate-only callers do not have a DOM row to select.
            const position = self.tree.scrollTop() + @as(f64, @floatFromInt(y - top - self.header_rows));
            const index = self.tree.indexAt(position);
            if (index < 0 or index >= @as(i64, @intCast(self.tree.count()))) return null;
        }

        const node = self.tree.selectionNode() orelse return null;
        const item = node.element orelse return null;
        if (item.is_directory) {
            const visual_depth = (self.tree.selectionDepth() orelse 1) -| 1;
            const twistie_x = left + 2 + visual_depth * self.indent_cells;
            const on_twistie = x == twistie_x;
            const expand_on_click = !self.tree.tree.view.options.expand_only_on_twistie_click or detail >= 2;
            if (!on_twistie and !expand_on_click) return null;
        }
        return self.toggle(item);
    }

    pub fn refreshCreatedResource(self: *Sidebar, path: []const u8, folder: bool) !void {
        const ws = self.model.context.getWorkspaceFolder(path) orelse return;
        var parent = self.model.findClosest(ws.resource) orelse return;
        var parts = std.mem.tokenizeAny(u8, path[ws.resource.len..], path_separators);
        while (parts.next()) |name| {
            if (!parent.is_directory_resolved) return; // The listing will include the new entry.
            if (parent.getChild(name)) |existing| {
                parent = existing;
                continue;
            }
            const resource = try std.fs.path.join(self.allocator, &.{ parent.resource, name });
            defer self.allocator.free(resource);
            const child = try ExplorerItem.create(self.allocator, resource, name, null, folder or parts.peek() != null);
            if (child.is_directory) child.is_directory_resolved = true;
            parent.addChild(child) catch |err| {
                child.destroy();
                return err;
            };
            parent.sortChildren(self.sort_order);
            const tree_parent = if (!self.show_roots and parent.parent == null) null else parent;
            if (tree_parent == null or self.tree.hasNode(parent)) _ = try self.tree.updateChildren(tree_parent, false, true);
            parent = child;
        }
        self.updateContextKeys();
    }

    fn findItem(self: *Sidebar, path: []const u8) ?*ExplorerItem {
        for (self.model.roots.items) |root| {
            if (root.find(path)) |item| return item;
        }
        return null;
    }

    fn updateTreeForParent(self: *Sidebar, parent: *ExplorerItem) void {
        if (!self.show_roots and parent.parent == null) {
            _ = self.tree.updateChildren(null, false, true) catch {};
        } else if (self.tree.hasNode(parent)) {
            _ = self.tree.updateChildren(parent, false, true) catch {};
        }
    }

    /// Upstream `ExplorerService` applies a rename to its model item and
    /// refreshes the parent level once the file operation finishes.
    pub fn applyRenamedResource(self: *Sidebar, old_path: []const u8, new_name: []const u8) !void {
        const item = self.findItem(old_path) orelse return;
        const parent = item.parent orelse return;
        try item.rename(new_name);
        parent.sortChildren(self.sort_order);
        self.updateTreeForParent(parent);
        if (self.tree.hasNode(item)) self.selectElement(item);
        self.updateContextKeys();
        self.list_focus.notifySelectionChanged();
    }

    /// Removes an item from the model/tree, selects a neighboring row when it
    /// was selected, and destroys the detached item.
    fn removeItem(self: *Sidebar, item: *ExplorerItem) void {
        const parent = item.parent orelse return;
        var old_index: ?usize = null;
        for (0..self.count()) |index| {
            if (self.renderedItem(index) == item) {
                old_index = index;
                break;
            }
        }
        const was_selected = self.selectedNode() == item;
        parent.removeChild(item);
        self.updateTreeForParent(parent);
        if (was_selected or self.selectedNode() == item) {
            const rows = self.count();
            if (rows > 0) {
                const index = if (old_index) |value| @min(value, rows - 1) else rows - 1;
                if (self.renderedItem(index)) |next| self.selectElement(next);
            } else {
                self.tree.setSelectionElement(null);
            }
        }
        item.destroy();
        self.updateContextKeys();
        self.list_focus.notifySelectionChanged();
    }

    /// Applies a rename whose target path contains separators. The old entry is
    /// removed and the new nested entry is attached like a created resource;
    /// the move itself already happened on disk through the bulk edit.
    pub fn applyRenamedResourcePath(self: *Sidebar, old_path: []const u8, target_path: []const u8) !void {
        const item = self.findItem(old_path) orelse return;
        const folder = item.is_directory;
        self.removeItem(item);
        self.refreshCreatedResource(target_path, folder) catch {};
        try self.revealPath(target_path);
        self.updateContextKeys();
        self.list_focus.notifySelectionChanged();
    }

    pub fn applyDeletedResources(self: *Sidebar, resources: []const []const u8) void {
        for (resources) |resource| {
            const item = self.findItem(resource) orelse continue;
            self.removeItem(item);
        }
    }

    /// Reveals a resource like VS Code's `explorer.autoReveal`: expands lazy
    /// ancestors asynchronously, then selects and scrolls to the item without
    /// moving focus. The walk resumes from `pollLoad` after each listing.
    pub fn revealPath(self: *Sidebar, path: []const u8) !void {
        if (self.selectedNode()) |selected| {
            if (std.mem.eql(u8, selected.resource, path)) return;
        }
        if (self.pending_reveal) |old| self.allocator.free(old);
        self.pending_reveal = try self.allocator.dupe(u8, path);
        const done = try self.continueReveal(self.pending_reveal.?);
        if (done or !self.tree.hasPending()) {
            self.allocator.free(self.pending_reveal.?);
            self.pending_reveal = null;
        }
    }

    fn continueReveal(self: *Sidebar, path: []const u8) !bool {
        const folder = self.model.context.getWorkspaceFolder(path) orelse return false;
        var root: ?*ExplorerItem = null;
        for (self.model.roots.items) |candidate| {
            if (std.mem.eql(u8, candidate.resource, folder.resource)) {
                root = candidate;
                break;
            }
        }
        const root_item = root orelse return false;
        const relative = std.mem.trimStart(u8, path[root_item.resource.len..], "/\\");
        if (relative.len == 0) {
            if (self.show_roots) self.selectElement(root_item);
            return true;
        }

        var current = root_item;
        var parts = std.mem.tokenizeAny(u8, relative, "/\\");
        while (parts.next()) |name| {
            if (!current.is_directory) return false;
            if (!current.is_directory_resolved) {
                // The single-folder root is the async tree input; it loads in
                // response to setInput. Other directories load through expand.
                if (!(current == root_item and !self.show_roots)) {
                    if (self.tree.hasNode(current)) _ = self.tree.expand(current, false);
                }
                return false;
            }

            var next: ?*ExplorerItem = null;
            for (current.children.items) |child| {
                if (std.mem.eql(u8, child.name, name)) {
                    next = child;
                    break;
                }
            }
            const item = next orelse return false;

            if (!(current == root_item and !self.show_roots)) {
                if (!self.tree.hasNode(current)) return false;
                if (self.tree.isCollapsed(current)) _ = self.tree.expand(current, false);
            }

            // Installing a directory's resolved children only needs the tree
            // refresh; expanding it above already requested that. Wait for the
            // applied listing when the child is not attached yet.
            if (!self.tree.hasNode(item)) {
                if (self.tree.hasNode(current)) _ = self.tree.expand(current, false);
                if (!self.tree.hasNode(item)) return false;
            }
            current = item;
        }
        self.selectElement(current);
        return true;
    }

    pub fn selectedNode(self: *Sidebar) ?*ExplorerItem {
        return self.tree.selectionElement();
    }

    /// Minecode's zz action scrolls without firing selection or open events.
    pub fn centerSelection(self: *Sidebar) void {
        const tree_view = self.tree.tree.view;
        const selection = tree_view.widget.getSelection();
        if (selection.len == 0) return;
        const focused_index = tree_view.focusIndex() orelse selection[0];
        const index = if (std.mem.indexOfScalar(usize, selection, focused_index) != null) focused_index else selection[0];
        tree_view.revealIndex(index, 0.5);
    }

    /// Upstream `ExplorerView.getContext(respectMultiSelection)` for the
    /// terminal tree's selection and focus traits.
    pub fn getContext(self: *Sidebar, allocator: Allocator, respect_multi_selection: bool) ![]*ExplorerItem {
        var focus_buffer: [1]*ExplorerItem = undefined;
        var focus: []const *ExplorerItem = &.{};
        if (self.tree.focusedElement()) |item| {
            focus_buffer[0] = item;
            focus = focus_buffer[0..1];
        }
        const selection = self.tree.getSelection();
        const raw = try computeContext(allocator, focus, selection, respect_multi_selection, null);
        defer allocator.free(raw);
        // Upstream `ExplorerService.getContext` wraps the view result in a Set.
        var items: std.ArrayList(*ExplorerItem) = .empty;
        errdefer items.deinit(allocator);
        for (raw) |item| {
            if (std.mem.indexOfScalar(*ExplorerItem, items.items, item) != null) continue;
            try items.append(allocator, item);
        }
        return items.toOwnedSlice(allocator);
    }

    /// Upstream `ExplorerService.getContext(true)` / `ExplorerView.selectedItems`.
    pub fn selectedItems(self: *Sidebar, allocator: Allocator) ![]*ExplorerItem {
        return self.getContext(allocator, true);
    }

    pub fn renderedItem(self: *Sidebar, index: usize) ?*ExplorerItem {
        return self.tree.renderedItem(index);
    }

    pub fn count(self: *const Sidebar) usize {
        return self.tree.count();
    }

    pub fn isExpanded(self: *Sidebar, item: *ExplorerItem) bool {
        return !self.tree.isCollapsed(item);
    }

    /// ExplorerView.getOptimalWidth measures the right edge of rendered file
    /// labels, including indentation and untruncated compressed folder names.
    /// The UI scrollbar reserves its own column when the tree overflows.
    pub fn getOptimalWidth(self: *Sidebar, rows: usize) usize {
        const start = @min(ui.cell.snap(self.tree.scrollTop()), self.count());
        var widest: usize = 0;
        for (start..@min(start + rows, self.count())) |index| {
            const row = self.tree.tree.renderedNode(index) orelse continue;
            const compressed = row.element orelse continue;
            var width = label_offset + (row.depth -| 1) * self.indent_cells;
            for (compressed.elements, 0..) |node, i| {
                const item = node.element orelse continue;
                width += @intFromBool(i > 0);
                var offset: usize = 0;
                while (offset < item.name.len) {
                    const decoded = ui.dom.decodeAt(item.name, offset);
                    offset += decoded.len;
                    width += ui.dom.defaultMeasureWidth(decoded.cp);
                }
            }
            widest = @max(widest, width);
        }
        return ui.ScrollView.optimalWidth(widest, rows, self.count());
    }

    pub fn setThemeColors(self: *Sidebar, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
    }

    pub fn render(self: *Sidebar, rect: ui.Rect, focused: bool, options: RenderOptions) !void {
        self.last_rect = rect;
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;

        // Upstream the Explorer view pane container has no section header: the
        // side bar title area shows `EXPLORER` and its actions. The header
        // remains for standalone preview/test rendering and is DOM like the
        // rows.
        self.header_rows = if (options.show_header) 1 else 0;
        self.cell_borders = options.cell_borders;
        if (options.show_header) try self.renderHeaderDom(x, y, width, focused);

        if (height <= self.header_rows) return;
        const rows = height - self.header_rows;
        self.tree.setFocus(focused);
        try self.renderDomBody(x, y + self.header_rows, width, rows);
    }

    fn renderHeaderDom(self: *Sidebar, x: usize, y: usize, width: usize, focused: bool) !void {
        const HeaderColors = struct { fg: ui.Color, bg: ui.Color };
        const colors: HeaderColors = if (self.theme) |palette| .{
            .fg = palette.color("sideBarSectionHeader.foreground", .{ 200, 200, 200 }),
            .bg = palette.color("sideBarSectionHeader.background", .{ 38, 38, 42 }),
        } else .{ .fg = header_fg, .bg = header_bg };
        const root = try self.header_body.layout(x, y, width, 1, colors.bg);
        const doc = root.ownerDocument();
        const span = root.firstChild() orelse blk: {
            const created = try doc.createElement(.span);
            _ = try root.appendChild(created);
            break :blk created;
        };
        try span.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        const text = span.firstChild() orelse blk: {
            const created = try doc.createText("");
            _ = try span.appendChild(created);
            break :blk created;
        };
        try text.setTextContent(if (focused) " EXPLORER " else " Explorer ");
        try text.setStyle(.{ .color = colors.fg });
    }

    pub fn mount(self: *Sidebar, parent: *ui.Node) !void {
        if (self.list_body.element == null) {
            _ = try parent.ownerDocument().registerSheet(explorer_css.sheet);
            _ = try parent.ownerDocument().registerSheet(tree_css.sheet);
        }
        try self.header_body.mount(parent);
        try self.list_body.mount(parent);
    }

    /// Paints the visible Explorer rows under their mounted ScrollView.
    fn renderDomBody(
        self: *Sidebar,
        x: usize,
        y: usize,
        width: usize,
        rows: usize,
    ) !void {
        self.rendering_body = true;
        defer self.rendering_body = false;
        const background = sidebarBackgroundColor(self.theme);
        const root = try self.list_body.layout(x, y, width, rows, background);
        const doc = root.ownerDocument();
        const scrollbar = theme_colors_mod.scrollbarStyle(self.theme);
        self.tree.tree.view.widget.view.setScrollbarStyle(scrollbar.track, scrollbar.thumb, scrollbar.hover, scrollbar.active);
        try self.tree.renderDom(doc, root, ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(rows)), background);
        try self.renderEditMessage(root, width, rows);
    }

    fn renderEditMessage(self: *Sidebar, root: *ui.Node, width: usize, rows: usize) !void {
        const edit = self.active_inline_edit orelse return self.hideEditMessage();
        const message = edit.validationMessage() orelse return self.hideEditMessage();
        if (message.content.len == 0) return self.hideEditMessage();
        const editing = self.editable orelse return self.hideEditMessage();
        const index = self.editingRowIndex(editing.stat) orelse return self.hideEditMessage();
        const row = self.tree.renderedRow(index) orelse return self.hideEditMessage();
        const view = &self.tree.tree.view.widget.view;
        const relative_top = view.range_map.positionAt(@intCast(index)) - view.scroll_top;
        if (relative_top + 1.0 <= 0 or relative_top >= @as(f64, @floatFromInt(rows))) return self.hideEditMessage();
        const row_top: i64 = @intFromFloat(@floor(relative_top));
        _ = row;
        const x: usize = 0;
        const message_width = width;
        if (message_width == 0) return self.hideEditMessage();
        const colors = validationMessageColors(self.theme, message.severity);
        const doc = root.ownerDocument();
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(self.allocator);
        var bold_flags: std.ArrayList(bool) = .empty;
        defer bold_flags.deinit(self.allocator);
        try stripValidationMarkup(self.allocator, &plain, &bold_flags, message.content);
        var lines: std.ArrayList(ValidationLine) = .empty;
        defer lines.deinit(self.allocator);
        try wrapValidationMessage(self.allocator, &lines, doc, plain.items, message_width);
        if (lines.items.len == 0) return self.hideEditMessage();

        const rows_i: i64 = @intCast(rows);
        const below: i64 = row_top + 1;
        var message_top: i64 = 0;
        if (below >= 0 and below < rows_i) {
            const available_below: usize = @intCast(rows_i - below);
            if (lines.items.len <= available_below) {
                message_top = below;
            } else if (row_top > 0 and lines.items.len <= @as(usize, @intCast(row_top))) {
                message_top = row_top - @as(i64, @intCast(lines.items.len));
            } else {
                message_top = below;
            }
        } else if (row_top > 0) {
            const above = @as(usize, @intCast(row_top));
            if (lines.items.len <= above) {
                message_top = row_top - @as(i64, @intCast(lines.items.len));
            } else {
                message_top = 0;
            }
        }
        if (message_top < 0) message_top = 0;
        if (message_top >= rows_i) message_top = rows_i - 1;
        const start_row: usize = @intCast(message_top);
        const available_rows = rows -| start_row;
        const line_count = @min(lines.items.len, available_rows);

        const node = if (self.edit_message_node) |existing| blk: {
            if (existing.parent != root) _ = try root.appendChild(existing);
            break :blk existing;
        } else blk: {
            const created = try doc.createElement(.div);
            _ = try root.appendChild(created);
            self.edit_message_node = created;
            break :blk created;
        };
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(start_row) },
            .width = .{ .cells = @floatFromInt(message_width) },
            .height = .{ .cells = @floatFromInt(line_count) },
            .display = .block,
            .white_space = .pre,
            .overflow = .hidden,
            .z_index = 300,
            .pointer_events = .none,
            .background = colors.bg,
            .color = colors.fg,
        });
        node.clearChildren();
        for (lines.items[0..line_count], 0..) |line, line_index| {
            try appendValidationLine(
                doc,
                node,
                plain.items,
                bold_flags.items,
                line,
                line_index,
                message_width,
                colors.fg,
            );
        }
    }

    fn hideEditMessage(self: *Sidebar) void {
        const node = self.edit_message_node orelse return;
        var style = node.style();
        if (style.display) |display| {
            if (display == .none) return;
        }
        style.display = .none;
        node.setStyle(style) catch {};
    }

    const F2SelectionState = enum { prefix, all, suffix };

    const ExplorerDomTemplate = struct {
        sidebar: *Sidebar,
        surface: *ui.Node,
        indent: *ui.Node,
        twistie: *ui.Node,
        icon_box: *ui.Node,
        icon_text: *ui.Node,
        gap_after_icon: *ui.Node,
        label: *ui.Node,
        input_container: *ui.Node,
        inline_edit: ?*InlineEditInputBox = null,
        editing_item: ?*ExplorerItem = null,
        editing_generation: u64 = 0,
        editing_collapsed: bool = false,
        f2_selection: F2SelectionState = .prefix,
    };

    fn explorerDomRenderer(sidebar: *Sidebar) list.DomRenderer {
        return .{
            .context = sidebar,
            .template_id = 0,
            .render_template = renderExplorerTemplate,
            .render_element = renderExplorerElement,
            .dispose_element = disposeExplorerElement,
            .dispose_template = disposeExplorerTemplate,
        };
    }

    fn disposeTemplateInlineEdit(template: *ExplorerDomTemplate) void {
        if (template.inline_edit) |edit| {
            edit.destroy();
        }
        template.inline_edit = null;
        template.editing_item = null;
        template.editing_generation = 0;
    }

    fn disposeExplorerElement(_: *anyopaque, _: list.Element, _: usize, template_ptr: *anyopaque) void {
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        disposeTemplateInlineEdit(template);
    }

    fn disposeExplorerTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        disposeTemplateInlineEdit(template);
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn renderExplorerTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const sidebar: *Sidebar = @ptrCast(@alignCast(context));
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(ExplorerDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try doc.createElement(.div);
        try surface.addClass(explorer_css.Class.explorer_item);
        try surface.addClass(tree_css.Class.monaco_tl_row);
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .overflow = .hidden,
        });
        _ = try container.appendChild(surface);

        const pad = try doc.createElement(.div);
        try pad.setStyle(.{ .width = .{ .cells = row_padding }, .flex_shrink = 0 });
        _ = try surface.appendChild(pad);

        // Like the upstream tree twistie's indentation padding, this is
        // structural space, not an anonymous flex item that a label can shrink.
        const indent = try doc.createElement(.div);
        try indent.addClass(tree_css.Class.monaco_tl_indent);
        _ = try surface.appendChild(indent);

        const twistie = try doc.createElement(.div);
        try twistie.addClass(explorer_css.Class.twistie);
        try twistie.addClass(tree_css.Class.monaco_tl_twistie);
        try twistie.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0 });
        _ = try surface.appendChild(twistie);

        const gap_after_twistie = try doc.createElement(.div);
        try gap_after_twistie.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0 });
        _ = try surface.appendChild(gap_after_twistie);

        const icon_box = try doc.createElement(.div);
        try icon_box.addClass(explorer_css.Class.icon_label);
        try icon_box.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0, .display = .none });
        _ = try surface.appendChild(icon_box);
        const icon_text = try doc.createText("");
        _ = try icon_box.appendChild(icon_text);

        const gap_after_icon = try doc.createElement(.div);
        try gap_after_icon.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0, .display = .none });
        _ = try surface.appendChild(gap_after_icon);

        const label = try doc.createElement(.div);
        try label.addClass(explorer_css.Class.label_name);
        try label.addClass(tree_css.Class.monaco_tl_contents);
        try label.setStyle(.{ .flex_shrink = 1, .min_width = .{ .cells = 0 }, .white_space = .pre, .overflow = .hidden });
        _ = try surface.appendChild(label);

        const input_container = try doc.createElement(.div);
        try input_container.setStyle(.{
            .position = .relative,
            .display = .none,
            .flex_grow = 1,
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        _ = try surface.appendChild(input_container);

        template.* = .{
            .sidebar = sidebar,
            .surface = surface,
            .indent = indent,
            .twistie = twistie,
            .icon_box = icon_box,
            .icon_text = icon_text,
            .gap_after_icon = gap_after_icon,
            .label = label,
            .input_container = input_container,
        };
        return @ptrCast(template);
    }

    fn onInlineEditDisposed(context: ?*anyopaque, box: *InlineEditInputBox, finished: bool) void {
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(context orelse return));
        if (template.inline_edit == box) template.inline_edit = null;
        const sidebar = template.sidebar;
        if (sidebar.active_inline_edit == box) sidebar.active_inline_edit = null;
        if (finished) sidebar.edit_finished = true;
    }

    fn onInlineEditChanged(context: ?*anyopaque, widget: *InlineEditInputBox, value: []const u8) void {
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(context orelse return));
        if (template.inline_edit != widget) return;
        const stat = template.editing_item orelse return;
        _ = template.sidebar.applyExplorerIcon(template, stat, value, template.editing_collapsed) catch {};
    }

    fn onInlineEditKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(context orelse return));
        if (event.key != .f2) return;
        const edit = template.inline_edit orelse return;
        const stat = template.editing_item orelse return;
        if (stat.is_directory) return;
        const value = edit.input_box.getValue();
        const dot_index = std.mem.lastIndexOfScalar(u8, value, '.') orelse return;
        switch (template.f2_selection) {
            .prefix => {
                template.f2_selection = .all;
                edit.input_box.select(.{ .start = 0, .end = value.len });
            },
            .all => {
                template.f2_selection = .suffix;
                edit.input_box.select(.{ .start = dot_index + 1, .end = value.len });
            },
            .suffix => {
                template.f2_selection = .prefix;
                edit.input_box.select(.{ .start = 0, .end = dot_index });
            },
        }
        event.preventDefault();
        event.stopPropagation();
    }

    fn applyExplorerIcon(
        self: *Sidebar,
        template: *ExplorerDomTemplate,
        stat: *ExplorerItem,
        value: []const u8,
        collapsed: bool,
    ) !bool {
        const icons: file_icon.FileIconThemeData = if (self.theme_service) |service| service.getFileIconTheme() else .{};
        const fallback_name = if (stat.name.len > 0) stat.name else " ";
        const name = if (value.len > 0) value else fallback_name;
        const resolved_icon = if (stat.is_directory)
            icons.forFolder(name, !collapsed)
        else
            icons.forFile(name, null);
        const doc = template.icon_box.ownerDocument();
        if (resolved_icon) |icon| {
            var icon_buf: [4]u8 = undefined;
            const icon_len = std.unicode.utf8Encode(icon.glyph, &icon_buf) catch 0;
            if (doc.viewport.mode == .gui and icon_len > 0) {
                const svg_text = if (stat.is_directory and !collapsed)
                    "\u{eaf7}" // codicon folder-opened
                else if (stat.is_directory)
                    "\u{ea83}" // codicon folder
                else
                    icon_buf[0..icon_len];
                if (try ui.Icon.setContent(template.icon_box, svg_text, icon.color, 14)) {
                    try template.icon_box.setStyle(.{
                        .width = .{ .px = 16 },
                        .height = .{ .percent = 100 },
                        .flex_shrink = 0,
                        .display = .inline_flex,
                        .align_items = .center,
                        .justify_content = .center,
                        .color = icon.color,
                    });
                    try template.gap_after_icon.setStyle(.{ .width = .{ .px = 4 }, .flex_shrink = 0, .display = .block });
                    return true;
                }
                // Non-SVG language icon (e.g. Seti Nerd Font glyph): keep glyph centered.
                try template.icon_box.setStyle(.{
                    .width = .{ .px = 16 },
                    .height = .{ .percent = 100 },
                    .flex_shrink = 0,
                    .display = .inline_flex,
                    .align_items = .center,
                    .justify_content = .center,
                    .color = icon.color,
                });
                try template.gap_after_icon.setStyle(.{ .width = .{ .px = 4 }, .flex_shrink = 0, .display = .block });
                return true;
            }
            if (icon_len > 0) try template.icon_text.setTextContent(icon_buf[0..icon_len]);
            try template.icon_box.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0, .display = .block, .color = icon.color });
            try template.gap_after_icon.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0, .display = .block });
            return true;
        }
        try template.icon_box.setStyle(.{ .display = .none });
        try template.gap_after_icon.setStyle(.{ .display = .none });
        return false;
    }

    fn rowContentWidth(self: *const Sidebar) usize {
        const view = &self.tree.tree.view.widget.view;
        if (view.dom_host) |*host| return host.contentWidth();
        return self.last_rect.w.snap();
    }

    fn inlineInputWidth(self: *const Sidebar, indent_width: usize, has_icon: bool) usize {
        const total = self.rowContentWidth();
        const consumed = row_padding + indent_width + 1 + 1 + (if (has_icon) @as(usize, 2) else 0);
        return @max(total -| consumed, 1);
    }

    fn renderExplorerElement(
        context: *anyopaque,
        element: list.Element,
        index: usize,
        template_ptr: *anyopaque,
        details: list.DomRowDetails,
    ) anyerror!void {
        _ = element;
        const self: *Sidebar = @ptrCast(@alignCast(context));
        const template: *ExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        const row_data = if (details.sticky)
            self.tree.stickyRenderedRow(details.sticky_index orelse return) orelse return
        else
            self.tree.renderedRow(index) orelse return;
        const elements = row_data.elements;
        if (elements.len == 0) return;
        const last_item = elements[elements.len - 1].element orelse return;

        var editable_stat: ?*ExplorerItem = null;
        if (!details.sticky) {
            for (elements) |element_node| {
                const candidate = element_node.element orelse continue;
                if (self.getEditableData(candidate) != null) {
                    editable_stat = candidate;
                    break;
                }
            }
        }
        const display_item = editable_stat orelse last_item;
        const is_cut = self.isCut(last_item);

        const sticky_highlight = details.sticky and (details.sticky_hovered or details.sticky_focused);
        var fg = domFileForeground;
        var bg = sidebarBackgroundColor(self.theme);
        if (self.theme) |palette| {
            if (details.selected) {
                fg = palette.color(if (details.focused) "list.activeSelectionForeground" else "list.inactiveSelectionForeground", .{ 245, 245, 245 });
                bg = palette.color(if (details.focused) "list.activeSelectionBackground" else "list.inactiveSelectionBackground", .{ 55, 65, 80 });
            } else if (display_item.is_directory) {
                fg = palette.color("symbolIcon.folderForeground", .{ 170, 190, 210 });
            } else {
                fg = palette.color("sideBar.foreground", .{ 190, 190, 190 });
            }
        } else if (details.selected) {
            fg = if (details.focused) ui.Color{ .r = 245, .g = 245, .b = 245 } else .{ .r = 190, .g = 190, .b = 190 };
            bg = if (details.focused) ui.Color{ .r = 55, .g = 65, .b = 80 } else .{ .r = 45, .g = 48, .b = 58 };
        }
        if (details.sticky and !sticky_highlight) bg = stickyRowBackground(self.theme);
        if (sticky_highlight) {
            bg = if (self.theme) |palette| palette.color("list.hoverBackground", .{ 42, 45, 46 }) else .{ .r = 42, .g = 45, .b = 46 };
        }
        if (details.find_match) {
            const color_key = if (details.find_current) "editor.findMatchBackground" else "editor.findMatchHighlightBackground";
            bg = if (self.theme) |palette| palette.color(color_key, .{ 63, 56, 24 }) else .{ .r = 63, .g = 56, .b = 24 };
        }
        var surface_style: ui.Style = .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .align_items = .center,
            .overflow = .hidden,
            .background = bg,
            .color = fg,
            .dim = is_cut,
        };
        if (sticky_highlight and details.sticky_focused) surface_style.bold = true;
        // The underline is only a fallback for a themed sticky border when the
        // terminal cannot draw cell borders; the default border color is null.
        if (details.sticky_last and !self.cell_borders and stickyScrollBorderColor(self.theme) != null) surface_style.underline = true;
        try template.surface.setStyle(surface_style);
        if (is_cut) try template.surface.addClass(explorer_css.Class.cut) else template.surface.removeClass(explorer_css.Class.cut);
        if (details.sticky_last and self.cell_borders) {
            if (stickyScrollBorderColor(self.theme)) |color| try template.surface.setDecoration(.{ .hairline = .{
                .color = color,
                .edge = .bottom,
            } }) else try template.surface.setDecoration(null);
        } else {
            // The surface is a retained row template: clear a border left by
            // an earlier sticky/theme render when the separator no longer
            // applies.
            try template.surface.setDecoration(null);
        }

        const indent_levels = row_data.depth -| 1;
        const indent_width = indent_levels * self.indent_cells;
        const guide_color = if (self.theme) |palette|
            palette.color("tree.indentGuidesStroke", .{ 80, 80, 80 })
        else
            ui.Color{ .r = 80, .g = 80, .b = 80 };
        const doc = template.surface.ownerDocument();
        if (doc.viewport.mode == .gui) {
            template.indent.clearChildren();
            try template.indent.setStyle(.{
                .position = .relative,
                .width = .{ .cells = @floatFromInt(indent_width) },
                .height = .{ .percent = 100 },
                .flex_shrink = 0,
            });
            if (details.render_indent_guides and indent_levels > 0) {
                const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
                for (0..indent_levels) |level| {
                    const guide = try doc.createElement(.div);
                    try guide.addClass(tree_css.Class.indent_guide);
                    try guide.setStyle(.{
                        .left = .{ .px = @as(f32, @floatFromInt(level * self.indent_cells)) * cell_w + cell_w * 0.5 },
                        .border_color = guide_color,
                    });
                    _ = try template.indent.appendChild(guide);
                }
            }
        } else {
            var indent_text: std.ArrayList(u8) = .empty;
            defer indent_text.deinit(self.allocator);
            for (0..indent_width) |cell| {
                if (details.render_indent_guides and cell % self.indent_cells == 0) {
                    try indent_text.appendSlice(self.allocator, "│");
                } else {
                    try indent_text.append(self.allocator, ' ');
                }
            }
            try template.indent.setTextContent(indent_text.items);
            try template.indent.setStyle(.{
                .width = .{ .cells = @floatFromInt(indent_width) },
                .flex_shrink = 0,
                .white_space = .pre,
                .color = if (details.render_indent_guides) guide_color else fg,
            });
        }

        // The twistie belongs to the row's final element; an editable stat may
        // be an earlier segment of a compressed chain.
        if (doc.viewport.mode == .gui) {
            try template.twistie.setStyle(.{
                .width = .{ .cells = 1 },
                .height = .{ .percent = 100 },
                .flex_shrink = 0,
                .display = .inline_flex,
                .align_items = .center,
                .justify_content = .center,
            });
            if (last_item.is_directory) {
                const svg_glyph = if (!row_data.collapsed) "\u{eab4}" else "\u{eab6}";
                _ = try ui.Icon.setContent(template.twistie, svg_glyph, fg, 13);
            } else {
                template.twistie.clearChildren();
            }
        } else {
            const glyph = if (last_item.is_directory)
                theme_colors_mod.treeTwistie(self.theme, !row_data.collapsed)
            else
                " ";
            try template.twistie.setTextContent(glyph);
        }

        const label_style: ui.Style = .{
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .white_space = .pre,
            .overflow = .hidden,
        };
        var input_style: ui.Style = .{
            .position = .relative,
            .flex_grow = 1,
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        };

        if (editable_stat) |stat| {
            const current_value = if (template.inline_edit) |edit| edit.input_box.getValue() else stat.name;
            const has_icon = try self.applyExplorerIcon(template, stat, current_value, row_data.collapsed);
            try template.label.setStyle(.{ .display = .none, .flex_shrink = 1, .min_width = .{ .cells = 0 }, .white_space = .pre, .overflow = .hidden });
            var shown_input = input_style;
            shown_input.display = .block;
            try template.input_container.setStyle(shown_input);
            const matches = if (template.inline_edit) |edit|
                !edit.disposed and template.editing_item == stat and template.editing_generation == self.editable_generation
            else
                false;
            if (!matches) {
                if (template.inline_edit) |edit| edit.destroy();
                template.editing_item = stat;
                template.editing_generation = self.editable_generation;
                template.editing_collapsed = row_data.collapsed;
                template.f2_selection = .prefix;
                if (!self.edit_finished) {
                    if (self.getEditableData(stat)) |editable_data| {
                        const initial = stat.name;
                        const last_dot = std.mem.lastIndexOfScalar(u8, initial, '.');
                        const selection_end: usize = if (last_dot) |dot|
                            (if (dot > 0 and !stat.is_directory) dot else initial.len)
                        else
                            initial.len;
                        var options: InlineEditInputBox.Options = .{
                            .aria_label = "Type file name. Press Enter to confirm or Escape to cancel.",
                            .value = initial,
                            .selection = .{ .start = 0, .end = selection_end },
                            .width = self.inlineInputWidth(indent_width, has_icon),
                        };
                        if (self.theme) |palette| {
                            options.background = palette.color("input.background", .{ 60, 60, 60 });
                            options.foreground = palette.color("input.foreground", .{ 204, 204, 204 });
                            options.selection_background = palette.color("editor.selectionBackground", .{ 38, 79, 120 });
                            options.selection_foreground = palette.color("editor.selectionForeground", .{ 245, 245, 245 });
                            options.placeholder_color = palette.color("input.placeholderForeground", .{ 128, 128, 128 });
                        }
                        const box = try InlineEditInputBox.create(
                            self.allocator,
                            template.input_container,
                            editable_data,
                            options,
                        );
                        template.inline_edit = box;
                        box.on_disposed = .{ .context = template, .callback = onInlineEditDisposed };
                        box.on_did_change = .{ .context = template, .callback = onInlineEditChanged };
                        if (box.inputElement()) |input_node| {
                            try input_node.addEventListener(.{ .context = template, .key_down = onInlineEditKeyDown });
                        }
                        self.active_inline_edit = box;
                    }
                }
            } else if (template.inline_edit) |edit| {
                template.editing_collapsed = row_data.collapsed;
                try edit.resize(self.inlineInputWidth(indent_width, has_icon));
            }
            if (template.inline_edit != null) {
                try template.input_container.setStyle(shown_input);
            } else {
                input_style.display = .none;
                try template.input_container.setStyle(input_style);
            }
        } else {
            if (template.inline_edit) |edit| edit.destroy();
            template.editing_item = null;
            template.editing_generation = 0;
            _ = try self.applyExplorerIcon(template, last_item, last_item.name, row_data.collapsed);
            var hidden_input = input_style;
            hidden_input.display = .none;
            try template.input_container.setStyle(hidden_input);
            var visible_label = label_style;
            visible_label.display = null;
            try template.label.setStyle(visible_label);

            var label_text: std.ArrayList(u8) = .empty;
            defer label_text.deinit(self.allocator);
            for (elements, 0..) |element_node, element_index| {
                const label_element = element_node.element orelse continue;
                if (element_index > 0) try label_text.append(self.allocator, '/');
                try label_text.appendSlice(self.allocator, label_element.name);
            }
            try template.label.setTextContent(label_text.items);
        }
    }
};

const ValidationColors = struct { fg: ui.Color, bg: ui.Color };

fn validationMessageColors(theme: ?*const theme_colors_mod.ThemeColors, message_severity: severity_mod.Severity) ValidationColors {
    const defaults: ValidationColors = switch (message_severity) {
        .Warning => .{ .fg = .{ .r = 204, .g = 167, .b = 0 }, .bg = .{ .r = 53, .g = 42, .b = 5 } },
        .Info => .{ .fg = .{ .r = 55, .g = 148, .b = 255 }, .bg = .{ .r = 6, .g = 59, .b = 73 } },
        else => .{ .fg = .{ .r = 248, .g = 128, .b = 112 }, .bg = .{ .r = 90, .g = 29, .b = 29 } },
    };
    if (theme) |palette| {
        return switch (message_severity) {
            .Warning => .{
                .fg = palette.color("inputValidation.warningForeground", .{ defaults.fg.r, defaults.fg.g, defaults.fg.b }),
                .bg = palette.color("inputValidation.warningBackground", .{ defaults.bg.r, defaults.bg.g, defaults.bg.b }),
            },
            .Info => .{
                .fg = palette.color("inputValidation.infoForeground", .{ defaults.fg.r, defaults.fg.g, defaults.fg.b }),
                .bg = palette.color("inputValidation.infoBackground", .{ defaults.bg.r, defaults.bg.g, defaults.bg.b }),
            },
            else => .{
                .fg = palette.color("inputValidation.errorForeground", .{ defaults.fg.r, defaults.fg.g, defaults.fg.b }),
                .bg = palette.color("inputValidation.errorBackground", .{ defaults.bg.r, defaults.bg.g, defaults.bg.b }),
            },
        };
    }
    return defaults;
}

const ValidationLine = struct { start: usize, end: usize };

/// Turns `**bold**` markup from the upstream formatted validation message
/// into plain bytes plus one bold flag per byte.
fn stripValidationMarkup(
    allocator: std.mem.Allocator,
    plain: *std.ArrayList(u8),
    bold_flags: *std.ArrayList(bool),
    content: []const u8,
) !void {
    var bold = false;
    var index: usize = 0;
    while (index < content.len) {
        if (index + 1 < content.len and content[index] == '*' and content[index + 1] == '*') {
            bold = !bold;
            index += 2;
            continue;
        }
        const decoded = ui.dom.decodeAt(content, index);
        const length = if (decoded.len == 0) 1 else decoded.len;
        const end = @min(index + length, content.len);
        try plain.appendSlice(allocator, content[index..end]);
        try bold_flags.appendNTimes(allocator, bold, end - index);
        index = end;
    }
}

fn wrapValidationMessage(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(ValidationLine),
    doc: *const ui.Document,
    text: []const u8,
    width: usize,
) !void {
    if (text.len == 0 or width == 0) return;
    var position: usize = 0;
    while (position < text.len) {
        while (position < text.len and text[position] == ' ') position += 1;
        if (position >= text.len) break;
        const line_start = position;
        var line_end = position;
        var last_space: ?usize = null;
        var used: usize = 0;
        while (position < text.len) {
            if (text[position] == '\n') {
                line_end = position;
                position += 1;
                break;
            }
            const decoded = ui.dom.decodeAt(text, position);
            const length = if (decoded.len == 0) 1 else decoded.len;
            const end = @min(position + length, text.len);
            const cells = doc.measureText(text[position..end]);
            if (used + cells > width and position > line_start) {
                if (text[position] == ' ') {
                    line_end = position;
                    position += 1;
                } else if (last_space) |space| {
                    if (space > line_start) {
                        line_end = space;
                        position = space + 1;
                    } else {
                        line_end = position;
                    }
                } else {
                    line_end = position;
                }
                break;
            }
            if (text[position] == ' ') last_space = position;
            used += cells;
            position = end;
            line_end = position;
            if (used >= width and position < text.len and text[position] != ' ') {
                if (last_space) |space| {
                    if (space > line_start) {
                        line_end = space;
                        position = space + 1;
                    }
                }
                break;
            }
        }
        if (line_end == line_start and position < text.len) {
            const decoded = ui.dom.decodeAt(text, position);
            const length = if (decoded.len == 0) 1 else decoded.len;
            line_end = @min(position + length, text.len);
            position = line_end;
        }
        while (line_end > line_start and text[line_end - 1] == ' ') line_end -= 1;
        try lines.append(allocator, .{ .start = line_start, .end = line_end });
        while (position < text.len and text[position] == ' ') position += 1;
    }
}

fn appendValidationLine(
    doc: *ui.Document,
    parent: *ui.Node,
    plain: []const u8,
    bold_flags: []const bool,
    line: ValidationLine,
    top: usize,
    width: usize,
    fg: ui.Color,
) !void {
    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .display = .block,
        .white_space = .pre,
        .overflow = .hidden,
        .color = fg,
    });
    var position = line.start;
    while (position < line.end) {
        const bold = bold_flags[position];
        var end = position + 1;
        while (end < line.end and bold_flags[end] == bold) end += 1;
        const text_node = try doc.createText(plain[position..end]);
        try text_node.setStyle(.{ .color = fg, .bold = bold });
        _ = try row.appendChild(text_node);
        position = end;
    }
    _ = try parent.appendChild(row);
}

fn filterItem(context: *anyopaque, item: ?*ExplorerItem, parent_visibility: tree.TreeVisibility) tree.TreeVisibility {
    if (parent_visibility == .hidden) return .hidden;
    const files_filter: *FilesFilter = @ptrCast(@alignCast(context));
    const value = item orelse return .visible;
    return if (files_filter.filter(value, parent_visibility)) .visible else .hidden;
}

/// `explorer.compactFolders` defaults to true, like upstream. Screen-reader
/// mode has no terminal equivalent, so it does not disable compression.
fn readCompactFolders(configuration: IConfigurationService, model: *ExplorerModel) bool {
    if (model.roots.items.len == 0) return true;
    const value = configuration.getValueWithOverrides("explorer.compactFolders", .{
        .resource = model.roots.items[0].resource,
    }) orelse return true;
    return switch (value.*) {
        .bool => |inner| inner,
        else => true,
    };
}

/// Port of `ExplorerCompressionDelegate.isIncompressible`: workspace roots,
/// files and the root's direct children never merge into their parent.
fn isIncompressibleItem(_: *anyopaque, item: *ExplorerItem) bool {
    if (item.parent == null) return true;
    if (!item.is_directory) return true;
    return item.parent.?.parent == null;
}

/// `collapseByDefault` in `explorerView.ts`: Explorer rows start collapsed;
/// `autoExpandCompressedChildren` forces the single-child compressed chain open
/// when it is loaded.
fn collapseByDefault(_: *anyopaque, _: *ExplorerItem) bool {
    return true;
}

fn readSortOrder(configuration: IConfigurationService, model: *ExplorerModel) explorer.SortOrder {
    if (model.roots.items.len == 0) return .FilesFirst;
    const value = configuration.getValueWithOverrides("explorer.sortOrder", .{
        .resource = model.roots.items[0].resource,
    }) orelse return .FilesFirst;
    const text = switch (value.*) {
        .string => |inner| inner,
        else => return .FilesFirst,
    };
    if (std.mem.eql(u8, text, "mixed")) return .Mixed;
    if (std.mem.eql(u8, text, "type")) return .Type;
    if (std.mem.eql(u8, text, "modified")) return .Modified;
    if (std.mem.eql(u8, text, "filesFirst")) return .FilesFirst;
    return .FilesFirst;
}

/// `workbench.tree.stickyScrollMaxItemCount`, clamped to at least one, like
/// `validateStickySettings` in upstream's sticky controller.
fn readStickyScrollMaxItemCount(configuration: IConfigurationService) usize {
    const value = configuration.getValueWithOverrides("workbench.tree.stickyScrollMaxItemCount", .{}) orelse return 7;
    const count: i64 = switch (value.*) {
        .integer => |inner| inner,
        .float => |inner| if (std.math.isFinite(inner) and inner >= 1 and inner <= 1_000_000)
            @intFromFloat(inner)
        else
            return 7,
        else => return 7,
    };
    if (count < 1) return 1;
    return @intCast(count);
}

// Two cells of padding, then the twistie, its gap, the icon and its gap.
const row_padding = 2;
const label_offset = row_padding + 4;

/// The Explorer body is built from DOM row templates (`renderDomBody`); the
/// tree's cell renderer is not part of the normal paint path.
/// Drives the async tree and data source until the initial listing (or a
/// requested expansion/reveal) has landed. Tests use it in place of the old
/// synchronous `Sidebar.init` behavior.
fn pumpSidebar(sidebar: *Sidebar, io: Io) void {
    var guard: usize = 0;
    while (sidebar.hasPendingLoad() and guard < 1000) : (guard += 1) {
        _ = sidebar.pollLoad();
        if (sidebar.hasPendingLoad()) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

fn pumpWindowSidebar(sidebar: *Sidebar, window: *@import("../../../../../base/common/windowDispatch.zig").Queue) void {
    var guard: usize = 0;
    while (sidebar.hasPendingLoad() and guard < 2000) : (guard += 1) {
        _ = window.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(window.io));
        if (sidebar.hasPendingLoad()) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

test "explorer tree sidebar: renders and uses the ported tree view" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "alpha");
    try tmp.dir.createDirPath(io, "beta");
    var file = try tmp.dir.createFile(io, "z.txt", .{});
    try file.writeStreamingAll(io, "z");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(@as(usize, 3), sidebar.count());

    try ui_window.resize(24, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();
    const first = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "▸") != null);

    var home = ui.KeyEvent{ .key = .home };
    _ = try sidebar.handleKey(&home);
    const alpha = sidebar.selectedNode().?;
    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expect(sidebar.isExpanded(alpha));
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();
    const expanded_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(expanded_row);
    try std.testing.expect(std.mem.indexOf(u8, expanded_row, "▾") != null);

    var end = ui.KeyEvent{ .key = .end };
    _ = try sidebar.handleKey(&end);
    var enter = ui.KeyEvent{ .key = .enter };
    switch (try sidebar.handleKey(&enter)) {
        .open => |path| try std.testing.expect(std.mem.endsWith(u8, path, "z.txt")),
        else => return error.TestUnexpectedResult,
    }
}

test "explorer tree sidebar: nerd font icons and hover indent guides" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "alpha");
    var nested = try tmp.dir.createFile(io, "alpha/beta.txt", .{});
    try nested.writeStreamingAll(io, "b");
    nested.close(io);
    var root_file = try tmp.dir.createFile(io, "z.txt", .{});
    try root_file.writeStreamingAll(io, "z");
    root_file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try ui_window.resize(24, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const closed = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(closed);
    try std.testing.expect(std.mem.indexOf(u8, closed, "\u{f07b}") != null);

    var home = ui.KeyEvent{ .key = .home };
    _ = try sidebar.handleKey(&home);
    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const open_folder = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(open_folder);
    try std.testing.expect(std.mem.indexOf(u8, open_folder, "\u{f07c}") != null);
    const child = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(child);
    try std.testing.expect(std.mem.indexOf(u8, child, "beta.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "\u{f15b}") != null);
    // Default `onHover`: no guide until the pointer is inside the list.
    try std.testing.expect(std.mem.indexOf(u8, child, "│") == null);

    const move = ui.MouseEvent{ .kind = .move, .x = 2, .y = 1, .button = .left };
    try std.testing.expect(sidebar.handleMouse(&move));
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const hovered_child = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(hovered_child);
    try std.testing.expect(std.mem.indexOf(u8, hovered_child, "│") != null);
}

test "explorer tree sidebar: overflowing labels preserve indentation and show ellipsis" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    for ([_][]const u8{ "src/gallery_qualification.zig", "src/gallery_qualification_tests.zig", "src/main.zig" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    var home = ui.KeyEvent{ .key = .home };
    _ = try sidebar.handleKey(&home);
    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 4), sidebar.count());

    const label_col = label_offset + sidebar.indent_cells;
    const exact_width = label_col + "gallery_qualification.zig".len;
    for ([_]struct { width: usize, height: usize }{
        .{ .width = 24, .height = 6 },
        .{ .width = 21, .height = 6 },
        .{ .width = exact_width, .height = 6 },
        .{ .width = 40, .height = 6 },
        .{ .width = 24, .height = 3 }, // A vertical scrollbar consumes one cell.
    }) |viewport| {
        try ui_window.resize(viewport.width, viewport.height);
        try sidebar.mount(parent);
        try sidebar.render(ui.Rect.fromFloats(0, 0, @floatFromInt(viewport.width), @floatFromInt(viewport.height)), true, .{ .show_header = false });
        try ui_window.paintFrame();
        const painted = ui_window.grid();
        const content_width = ui.ScrollView.contentWidth(viewport.width, viewport.height, sidebar.count());
        for (1..@min(4, viewport.height)) |row| {
            try std.testing.expectEqual(@as(u32, 0xF15B), painted.cluster[painted.index(label_col - 2, row)]);
            try std.testing.expectEqual(@as(u32, if (row == 3) 'm' else 'g'), painted.cluster[painted.index(label_col, row)]);
        }
        for (1..3) |row| {
            const name = sidebar.renderedItem(row).?.name;
            const label = try painted.rowText(allocator, row);
            defer allocator.free(label);
            if (name.len > content_width - label_col) {
                try std.testing.expectEqual(@as(u32, ui.text.ellipsis), painted.cluster[painted.index(content_width - 1, row)]);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, label, name) != null);
                try std.testing.expect(std.mem.indexOf(u8, label, "…") == null);
            }
        }
    }
}

test "explorer tree sidebar: row text keeps the theme side bar background" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const color_theme = @import("../../../../services/themes/common/colorThemeData.zig");
    const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "alpha");
    var file = try tmp.dir.createFile(io, "z.txt", .{});
    try file.writeStreamingAll(io, "z");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test", &.{
        .{ "sideBar.background", "#123456" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    sidebar.setThemeColors(&palette);

    try ui_window.resize(24, 6);
    var home = ui.KeyEvent{ .key = .home };
    _ = try sidebar.handleKey(&home);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 6), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const painted = ui_window.grid();

    const file_row = try painted.rowText(allocator, 1);
    defer allocator.free(file_row);
    try std.testing.expect(std.mem.indexOf(u8, file_row, "z.txt") != null);

    // Every cell of the unselected file row keeps the side bar background.
    // Painting the label with an unset background resets those cells to the
    // terminal default and shows a differently colored rectangle behind it.
    const side_bar_bg = ui.cell.packColor(palette.color("sideBar.background", .{ 0, 0, 0 }));
    for (0..24) |col| {
        try std.testing.expectEqual(side_bar_bg, painted.bg[painted.index(col, 1)]);
    }

    // The selected first row keeps the active selection background.
    const selection_bg = ui.cell.packColor(palette.color("list.activeSelectionBackground", .{ 55, 65, 80 }));
    try std.testing.expectEqual(selection_bg, painted.bg[painted.index(0, 0)]);
}

test "explorer tree sidebar: wheel scrolls the tree viewport" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for (0..12) |i| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "f{d:0>2}.txt", .{i});
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(@as(usize, 12), sidebar.count());
    try ui_window.resize(24, 6);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 6), true, .{});
    try ui_window.paintFrame();
    try std.testing.expect(ui_window.grid().bg[ui_window.grid().index(23, 1)] != 0);
    const before = sidebar.tree.scrollTop();

    const wheel = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 2, .delta_y = 1 };
    try std.testing.expect(sidebar.handleMouse(&wheel));
    try std.testing.expect(sidebar.tree.scrollTop() > before);
}

test "explorer tree sidebar: revealPath expands ancestors and selects the file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "alpha/beta");
    var file = try tmp.dir.createFile(io, "alpha/beta/deep.txt", .{});
    try file.writeStreamingAll(io, "deep");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    const path = try std.fmt.allocPrint(allocator, "{s}/alpha/beta/deep.txt", .{root});
    defer allocator.free(path);
    try sidebar.revealPath(path);
    pumpSidebar(sidebar, io);

    const selected = sidebar.selectedNode().?;
    try std.testing.expectEqualStrings("deep.txt", selected.name);
    try std.testing.expect(sidebar.isExpanded(selected.parent.?));
    try std.testing.expect(sidebar.isExpanded(selected.parent.?.parent.?));
}

test "explorer tree sidebar: workbench.tree.expandMode controls directory expansion" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/alpha");
    var settings = try tmp.dir.createFile(io, "settings.json", .{});
    try settings.writeStreamingAll(io, "{}");
    settings.close(io);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/ws", .{tmp.sub_path});
    defer allocator.free(root);
    const settings_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/settings.json", .{tmp.sub_path});
    defer allocator.free(settings_path);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{
        .user_settings_paths = &.{settings_path},
    });
    defer configuration.deinit();
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    try lists.bindConfiguration(configuration.interface());
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    var editors: IEditorService = undefined;
    try sidebar.registerList(&lists, &editors);
    pumpSidebar(sidebar, io);

    try ui_window.resize(24, 6);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 6), true, .{});
    try ui_window.paintFrame();

    const alpha = sidebar.selectedNode().?;
    try std.testing.expectEqualStrings("alpha", alpha.name);

    // The default singleClick mode toggles a directory from its row as well
    // as from its twistie.
    try std.testing.expect(!sidebar.tree.tree.view.options.expand_only_on_twistie_click);
    _ = try sidebar.handleClick(5, 1);
    pumpSidebar(sidebar, io);
    try std.testing.expect(sidebar.isExpanded(alpha));
    _ = try sidebar.handleClick(2, 1);
    pumpSidebar(sidebar, io);
    try std.testing.expect(!sidebar.isExpanded(alpha));

    try configuration.updateValue("workbench.tree.expandMode", .{ .string = "doubleClick" }, .USER);
    try std.testing.expect(sidebar.tree.tree.view.options.expand_only_on_twistie_click);
    _ = try sidebar.handleClick(5, 1);
    pumpSidebar(sidebar, io);
    try std.testing.expect(!sidebar.isExpanded(alpha));
    var double_click = ui.MouseEvent{ .kind = .down, .x = 5, .y = 1, .button = .left, .detail = 2 };
    try std.testing.expect(try sidebar.handleBodyMouse(&double_click));
    pumpSidebar(sidebar, io);
    try std.testing.expect(sidebar.isExpanded(alpha));
    _ = try sidebar.handleClick(2, 1);
    pumpSidebar(sidebar, io);
    try std.testing.expect(!sidebar.isExpanded(alpha));

    try configuration.updateValue("workbench.tree.expandMode", .{ .string = "singleClick" }, .USER);
    try std.testing.expect(!sidebar.tree.tree.view.options.expand_only_on_twistie_click);
    _ = try sidebar.handleClick(5, 1);
    pumpSidebar(sidebar, io);
    try std.testing.expect(sidebar.isExpanded(alpha));

    try configuration.updateValue("workbench.tree.indent", .{ .integer = 4 }, .USER);
    try std.testing.expectEqual(@as(usize, 4), sidebar.indent_cells);
    try std.testing.expectEqual(@as(usize, 4), sidebar.tree.tree.view.options.indent);
    try configuration.updateValue("workbench.tree.renderIndentGuides", .{ .string = "always" }, .USER);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.always, sidebar.render_indent_guides);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.always, sidebar.tree.tree.view.options.render_indent_guides);
    try std.testing.expect(sidebar.tree.tree.view.options.enable_sticky_scroll);
    try configuration.updateValue("workbench.tree.enableStickyScroll", .{ .bool = false }, .USER);
    try std.testing.expect(!sidebar.tree.tree.view.options.enable_sticky_scroll);
}

test "explorer tree sidebar: sort order comes from settings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".minecode");
    var settings = try tmp.dir.createFile(io, ".minecode/settings.json", .{});
    try settings.writeStreamingAll(io, "{\"explorer.sortOrder\": \"type\"}");
    settings.close(io);
    var zig_file = try tmp.dir.createFile(io, "a.zig", .{});
    try zig_file.writeStreamingAll(io, "x");
    zig_file.close(io);
    var txt_file = try tmp.dir.createFile(io, "z.txt", .{});
    try txt_file.writeStreamingAll(io, "x");
    txt_file.close(io);

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(explorer.SortOrder.Type, sidebar.sort_order);
    try std.testing.expectEqualStrings(".minecode", sidebar.renderedItem(0).?.name);
    try std.testing.expectEqualStrings("z.txt", sidebar.renderedItem(1).?.name);
    try std.testing.expectEqualStrings("a.zig", sidebar.renderedItem(2).?.name);
}

test "explorer tree sidebar: tree filter hides ignored children without dropping them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var ignore = try tmp.dir.createFile(io, ".gitignore", .{});
    try ignore.writeStreamingAll(io, "ignored.txt\n");
    ignore.close(io);
    var ignored = try tmp.dir.createFile(io, "ignored.txt", .{});
    try ignored.writeStreamingAll(io, "x");
    ignored.close(io);
    var visible = try tmp.dir.createFile(io, "visible.txt", .{});
    try visible.writeStreamingAll(io, "x");
    visible.close(io);

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(@as(usize, 2), sidebar.count());
    try std.testing.expectEqualStrings(".gitignore", sidebar.renderedItem(0).?.name);
    try std.testing.expectEqualStrings("visible.txt", sidebar.renderedItem(1).?.name);
}

test "explorer tree sidebar: compactFolders compresses single-child chains" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/b/c");
    var file = try tmp.dir.createFile(io, "a/b/c/deep.txt", .{});
    try file.writeStreamingAll(io, "deep");
    file.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expect(sidebar.compression_enabled);
    try std.testing.expectEqual(@as(usize, 1), sidebar.count());
    try std.testing.expectEqualStrings("a", sidebar.selectedNode().?.name);

    try ui_window.resize(24, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();

    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 2), sidebar.count());
    try std.testing.expectEqualStrings("c", sidebar.renderedItem(0).?.name);
    try std.testing.expectEqualStrings("deep.txt", sidebar.renderedItem(1).?.name);

    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();
    const compressed_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(compressed_row);
    try std.testing.expect(std.mem.indexOf(u8, compressed_row, "a/b/c") != null);
    try std.testing.expect(std.mem.indexOf(u8, compressed_row, "▾") != null);

    var left = ui.KeyEvent{ .key = .left };
    _ = try sidebar.handleKey(&left);
    try std.testing.expectEqual(@as(usize, 1), sidebar.count());
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();
    const collapsed_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(collapsed_row);
    try std.testing.expect(std.mem.indexOf(u8, collapsed_row, "a/b/c") != null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed_row, "▸") != null);

    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 2), sidebar.count());
}

test "explorer tree sidebar: compactFolders false keeps folders separate" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".minecode");
    var settings = try tmp.dir.createFile(io, ".minecode/settings.json", .{});
    try settings.writeStreamingAll(io, "{\"explorer.compactFolders\": false}");
    settings.close(io);
    try tmp.dir.createDirPath(io, "a/b/c");
    var file = try tmp.dir.createFile(io, "a/b/c/deep.txt", .{});
    try file.writeStreamingAll(io, "deep");
    file.close(io);

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expect(!sidebar.compression_enabled);
    // `.minecode` (which holds the setting) and `a` are the top-level rows.
    try std.testing.expectEqual(@as(usize, 2), sidebar.count());

    try ui_window.resize(24, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();

    const a_item = sidebar.model.roots.items[0].getChild("a").?;
    sidebar.tree.setSelectionElement(a_item);

    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 3), sidebar.count());
    try std.testing.expectEqualStrings("a", sidebar.renderedItem(1).?.name);
    try std.testing.expectEqualStrings("b", sidebar.renderedItem(2).?.name);

    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 4), sidebar.count());
    try std.testing.expectEqualStrings("c", sidebar.renderedItem(3).?.name);

    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(@as(usize, 5), sidebar.count());
    try std.testing.expectEqualStrings("deep.txt", sidebar.renderedItem(4).?.name);

    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{});
    try ui_window.paintFrame();
    const second_row = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(second_row);
    try std.testing.expect(std.mem.indexOf(u8, second_row, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_row, "/") == null);
}

test "explorer tree sidebar: compressed paths keep the tree filter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var ignore = try tmp.dir.createFile(io, ".gitignore", .{});
    try ignore.writeStreamingAll(io, "ignored.txt\n");
    ignore.close(io);
    try tmp.dir.createDirPath(io, "a/b/c");
    var hidden = try tmp.dir.createFile(io, "a/b/c/ignored.txt", .{});
    try hidden.writeStreamingAll(io, "hidden");
    hidden.close(io);
    var visible = try tmp.dir.createFile(io, "a/b/c/visible.txt", .{});
    try visible.writeStreamingAll(io, "visible");
    visible.close(io);

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(@as(usize, 2), sidebar.count());
    sidebar.tree.setSelectionElement(sidebar.model.roots.items[0].getChild("a").?);

    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    pumpSidebar(sidebar, io);

    try std.testing.expectEqual(@as(usize, 3), sidebar.count());
    try std.testing.expectEqualStrings("c", sidebar.renderedItem(0).?.name);
    try std.testing.expectEqualStrings("visible.txt", sidebar.renderedItem(1).?.name);
    try std.testing.expectEqualStrings(".gitignore", sidebar.renderedItem(2).?.name);
}

test "explorer tree sidebar: expansion reads directories on the async Io" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "alpha");
    var nested = try tmp.dir.createFile(io, "alpha/beta.txt", .{});
    try nested.writeStreamingAll(io, "b");
    nested.close(io);

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();

    var async_state = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer async_state.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue.initWithWorkerIo(&async_state);

    const sidebar = try Sidebar.initWithAsyncIo(allocator, io, window.io, context, configuration.interface(), &window);
    defer sidebar.deinit();
    pumpWindowSidebar(sidebar, &window);

    var home = ui.KeyEvent{ .key = .home };
    _ = try sidebar.handleKey(&home);
    const alpha = sidebar.selectedNode().?;
    try std.testing.expect(!sidebar.isExpanded(alpha));

    var right = ui.KeyEvent{ .key = .right };
    _ = try sidebar.handleKey(&right);
    try std.testing.expect(sidebar.hasPendingLoad());
    try std.testing.expect(sidebar.isExpanded(alpha));
    try std.testing.expect(!alpha.is_directory_resolved);
    try std.testing.expectEqual(@as(usize, 1), sidebar.count());

    pumpWindowSidebar(sidebar, &window);
    try std.testing.expect(!sidebar.hasPendingLoad());
    try std.testing.expect(sidebar.isExpanded(alpha));
    try std.testing.expect(alpha.is_directory_resolved);
    try std.testing.expect(alpha.getChild("beta.txt") != null);
}

test "explorer tree sidebar: async expansion resolves a symbolic link directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "real");
    var inner = try tmp.dir.createFile(io, "real/inner.txt", .{});
    try inner.writeStreamingAll(io, "inside");
    inner.close(io);
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();

    var async_state = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer async_state.deinit();
    var window = @import("../../../../../base/common/windowDispatch.zig").Queue.initWithWorkerIo(&async_state);

    const sidebar = try Sidebar.initWithAsyncIo(allocator, io, window.io, context, configuration.interface(), &window);
    defer sidebar.deinit();
    pumpWindowSidebar(sidebar, &window);

    const link = sidebar.model.roots.items[0].getChild("link").?;
    try std.testing.expect(link.is_directory);
    sidebar.tree.setSelectionElement(link);

    _ = try sidebar.handleKey(&.{ .key = .right });
    try std.testing.expect(sidebar.hasPendingLoad());

    var waited: usize = 0;
    while (sidebar.hasPendingLoad() and waited < 2000) : (waited += 1) {
        _ = window.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io));
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(!sidebar.hasPendingLoad());
    try std.testing.expect(sidebar.isExpanded(link));
    try std.testing.expect(link.is_directory_resolved);
    const inner_child = link.getChild("inner.txt").?;
    try std.testing.expect(!inner_child.is_directory);
    try std.testing.expect(!inner_child.is_symbolic_link);
}

test "explorer tree sidebar: symbolic link directories render and expand" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "real");
    var inner = try tmp.dir.createFile(io, "real/inner.txt", .{});
    try inner.writeStreamingAll(io, "inside");
    inner.close(io);
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    const link = sidebar.model.roots.items[0].getChild("link").?;
    try std.testing.expect(link.is_directory);
    try std.testing.expect(link.is_symbolic_link);

    // The link row paints the folder twistie and the folder glyph instead of
    // the generic file icon it used before resolving the target type.
    try ui_window.resize(24, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const link_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(link_row);
    try std.testing.expect(std.mem.indexOf(u8, link_row, "link") != null);
    try std.testing.expect(std.mem.indexOf(u8, link_row, "▸") != null);
    try std.testing.expect(std.mem.indexOf(u8, link_row, "\u{f07b}") != null);

    sidebar.tree.setSelectionElement(link);
    _ = try sidebar.handleKey(&.{ .key = .right });
    pumpSidebar(sidebar, io);
    try std.testing.expect(sidebar.isExpanded(link));
    try std.testing.expect(link.getChild("inner.txt") != null);

    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const link_expanded_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(link_expanded_row);
    try std.testing.expect(std.mem.indexOf(u8, link_expanded_row, "▾") != null);
    try std.testing.expect(std.mem.indexOf(u8, link_expanded_row, "\u{f07c}") != null);
    const inner_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(inner_row);
    try std.testing.expect(std.mem.indexOf(u8, inner_row, "inner.txt") != null);

    // Files under the link keep the link path, so the editor reads the target
    // through it like any other file.
    sidebar.tree.setSelectionElement(link.getChild("inner.txt").?);
    switch (try sidebar.handleKey(&.{ .key = .enter })) {
        .open => |path| {
            const expected = try std.fs.path.join(allocator, &.{ root, "link", "inner.txt" });
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, path);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "explorer tree sidebar: sticky headers pin folder ancestors" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Three folder levels with a sibling in each folder so `compactFolders`
    // keeps them as separate rows instead of compressing the chain.
    try tmp.dir.createDirPath(io, "aaa/bbb/ccc");
    var file_a = try tmp.dir.createFile(io, "aaa/a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);
    var file_b = try tmp.dir.createFile(io, "aaa/bbb/b.txt", .{});
    try file_b.writeStreamingAll(io, "b");
    file_b.close(io);
    for (0..12) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/ccc/f{d:0>2}.txt", .{i});
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try ui_window.resize(32, 8);
    // Lay the tree out once so the selection reveal knows the viewport height,
    // like the workbench's render-before-reveal ordering.
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();

    const deep = try std.fs.path.join(allocator, &.{ root, "aaa", "bbb", "ccc", "f11.txt" });
    defer allocator.free(deep);
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();

    try std.testing.expectEqual(@as(usize, 3), sidebar.tree.stickyScrollNodes().len);
    const row0 = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(row0);
    const row1 = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(row1);
    const row2 = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(row2);
    const row3 = try ui_window.grid().rowText(allocator, 3);
    defer allocator.free(row3);
    try std.testing.expect(std.mem.indexOf(u8, row0, "aaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, row1, "bbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, row2, "ccc") != null);
    // Row 0-2 are sticky copies of the ancestors; the list starts at f04.
    try std.testing.expect(std.mem.indexOf(u8, row3, "f07.txt") != null);

    // Focus enters the sticky widget with Tab and Enter reveals the sticky
    // folder in the tree instead of opening a file (`list.stickyScrollselect`).
    var tab = ui.KeyEvent{ .key = .tab };
    switch (try sidebar.handleKey(&tab)) {
        .handled => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(sidebar.tree.stickyScrollFocused());
    var enter = ui.KeyEvent{ .key = .enter };
    switch (try sidebar.handleKey(&enter)) {
        .handled => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(!sidebar.tree.stickyScrollFocused());
    try std.testing.expectEqualStrings("aaa", sidebar.selectedNode().?.name);

    // Selecting a row that is already visible must not move the viewport, and
    // the auto-reveal that follows opening it must not move it either.
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const scroll_before_file_click = sidebar.tree.scrollTop();
    const clicked = try sidebar.handleClick(10, 3);
    try std.testing.expect(clicked != null);
    try std.testing.expectEqual(scroll_before_file_click, sidebar.tree.scrollTop());
    try sidebar.revealPath(clicked.?);
    pumpSidebar(sidebar, io);
    try std.testing.expectEqual(scroll_before_file_click, sidebar.tree.scrollTop());

    // Clicking a sticky row jumps to the node and selects it in the list,
    // matching upstream `handleStickyScrollMouseEvent`.
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const down = ui.MouseEvent{ .kind = .down, .x = 10, .y = 1, .button = .left };
    try std.testing.expect(sidebar.handleMouse(&down));
    try std.testing.expect(!sidebar.tree.stickyScrollFocused());
    try std.testing.expectEqualStrings("bbb", sidebar.selectedNode().?.name);
    try std.testing.expect(sidebar.isExpanded(sidebar.selectedNode().?));
    const click = try sidebar.handleClick(10, 1);
    try std.testing.expect(click == null);

    // Clicking the sticky row's twistie also toggles the folder.
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    const ccc = sidebar.selectedNode().?.parent.?;
    try std.testing.expectEqualStrings("ccc", ccc.name);
    try std.testing.expect(sidebar.isExpanded(ccc));
    _ = try sidebar.handleClick(6, 2);
    try std.testing.expect(!sidebar.isExpanded(ccc));
}

test "explorer tree sidebar: sticky headers honor the tree settings" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var disabled_window = try ui.Window.init(allocator, .{ .cols = 32, .rows = 8 });
    defer disabled_window.deinit();
    const disabled_parent = try disabled_window.document().createElement(.div);
    disabled_window.document().setRoot(disabled_parent);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var settings = try tmp.dir.createFile(io, "settings.json", .{});
    try settings.writeStreamingAll(io, "{\"workbench.tree.stickyScrollMaxItemCount\": 1}");
    settings.close(io);
    try tmp.dir.createDirPath(io, "aaa/bbb/ccc");
    var file_a = try tmp.dir.createFile(io, "aaa/a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);
    var file_b = try tmp.dir.createFile(io, "aaa/bbb/b.txt", .{});
    try file_b.writeStreamingAll(io, "b");
    file_b.close(io);
    for (0..12) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/ccc/f{d:0>2}.txt", .{i});
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const settings_path = try std.fs.path.join(allocator, &.{ root, "settings.json" });
    defer allocator.free(settings_path);
    const configuration = try ConfigurationService.init(allocator, io, context, .{
        .user_settings_paths = &.{settings_path},
    });
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try ui_window.resize(32, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();

    const deep = try std.fs.path.join(allocator, &.{ root, "aaa", "bbb", "ccc", "f11.txt" });
    defer allocator.free(deep);
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    try std.testing.expectEqual(@as(usize, 1), sidebar.tree.stickyScrollNodes().len);
    const row0 = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(row0);
    // The overflow chain renders as one compressed sticky row.
    try std.testing.expect(std.mem.indexOf(u8, row0, "aaa/bbb/ccc") != null);

    // `workbench.tree.enableStickyScroll: false` removes the widget entirely.
    var disabled_settings = try tmp.dir.createFile(io, "settings_off.json", .{});
    try disabled_settings.writeStreamingAll(io, "{\"workbench.tree.enableStickyScroll\": false}");
    disabled_settings.close(io);
    const disabled_path = try std.fs.path.join(allocator, &.{ root, "settings_off.json" });
    defer allocator.free(disabled_path);
    const disabled_configuration = try ConfigurationService.init(allocator, io, context, .{
        .user_settings_paths = &.{disabled_path},
    });
    defer disabled_configuration.deinit();
    const disabled_sidebar = try Sidebar.init(allocator, io, context, disabled_configuration);
    defer disabled_sidebar.deinit();
    pumpSidebar(disabled_sidebar, io);
    try disabled_sidebar.mount(disabled_parent);
    try disabled_sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try disabled_window.paintFrame();
    try disabled_sidebar.revealPath(deep);
    pumpSidebar(disabled_sidebar, io);
    try disabled_sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try disabled_window.paintFrame();
    try std.testing.expectEqual(@as(usize, 0), disabled_sidebar.tree.stickyScrollNodes().len);
}

test "explorer tree sidebar: sticky rows use a header tint and a themed bottom border" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const color_theme = @import("../../../../services/themes/common/colorThemeData.zig");
    const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "aaa/bbb/ccc");
    var file_a = try tmp.dir.createFile(io, "aaa/a.txt", .{});
    try file_a.writeStreamingAll(io, "a");
    file_a.close(io);
    var file_b = try tmp.dir.createFile(io, "aaa/bbb/b.txt", .{});
    try file_b.writeStreamingAll(io, "b");
    file_b.close(io);
    for (0..12) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "aaa/bbb/ccc/f{d:0>2}.txt", .{i});
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test", &.{
        .{ "sideBar.background", "#101010" },
        .{ "sideBarSectionHeader.background", "#202020" },
        .{ "sideBarStickyScroll.border", "#abcdef" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    sidebar.setThemeColors(&palette);

    try ui_window.resize(32, 8);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();

    const deep = try std.fs.path.join(allocator, &.{ root, "aaa", "bbb", "ccc", "f11.txt" });
    defer allocator.free(deep);
    try sidebar.revealPath(deep);
    pumpSidebar(sidebar, io);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    try std.testing.expectEqual(@as(usize, 3), sidebar.tree.stickyScrollNodes().len);

    // Pinned rows use the section-header tint, while a normal row keeps the
    // side bar background.
    const sticky_bg = ui.cell.packColor(palette.color("sideBarSectionHeader.background", .{ 0, 0, 0 }));
    const side_bar_bg = ui.cell.packColor(palette.color("sideBar.background", .{ 0, 0, 0 }));
    const painted = ui_window.grid();
    try std.testing.expectEqual(sticky_bg, painted.bg[painted.index(0, 0)]);
    try std.testing.expectEqual(sticky_bg, painted.bg[painted.index(0, 2)]);
    try std.testing.expectEqual(side_bar_bg, painted.bg[painted.index(0, 3)]);

    // Without the cell-border protocol there is no border attribute; a themed
    // border falls back to underlining the bottom pinned row so the separator
    // still draws on an existing row. Rows above it and the list rows below
    // are untouched.
    try std.testing.expectEqual(@as(u16, 0), painted.borderIdAt(0, 2));
    try std.testing.expect(painted.attrs[painted.index(0, 2)] & ui.cell.Attr.underline != 0);
    try std.testing.expectEqual(@as(u16, 0), painted.attrs[painted.index(0, 1)] & ui.cell.Attr.underline);
    try std.testing.expectEqual(@as(u16, 0), painted.attrs[painted.index(0, 3)] & ui.cell.Attr.underline);
    ui_window.setCellBorders(true);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{
        .show_header = false,
        .cell_borders = true,
    });
    try ui_window.paintFrame();
    const bordered = ui_window.grid();
    const border = bordered.borderSetAt(0, 2);
    try std.testing.expect(border.count > 0);
    var has_bottom = false;
    for (border.groups[0..border.count]) |group| {
        if (group.mask & ui.cell_border.Segment.bottom != 0) has_bottom = true;
    }
    try std.testing.expect(has_bottom);
    try std.testing.expectEqual(@as(u16, 0), bordered.borderIdAt(0, 3));
    // The cell-border path replaces the underline fallback.
    try std.testing.expectEqual(@as(u16, 0), bordered.attrs[bordered.index(0, 2)] & ui.cell.Attr.underline);

    // Upstream registers `sideBarStickyScroll.border` with a null default, so
    // a theme without the id draws no separator at all: no cell border and no
    // underline fallback on the pinned rows.
    sidebar.setThemeColors(null);
    ui_window.setCellBorders(false);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{ .show_header = false });
    try ui_window.paintFrame();
    try std.testing.expectEqual(@as(u16, 0), ui_window.grid().attrs[ui_window.grid().index(0, 2)] & ui.cell.Attr.underline);
    ui_window.setCellBorders(true);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 32, 8), true, .{
        .show_header = false,
        .cell_borders = true,
    });
    try ui_window.paintFrame();
    try std.testing.expectEqual(@as(u16, 0), ui_window.grid().borderIdAt(0, 2));
}

test "explorer tree sidebar: optimal width reserves the scrollbar column" {
    var ui_window = try ui.Window.init(std.testing.allocator, .{ .cols = 100, .rows = 40 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        try file.writeStreamingAll(io, "x");
        file.close(io);
    }

    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    const configuration = try ConfigurationService.init(allocator, io, context, .{});
    defer configuration.deinit();
    const sidebar = try Sidebar.init(allocator, io, context, configuration);
    defer sidebar.deinit();
    pumpSidebar(sidebar, io);

    try ui_window.resize(24, 6);
    try sidebar.mount(parent);
    try sidebar.render(ui.Rect.fromFloats(0, 0, 24, 6), true, .{});
    try ui_window.paintFrame();

    const count = sidebar.count();
    try std.testing.expect(count > 2);
    const complete = sidebar.getOptimalWidth(count);
    const overflow = sidebar.getOptimalWidth(2);

    try std.testing.expect(complete > 0);
    try std.testing.expectEqual(ui.ScrollView.optimalWidth(complete, 2, count), overflow);
    try std.testing.expect(ui.ScrollView.contentWidth(overflow + 1, 2, count) >= complete);
    try std.testing.expectEqual(@as(usize, 0), sidebar.getOptimalWidth(0));
}
