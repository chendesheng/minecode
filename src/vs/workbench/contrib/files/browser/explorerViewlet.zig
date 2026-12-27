// Port of the Explorer view-container registration in
// src/vs/workbench/contrib/files/browser/explorerViewlet.ts.
// The terminal's existing activity ID is the native alias for VIEWLET_ID.
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");

pub fn registerViewContainer(registry: *views.ViewContainersRegistry, keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService) !void {
    _ = try registry.register(.{
        .id = "explorer",
        .visibility_key = try keys.createKey("explorerViewletVisible", .{ .boolean = false }),
        .title = "Explorer",
        .storage_id = "workbench.explorer.views.state",
        .icon = .{ .theme_icon = codicons.Codicon.files, .fallback = "E", .nerd = "\u{f07b}" },
        .order = 0,
    }, .sidebar, .{ .is_default = true });
}

pub fn registerViews(registry: *views.ViewsRegistry, owner: *ExplorerViewPaneContainer) !void {
    // The terminal retains its existing single folders pane in both empty
    // and folder workspaces; Open Editors/EmptyView remain unported.
    try registry.registerViews(&.{.{ .id = "explorer", .ctor_descriptor = views.ViewFactory.bind(owner, ExplorerViewPaneContainer.pane), .name = "Explorer", .order = 0, .weight = 70, .can_toggle_visibility = false }}, "explorer");
}

const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const pane_composite = @import("../../../services/panecomposite/browser/panecomposite.zig");

