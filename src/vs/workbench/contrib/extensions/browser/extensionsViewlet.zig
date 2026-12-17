// Port of `src/vs/workbench/contrib/extensions/browser/extensionsViewlet.ts`.
// The query chooses registered panes; the container-level search header is
// shared across all panes. Local built-ins use the three upstream categories.
// Terminal adaptation: the generic ViewPaneContainer lays out retained cell
// panes and its fixed search header instead of browser elements.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const views = @import("../../../common/views.zig");
const SidebarPart = @import("../../../browser/parts/sidebar/sidebarPart.zig").SidebarPart;
const ViewDescriptorService = @import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService;
const ViewContainerModel = @import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel;
const pane_container = @import("../../../browser/parts/views/viewPaneContainer.zig");
const Pane = pane_container.Pane;
const view_mod = @import("extensionsViews.zig");
const ExtensionsListView = view_mod.ExtensionsListView;
const service_mod = @import("extensionsWorkbenchService.zig");
const model = @import("../common/extensions.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");

const Mode = enum { installed, search_installed, marketplace, enabled, disabled, builtin_features, builtin_themes, builtin_languages, outdated, recently_updated, recommended, popular, search_recommended, restart_required };
const descriptors_list = [_]views.ViewDescriptor{
    .{ .id = "workbench.views.extensions.installed", .name = "Installed", .order = 1, .weight = 100, .can_toggle_visibility = false, .can_move = false },
    .{ .id = "workbench.views.extensions.searchInstalled", .name = "Installed", .order = 1, .weight = 100, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.marketplace", .name = "Marketplace", .order = 1, .weight = 100, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.enabled", .name = "Enabled", .order = 1, .weight = 100, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.disabled", .name = "Disabled", .order = 1, .weight = 100, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.builtinFeatureExtensions", .name = "Features", .order = 1, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.builtinThemeExtensions", .name = "Themes", .order = 2, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.builtinProgrammingLanguageExtensions", .name = "Programming Languages", .order = 3, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.outdated", .name = "Outdated", .order = 1, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.recentlyUpdated", .name = "Recently Updated", .order = 2, .available = false, .can_move = false },
    .{ .id = "extensions.recommendedList", .name = "Recommended", .order = 3, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.popular", .name = "Popular", .order = 2, .weight = 60, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.workspaceRecommendations", .name = "Workspace Recommendations", .order = 3, .available = false, .can_move = false },
    .{ .id = "workbench.views.extensions.restartRequired", .name = "Restart Required", .order = 1, .available = false, .can_move = false },
};

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&descriptors_list, model.VIEW_ID);
}

pub const ExtensionsViewPaneContainer = struct {
    allocator: Allocator,
    sidebar: *SidebarPart,
    descriptors: *ViewDescriptorService,
    model: *ViewContainerModel,
    panes: []Pane,
    container: *pane_container.ViewPaneContainer,
    view: *ExtensionsListView,
    themes: *ExtensionsListView,
    languages: *ExtensionsListView,
    recent: *ExtensionsListView,
    popular: *ExtensionsListView,
    recommended: *ExtensionsListView,

    pub const Options = struct {
        service: ?*service_mod.ExtensionsWorkbenchService = null,
        host: view_mod.Host,
        lists: ?*list_service.ListService = null,
    };

    pub fn attach(allocator: Allocator, sidebar: *SidebarPart, descriptors: *ViewDescriptorService, options: Options) !*ExtensionsViewPaneContainer {
        const self = try allocator.create(ExtensionsViewPaneContainer);
        errdefer allocator.destroy(self);
        const view = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer view.deinit();
        const themes = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer themes.deinit();
        const languages = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer languages.deinit();
        const recent = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer recent.deinit();
        const popular = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer popular.deinit();
        popular.gallery_kind = .popular;
        try popular.setFilter("@popular", .all);
        const recommended = try ExtensionsListView.init(allocator, .{ .service = options.service, .host = options.host, .lists = options.lists });
        errdefer recommended.deinit();
        recommended.gallery_kind = .recommended;
        try recommended.setFilter("@recommended", .all);
        try recent.setFilter("@recentlyUpdated", .all);
        try themes.setFilter("@builtin", .themes);
        try languages.setFilter("@builtin", .languages);

        const view_model = try allocator.create(ViewContainerModel);
        errdefer allocator.destroy(view_model);
        view_model.* = ViewContainerModel.init(allocator, .{ .id = model.VIEW_ID, .title = "Extensions", .icon = "" });
        errdefer view_model.deinit();
        const panes = try allocator.alloc(Pane, descriptors_list.len);
        errdefer allocator.free(panes);
        for (descriptors_list, 0..) |descriptor, i| {
            const context = switch (@as(Mode, @fromBackingInt(@intCast(i)))) {
                .builtin_themes => themes,
                .builtin_languages => languages,
                .recently_updated => recent,
                .popular => popular,
                .recommended => recommended,
                else => view,
            };
            panes[i] = .{ .id = descriptor.id, .title = descriptor.name, .context = context, .mount = mountList, .render_body = renderBody, .handle_key = handleKey, .handle_mouse = handleMouse, .pointer_at = pointerForList, .clear_hover = clearListHover, .set_focused = setFocused, .title_actions = titleActions };
        }
        const container = try sidebar.createViewPaneContainer(descriptors, view_model, panes);
        self.* = .{ .allocator = allocator, .sidebar = sidebar, .descriptors = descriptors, .model = view_model, .panes = panes, .container = container, .view = view, .themes = themes, .languages = languages, .recent = recent, .popular = popular, .recommended = recommended };
        container.setFixedHeader(.{ .id = model.VIEW_ID, .title = "Search Extensions", .context = view, .mount = mountSearch, .render_body = renderSearch, .handle_key = handleSearchKey, .handle_mouse = handleSearchMouse, .set_focused = setSearchFocused, .title_actions = titleActions });
        view.query_changed = .{ .context = self, .run = queryChanged };
        return self;
    }

    pub fn deinit(self: *ExtensionsViewPaneContainer) void {
        const allocator = self.allocator;
        self.view.query_changed = null;
        self.sidebar.disposeViewPaneContainer(self.descriptors, self.container);
        self.view.deinit();
        self.themes.deinit();
        self.languages.deinit();
        self.recent.deinit();
        self.popular.deinit();
        self.recommended.deinit();
        self.model.deinit();
        allocator.destroy(self.model);
        allocator.free(self.panes);
        allocator.destroy(self);
    }

    pub fn setService(self: *ExtensionsViewPaneContainer, service: ?*service_mod.ExtensionsWorkbenchService) !void {
        try self.view.setService(service);
        try self.themes.setService(service);
        try self.languages.setService(service);
        try self.recent.setService(service);
        try self.popular.setService(service);
        try self.recommended.setService(service);
    }

    fn hasToken(query: []const u8, token: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
        while (words.next()) |word| if (std.ascii.eqlIgnoreCase(word, token)) return true;
        return false;
    }

    fn hasPrefixToken(query: []const u8, prefix: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
        while (words.next()) |word| if (word.len >= prefix.len and std.ascii.eqlIgnoreCase(word[0..prefix.len], prefix)) return true;
        return false;
    }

    fn queryChanged(context: *anyopaque) void {
        const self: *ExtensionsViewPaneContainer = @ptrCast(@alignCast(context));
        const text = std.mem.trim(u8, self.view.queryText(), " \t\r\n");
        const mode: Mode = if (text.len == 0 or @import("../common/extensionQuery.zig").Query.isSortInstalled(text)) .installed else if (hasToken(text, "@builtin")) .builtin_features else if (hasToken(text, "@installed") or hasPrefixToken(text, "@contribute:")) .search_installed else if (hasToken(text, "@enabled")) .enabled else if (hasToken(text, "@disabled")) .disabled else if (hasToken(text, "@updates") or hasToken(text, "@outdated")) .outdated else if (hasToken(text, "@restartRequired")) .restart_required else if (hasToken(text, "@recentlyUpdated")) .recently_updated else if (hasToken(text, "@recommended")) .search_recommended else .marketplace;
        const default = mode == .installed;
        const has_gallery = if (self.view.service) |service| service.gallery_url != null else false;
        const popular = default and self.view.showDefaultPopular();
        const recommended = default and has_gallery and if (self.view.service) |service| if (service.update_configuration) |config| !config.getBool("extensions.showRecommendationsOnlyOnDemand", false) else true else false;
        if (popular) self.popular.ensureGallery();
        if (recommended) self.recommended.ensureGallery();
        const builtin = mode == .builtin_features;
        const updates = hasToken(text, "@updates");
        self.view.builtin_group = if (builtin) .features else .all;
        if (builtin) {
            self.themes.setFilter(text, .themes) catch {};
            self.languages.setFilter(text, .languages) catch {};
        }
        // Query visibility is an availability condition, not the user's
        // persisted visibility preference. Publish availability immediately.
        for (descriptors_list, 0..) |descriptor, i| {
            const candidate: Mode = @fromBackingInt(@intCast(i));
            self.descriptors.setViewAvailable(descriptor.id, candidate == mode or (popular and candidate == .popular) or (recommended and candidate == .recommended) or (builtin and (candidate == .builtin_themes or candidate == .builtin_languages)) or (updates and candidate == .recently_updated));
        }
    }

    pub fn pointerAt(self: *ExtensionsViewPaneContainer, id: []const u8, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        if (std.mem.eql(u8, id, model.VIEW_ID)) return .text;
        for (self.panes) |pane| if (std.mem.eql(u8, id, pane.id)) {
            const view: *ExtensionsListView = @ptrCast(@alignCast(pane.context));
            return view.pointerAt(event, rect);
        };
        return .default;
    }

    fn mountList(context: *anyopaque, parent: *ui.Node) !void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        try view.mountList(parent);
    }

    fn renderBody(context: *anyopaque, rect: ui.Rect, focused: bool) anyerror!void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        try view.render(rect, focused);
    }
    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) anyerror!bool {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        return view.handleKey(event);
    }
    fn pointerForList(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        return view.pointerAt(event, rect);
    }
    fn clearListHover(context: *anyopaque) void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        view.list.clearHover();
    }
    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        return view.handleMouse(event, rect);
    }
    fn setFocused(context: *anyopaque, focused: bool) void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        view.setFocused(focused);
    }
    fn titleActions(context: *anyopaque) []const views.TitleAction {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        return view.titleActions();
    }
    fn mountSearch(context: *anyopaque, parent: *ui.Node) !void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        try view.mountSearch(parent);
    }
    fn renderSearch(context: *anyopaque, rect: ui.Rect, _: bool) anyerror!void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        try view.renderSearch(rect);
    }
    fn handleSearchKey(context: *anyopaque, event: *ui.KeyEvent) anyerror!bool {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        if (event.key == .escape) {
            if (view.queryText().len == 0) return false;
            view.clearSearch();
            return true;
        }
        return view.handleSearchKey(event);
    }
    fn handleSearchMouse(context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        return view.handleSearchMouse(event, rect);
    }
    fn setSearchFocused(context: *anyopaque, focused: bool) void {
        const view: *ExtensionsListView = @ptrCast(@alignCast(context));
        view.setSearchFocused(focused);
    }
};