pub const show_explorer_action: Action2 = .{
    .command = .{ .id = "workbench.view.explorer", .title = "Show Explorer", .category = "View" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = showExplorer,
};

fn showExplorer(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(pane_composite.pane_composite_part_service_id);
    _ = try service.openPaneComposite("explorer", .sidebar, true);
}

const std = @import("std");
const ui = @import("ui");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const ExplorerContextKeys = @import("views/explorerView.zig").ExplorerContextKeys;
const part = @import("../../../browser/parts/sidebar/sidebarPart.zig");
const containers = @import("../../../browser/parts/views/viewPaneContainer.zig");
const Pane = containers.Pane;
const Model = @import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel;
const Descriptors = @import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService;

pub const ExplorerViewPaneContainer = struct {
    view: ?*Sidebar = null,
    services: ViewServices,
    folders_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    menus: *part.SidebarViewMenus,
    cell_borders: *const bool,
    sidebar: *part.SidebarPart,
    descriptors: *Descriptors,
    model: Model = undefined,
    container: ?*containers.ViewPaneContainer = null,
    context_keys: ?ExplorerContextKeys = null,

    pub fn create(self: *@This()) !void {
        self.context_keys = try ExplorerContextKeys.create(self.services.context_keys);
        self.model = Model.init(self.sidebar.allocator, .{ .id = "explorer", .title = "Explorer", .icon = "E" });
        errdefer self.model.deinit();
        self.folders_listener = try self.services.workspace.on_did_change_workspace_folders.listenSignal(self, onFoldersChanged);
        errdefer {
            self.folders_listener.?.dispose();
            self.folders_listener = null;
        }
        self.container = try self.sidebar.createViewPaneContainer(self.descriptors, &self.model, null);
    }

    // A workspace replacement invalidates the local directory jobs and
    // roots. Only a visible Explorer should start a new tree immediately.
    fn onFoldersChanged(self: *@This()) !void {
        self.disposeView();
        const owner = self.descriptors.getViewContainerByViewId(Sidebar.ID) orelse return;
        const container = self.sidebar.getViewPaneContainer(owner.container.id) orelse return;
        if (container.visible and owner.isVisible(Sidebar.ID)) try createView(self);
    }

    fn disposeView(self: *@This()) void {
        if (self.context_keys) |*keys| keys.reset();
        const view = self.view orelse return;
        self.view = null;
        view.deinit();
    }

    pub fn deinit(self: *@This()) void {
        if (self.folders_listener) |listener| listener.dispose();
        self.folders_listener = null;
        self.disposeView();
        if (self.container) |container| {
            self.sidebar.disposeViewPaneContainer(self.descriptors, container);
            self.model.deinit();
            self.container = null;
        }
    }

    pub const ViewServices = struct {
        io: std.Io,
        async_io: std.Io,
        workspace: *@import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService,
        window: *@import("../../../../base/common/windowDispatch.zig").Queue,
        lists: *@import("../../../../platform/list/browser/listService.zig").ListService,
        editors: *const @import("../../../services/editor/common/editorService.zig").IEditorService,
        settings: @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService,
        palette: *const ?*@import("../../../browser/themeColors.zig").ThemeColors,
        color_changes: *@import("../../../browser/themeColors.zig").ColorChanges,
        theme_service: *const ?*@import("../../../services/themes/browser/workbenchThemeService.zig").ThemeService,
        context_keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService,
        files_configuration: *@import("../../../services/filesConfiguration/common/filesConfigurationService.zig").FilesConfigurationService,
        files: *const @import("../../../../platform/files/common/files.zig").IFileService,
        host: @import("../../../services/host/browser/host.zig").IHostService,
        menu_service: *@import("../../../../platform/actions/common/menuService.zig").MenuService,
        context_menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        editor_resolver: *const @import("../../../services/editor/common/editorResolverService.zig").IEditorResolverService,
        clipboard: *const @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService,
    };

    fn createView(context: *anyopaque) !void {
        const self = fromContext(context);
        const services = self.services;
        if (self.view != null) return;
        const view = try Sidebar.initWithAsyncIo(self.sidebar.allocator, services.io, services.async_io, services.workspace, services.settings, services.window);
        errdefer view.deinit();
        try view.attachContext(self.context_keys.?, services.files_configuration, services.files);
        view.attachContextMenu(services.menu_service, services.context_menu, services.context_keys, services.editor_resolver.*, services.clipboard.*);
        try view.attachHostService(services.host);
        if (self.context_keys) |*keys| {
            const visible = if (self.container) |container| container.isBodyVisible("explorer") else false;
            keys.folders_view_visible.set(.{ .boolean = visible });
        }
        try view.registerList(services.lists, services.editors);
        try view.attachEditorService(services.editors, services.settings);
        view.theme_service = services.theme_service.*;
        view.color_listener = try @import("../../../browser/themeColors.zig").bind(services.color_changes, services.palette.*, view);
        self.view = view;
    }

    const Input = Pane.Input(Sidebar, get);
    fn get(context: *anyopaque) ?*Sidebar {
        return fromContext(context).view;
    }

    fn fromContext(context: *anyopaque) *@This() {
        return @ptrCast(@alignCast(context));
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        fromContext(context).menus.runTitleAction(id, null);
    }

    pub fn pane(self: *@This()) Pane {
        return .{
            .run_title_action = runTitleAction,
            .id = "explorer",
            .title = "Explorer",
            .context = self,
            .mount = explorerPaneMount,
            .render_body = explorerPaneRenderBody,
            .create_view = createView,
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
            .title_actions = explorerPaneTitleActions,
            .set_body_visible = explorerPaneBodyVisible,
        };
    }
    fn explorerPaneMount(context: *anyopaque, parent: *ui.Node) !void {
        const self = fromContext(context);
        if (self.view) |sidebar| try sidebar.mount(parent);
    }

    fn explorerPaneRenderBody(context: *anyopaque, rect: ui.Rect, focused: bool) !void {
        const self = fromContext(context);
        const sidebar = self.view orelse return;
        try sidebar.render(rect, focused, .{
            .show_header = false,
            .cell_borders = self.cell_borders.*,
        });
    }

    fn explorerPaneBodyVisible(context: *anyopaque, visible: bool) void {
        const self = fromContext(context);
        if (self.context_keys) |*keys| keys.folders_view_visible.set(.{ .boolean = visible });
        if (!visible) return;
        if (self.view) |sidebar| sidebar.selectActiveFile() catch {};
    }

    fn explorerPaneTitleActions(_: *anyopaque) []const views.TitleAction {
        return &explorer_title_actions;
    }
};

const explorer_title_actions = [_]views.TitleAction{
    .{
        .id = "workbench.files.action.createFileFromExplorer",
        .label = "New File...",
        .icon = terminal_icon.codicon(codicons.Codicon.newFile, "+"),
    },
    .{
        .id = "workbench.files.action.createFolderFromExplorer",
        .label = "New Folder...",
        .icon = terminal_icon.codicon(codicons.Codicon.newFolder, "+"),
    },
};