/// Window-level controller for the Extensions viewlet and service binding.
/// Owns the mounted ExtensionsViewPaneContainer and list references and binds
/// the app-owned ExtensionsWorkbenchService through typed workbench services.
pub const WindowController = struct {
    pub const Host = struct {
        context: *anyopaque,
        allocator: Allocator,
        sidebar_part: *SidebarPart,
        view_descriptor_service: *ViewDescriptorService,
        lists: *list_service.ListService,
        window_events: *@import("../../../../base/common/windowDispatch.zig").Queue,
        workspace: *const *@import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService,
        copy_support: *ui.text_selection.CopySupport,
        editor_opening: *@import("../../../services/editor/browser/editorService.zig").EditorOpening,
        theme_palette: *const ?*const @import("../../../browser/themeColors.zig").ThemeColors,
        ui_window: *ui.Window,
        quick_input: *const fn (*anyopaque) @import("../../../../platform/quickinput/common/quickInput.zig").IQuickInputService,
        pane_composite: *const fn (*anyopaque) @import("../../../services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService,
        dialogs: *const fn (*anyopaque) @import("../../../../platform/dialogs/common/dialogs.zig").IDialogService,
        context_menu: *const fn (*anyopaque) @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        notifications: *const fn (*anyopaque) @import("../../../../platform/notification/common/notification.zig").INotificationService,
        active_tab: *const fn (*anyopaque) ?*@import("../../../browser/parts/editor/editorPane.zig").Tab,
        status: *const fn (*anyopaque, []const u8) void,
    };

    host: Host,
    service: ?*service_mod.ExtensionsWorkbenchService = null,
    view: ?*ExtensionsViewPaneContainer = null,

    pub fn setService(self: *WindowController, service: *service_mod.ExtensionsWorkbenchService) void {
        if (self.service) |old| if (old != service) old.detachWindow();
        self.service = service;
        service.attachWindow(self.host.window_events);
        service.attachWorkspace(self.host.workspace.*) catch {};
        service.quick_input = self.host.quick_input(self.host.context);
        service.pane_service = self.host.pane_composite(self.host.context);
        service.dialog_service = self.host.dialogs(self.host.context);
        service.context_menu = self.host.context_menu(self.host.context);
        service.open_editor = .{ .context = self, .run = openExtensionEditorErased };
        if (self.view) |contribution| contribution.setService(service) catch {};
    }

    pub fn register(self: *WindowController) !void {
        try self.host.sidebar_part.pane.registerCompositeFactory(model.VIEW_ID, .{ .context = self, .create = createComposite });
    }

    fn createComposite(context: *anyopaque) !void {
        const self: *WindowController = @ptrCast(@alignCast(context));
        if (self.view != null) return;
        if (self.service) |service| {
            service.attachWindow(self.host.window_events);
            try service.attachWorkspace(self.host.workspace.*);
            service.quick_input = self.host.quick_input(self.host.context);
            service.pane_service = self.host.pane_composite(self.host.context);
            service.dialog_service = self.host.dialogs(self.host.context);
        }
        const contribution = try ExtensionsViewPaneContainer.attach(
            self.host.allocator,
            self.host.sidebar_part,
            self.host.view_descriptor_service,
            .{
                .service = self.service,
                .lists = self.host.lists,
                .host = .{
                    .context = self,
                    .copy_support = self.host.copy_support,
                    .open_extension = openExtensionEditorErased,
                    .request_frame = requestFrameErased,
                    .status = showStatusErased,
                    .context_menu = self.host.context_menu(self.host.context),
                    .notifications = self.host.notifications(self.host.context),
                    .theme = .{ .context = self, .get = themePaletteErased },
                    .window = self.host.window_events,
                },
            },
        );
        self.view = contribution;
    }

    pub fn detach(self: *WindowController) void {
        self.host.sidebar_part.pane.unregisterCompositeFactory(model.VIEW_ID);
        if (self.service) |service| service.detachWindow();
        if (self.view) |contribution| {
            contribution.deinit();
            self.view = null;
        }
    }

    pub fn openSearchErased(context: *anyopaque, query: []const u8) anyerror!void {
        const self: *WindowController = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        try service.openSearch(query);
    }

    pub fn openExtensionEditorErased(context: *anyopaque, identifier: []const u8) anyerror!void {
        const self: *WindowController = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        try @import("extensionEditor.zig").openExtension(self.host.editor_opening, service, identifier);
        if (self.host.active_tab(self.host.context)) |tab| tab.setThemeColors(self.host.theme_palette.*);
        self.host.ui_window.requestPresentation();
    }

    fn requestFrameErased(context: *anyopaque) void {
        const self: *WindowController = @ptrCast(@alignCast(context));
        self.host.ui_window.requestPresentation();
    }

    fn showStatusErased(context: *anyopaque, message: []const u8) void {
        const self: *WindowController = @ptrCast(@alignCast(context));
        self.host.status(self.host.context, message);
    }

    fn themePaletteErased(context: *anyopaque) ?*const @import("../../../browser/themeColors.zig").ThemeColors {
        const self: *WindowController = @ptrCast(@alignCast(context));
        return self.host.theme_palette.*;
    }
};
