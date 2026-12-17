// Port of the SCM view contribution registrations in
// `src/vs/workbench/contrib/scm/browser/scm.contribution.ts`.
// The terminal uses explicit construction rather than SyncDescriptor and
// singleton decorators. The contribution owns the service and the Changes,
// Graph and quick-diff controllers, while the sidebar hosts its view panes.
// The native extension supplies ISCMProvider and QuickDiffProvider objects;
// the active repository follows SCMViewService. Explicit repository-list
// visibility/sorting and working-set controllers remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const resolver_service = @import("../../../../editor/common/services/resolverService.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const scm = @import("../common/scm.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const SCMService = @import("../common/scmService.zig").SCMService;
const SCMViewService = @import("scmViewService.zig").SCMViewService;
const quick_diff = @import("../common/quickDiffService.zig");
const scm_view = @import("scmViewPane.zig");
const scm_history = @import("scmHistoryViewPane.zig");
const Storage = @import("../../../../platform/storage/common/storage.zig").StorageService;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const SCMActiveRepositoryController = @import("activity.zig").SCMActiveRepositoryController;
const autorunModule = @import("../../../../base/common/observableInternal/reactions/autorun.zig");
const observable = @import("../../../../base/common/observable.zig");
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const WindowQueue = @import("../../../../base/common/windowDispatch.zig").Queue;
const quick_models = @import("quickDiffModel.zig");

const sidebar_part = @import("../../../browser/parts/sidebar/sidebarPart.zig");
const SidebarPart = sidebar_part.SidebarPart;
const ViewDescriptorService = @import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService;
const ViewContainerModel = @import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel;
const pane_container = @import("../../../browser/parts/views/viewPaneContainer.zig");

pub const SCMContribution = struct {
    allocator: Allocator,
    view_options: ?Options = null,
    view_model: ?*ViewContainerModel = null,
    container: ?*pane_container.ViewPaneContainer = null,
    sidebar: ?*SidebarPart = null,
    view_descriptors: ?*ViewDescriptorService = null,
    service: ?*SCMService = null,
    service_api: ?*scm.ISCMService = null,
    view_service: ?*SCMViewService = null,
    view_service_api: ?*scm.ISCMViewService = null,
    active_autorun: ?*autorunModule.AutorunObserver(void) = null,
    context_keys: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    quick_diff_service: ?*quick_diff.QuickDiffService = null,
    quick_diff_api: ?*quick_diff.IQuickDiffService = null,
    quick_diff_model_service: ?*quick_models.QuickDiffModelService = null,
    quick_diff_model_api: ?*quick_models.IQuickDiffModelService = null,
    provider_bindings: std.ArrayList(ProviderBinding) = .empty,
    resource_events: ?*@import("../../../../base/common/event.zig").Emitter(void) = null,

    changes: ?*scm_view.SCMViewPane = null,
    history: ?*scm_history.SCMHistoryViewPane = null,
    activity: ?*SCMActiveRepositoryController = null,
    configuration_service: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    sidebar_menus: ?*sidebar_part.SidebarViewMenus = null,

    const ProviderBinding = struct {
        repository: *scm.ISCMRepository,
        quick_registrations: []quick_diff.IDisposable,
        resource_listener: @import("../../../../base/common/event.zig").SignalSubscription,
        provider_listener: ?@import("../../../../base/common/event.zig").SignalSubscription,

        fn dispose(self: ProviderBinding, allocator: Allocator) void {
            self.resource_listener.dispose();
            if (self.provider_listener) |listener| listener.dispose();
            for (self.quick_registrations) |registration| registration.dispose();
            allocator.free(self.quick_registrations);
            self.repository.dispose();
        }
    };

    pub fn init(allocator: Allocator) SCMContribution {
        return .{ .allocator = allocator };
    }

    /// The SCM service has window lifetime, including before any provider is
    /// registered. Source resolvers can subscribe while extensions activate.
    pub fn ensureService(self: *SCMContribution) !*scm.ISCMService {
        if (self.service_api) |api| return api;
        const service = try self.allocator.create(SCMService);
        errdefer self.allocator.destroy(service);
        service.* = SCMService.init(self.allocator);
        errdefer service.deinit();
        const api = try self.allocator.create(scm.ISCMService);
        api.* = service.interface();
        self.service = service;
        self.service_api = api;
        return api;
    }

    pub fn ensureViewService(self: *SCMContribution, editors: @import("../../../services/editor/common/editorService.zig").IEditorService) !*scm.ISCMViewService {
        if (self.view_service_api) |api| return api;
        const service = try self.ensureService();
        const view = try SCMViewService.create(self.allocator, service.*, editors);
        errdefer view.destroy();
        const api = try self.allocator.create(scm.ISCMViewService);
        api.* = view.interface();
        self.view_service = view;
        self.view_service_api = api;
        return api;
    }

    pub fn ensureQuickDiffServices(self: *SCMContribution, window: *WindowQueue, resolver: @import("../../../../editor/common/services/resolverService.zig").ITextModelService, storage: ?*Storage) !*quick_models.IQuickDiffModelService {
        if (self.quick_diff_model_api) |api| return api;
        const a = self.allocator;
        const service = try a.create(quick_diff.QuickDiffService);
        errdefer a.destroy(service);
        service.* = quick_diff.QuickDiffService.init(a, storage);
        errdefer service.deinit();
        const quick_api = try a.create(quick_diff.IQuickDiffService);
        errdefer a.destroy(quick_api);
        quick_api.* = service.interface();
        const models = try a.create(quick_models.QuickDiffModelService);
        errdefer a.destroy(models);
        models.* = .init(a, quick_api.*, window, resolver);
        errdefer models.deinit();
        const api = try a.create(quick_models.IQuickDiffModelService);
        api.* = models.interface();
        self.quick_diff_service = service;
        self.quick_diff_api = quick_api;
        self.quick_diff_model_service = models;
        self.quick_diff_model_api = api;
        return api;
    }

    pub const ActivityDependencies = struct {
        scm_owner: *SCMContribution,
        activity_service: *ActivityService,
        statusbar_service: *@import("../../../browser/parts/statusbar/statusbarPart.zig").StatusbarService,
        configuration: *const ?*ConfigurationService,
    };
    pub fn createActiveRepositoryController(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, args: *ActivityDependencies) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const owner = args.scm_owner;
        const events = try owner.ensureResourceEvents();
        const controller = try SCMActiveRepositoryController.create(owner.allocator, (try accessor.get(scm.scm_service_id)).*, (try accessor.get(scm.scm_view_service_id)).*, events, args.activity_service, args.statusbar_service, args.configuration.*, (try accessor.get(@import("../../../../platform/contextkey/common/contextkey.zig").context_key_service_id)).*);
        owner.activity = controller;
        return .from(SCMContribution, owner, disposeActiveRepositoryController);
    }

    fn disposeActiveRepositoryController(self: *SCMContribution) void {
        if (self.activity) |controller| controller.destroy();
        self.activity = null;
    }

    fn ensureResourceEvents(self: *SCMContribution) !*@import("../../../../base/common/event.zig").Emitter(void) {
        if (self.resource_events) |events| return events;
        const events = try self.allocator.create(@import("../../../../base/common/event.zig").Emitter(void));
        events.* = .init(self.allocator);
        self.resource_events = events;
        return events;
    }

    pub const Options = struct {
        instantiation: *@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService,
        sidebar: *SidebarPart,
        descriptors: *ViewDescriptorService,
        lists: *@import("../../../../platform/list/browser/listService.zig").ListService,
        surface: *ui.Window,
        copy_support: *ui.text_selection.CopySupport,
        themes: *@import("../../../services/themes/browser/workbenchThemeController.zig").Controller,
        window: *WindowQueue,
        configuration: *const ?*ConfigurationService,
        quick_input: *@import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService,
    };

    /// Changes is available before provider discovery. Graph follows the history provider.
    fn attachContainer(self: *SCMContribution, sidebar: *SidebarPart, descriptors: *ViewDescriptorService, has_history: bool) !void {
        if (self.container != null) return error.ContainerAlreadyExists;
        const registration = descriptors.getViewContainerById("scm") orelse return error.UnknownViewContainer;
        const model = try self.allocator.create(ViewContainerModel);
        errdefer self.allocator.destroy(model);
        model.* = ViewContainerModel.init(self.allocator, .{ .id = registration.id, .title = registration.title, .icon = "" });
        errdefer model.deinit();
        descriptors.setViewAvailable("changes", true);
        descriptors.setViewAvailable("graph", has_history);
        errdefer {
            descriptors.setViewAvailable("changes", false);
            descriptors.setViewAvailable("graph", false);
        }
        const container = try sidebar.createViewPaneContainer(descriptors, model, null);
        self.sidebar = sidebar;
        self.view_descriptors = descriptors;
        self.container = container;
        self.view_model = model;
        container.setContainerMenuAction(.{ .id = "workbench.scm.action.showMenu", .label = "More Actions", .icon = terminal_icon.codicon(codicons.Codicon.ellipsis, "…") });
    }

    /// Terminal equivalent of the Changes and Graph descriptors. Both views,
    /// their lists and the container share the contribution's disposal path.
    pub fn mount(self: *SCMContribution) !void {
        const options = self.view_options orelse return error.ViewsNotRegistered;
        try options.instantiation.invokeFunction(attachViews, .{ self, options });
        options.surface.requestPresentation();
    }

    fn attachViews(accessor: ServicesAccessor, self: *SCMContribution, options: Options) !void {
        const allocator = self.allocator;
        if (self.changes != null) return error.ProviderAlreadyExists;
        const themes = try options.themes.ensureThemeService();
        const file_icons = &themes.current_file_icon_theme;
        errdefer self.detachProvider();
        self.sidebar_menus = try accessor.get(sidebar_part.sidebar_view_menus_id);
        const api = try self.ensureService();
        const keys = (try accessor.get(contextkey.context_key_service_id)).*;
        self.context_keys = keys;
        try self.service.?.setContextKeys(keys);
        const layout = try accessor.get(@import("../../../services/layout/browser/layoutService.zig").layout_service_id);
        var changes_host = scm_view.Host{ .layout = layout };
        const menus = try accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id);
        changes_host.group_menus = .{ .service = menus, .keys = keys };
        changes_host.command_service = (try accessor.get(@import("../../../../editor/common/languages.zig").provider_command_host_id)).*;
        changes_host.editor_service = (try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id)).*;
        changes_host.views_service = (try accessor.get(@import("../../../services/views/common/viewsService.zig").views_service_id)).*;
        changes_host.context_menu = (try accessor.get(@import("../../../../platform/contextview/browser/contextMenuService.zig").context_menu_service_id)).*;
        const scm_views = try self.ensureViewService(changes_host.editor_service.?);
        _ = try self.ensureQuickDiffServices(options.window, (try accessor.get(resolver_service.text_model_service_id)).*, null);
        const models = self.quick_diff_model_service.?;
        const resource_events = try self.ensureResourceEvents();
        try models.setRepositoryResources(resource_events);

        const view = try allocator.create(scm_view.SCMViewPane);
        view.* = scm_view.SCMViewPane.init(allocator, api, changes_host);
        view.scm_view_service = scm_views.*;
        view.window = options.window;
        self.changes = view;
        try view.attachRepositories();

        const history = try scm_history.SCMHistoryViewPane.init(allocator, .{
            .layout = layout,
            .editors = changes_host.editor_service.?,
            .statusbar = (try accessor.get(@import("../../../services/statusbar/browser/statusbar.zig").statusbar_service_id)).*,
            .window = options.window,
            .configuration = try accessor.get(configuration.configuration_service_id),
        }, (try accessor.get(@import("../../../../platform/storage/common/storage.zig").storage_service_id)).*);
        self.history = history;
        history.scm_view_service = scm_views.*;
        history.commands = menus.command_registry;
        history.quick_input = options.quick_input;
        self.active_autorun = try autorunModule.autorun(allocator, self, activeRun, null);
        try self.setViewConfiguration(options.configuration.*);
        self.view_service.?.attachWindow(options.window);
        const colors = @import("../../../browser/themeColors.zig");
        const changes = &options.themes.on_did_change_colors;
        view.color_listener = try colors.bind(changes, options.themes.theme_palette, view);
        history.color_listener = try colors.bind(changes, options.themes.theme_palette, history);
        view.input_box.copy_support = options.copy_support;
        view.file_icons = file_icons;
        try view.registerList(options.lists);
        history.file_icons = file_icons;
        history.file_icon_listener = try themes.onDidFileIconThemeChange.listenSignal(history, scm_history.SCMHistoryViewPane.onFileIconThemeChanged);
        try history.registerList(options.lists);
        history.attachHoverWindow(options.surface);
        try self.attachContainer(options.sidebar, options.descriptors, history.provider != null);
    }

    /// All repositories share the same views and Quick Diff model collection,
    /// with independently disposable provider registrations.
    pub fn registerProvider(self: *SCMContribution, provider: *scm.ISCMProvider, quick_providers: []const *quick_diff.QuickDiffProvider) !void {
        const api = try self.ensureService();
        const quick_service = self.quick_diff_service orelse return error.QuickDiffUnavailable;
        const repository = try api.registerSCMProvider(provider);
        errdefer repository.dispose();
        const registrations = try self.allocator.alloc(quick_diff.IDisposable, quick_providers.len);
        @memset(registrations, quick_diff.IDisposable.none);
        errdefer {
            for (registrations) |registration| registration.dispose();
            self.allocator.free(registrations);
        }
        for (quick_providers, registrations) |quick, *registration| registration.* = try quick_service.addQuickDiffProvider(quick);
        const resource_listener = try provider.on_did_change_resources.listenDisposable(self, onRepositoryResourcesChanged);
        errdefer resource_listener.dispose();
        const provider_listener = if (provider.on_did_change) |metadata| try metadata.listenDisposable(self, onProviderChanged) else null;
        errdefer if (provider_listener) |listener| listener.dispose();
        try self.provider_bindings.append(self.allocator, .{ .repository = repository, .quick_registrations = registrations, .resource_listener = resource_listener, .provider_listener = provider_listener });
        self.applyProviderState();
    }

    pub fn unregisterProvider(self: *SCMContribution, provider: *scm.ISCMProvider) void {
        for (self.provider_bindings.items, 0..) |binding, index| {
            if (binding.repository.provider != provider) continue;
            _ = self.provider_bindings.orderedRemove(index);
            binding.dispose(self.allocator);
            self.applyProviderState();
            return;
        }
    }

    fn onRepositoryResourcesChanged(_: void, self: *SCMContribution) !void {
        if (self.resource_events) |events| try events.fire({});
        self.applyProviderState();
    }

    pub fn detachConfiguration(self: *SCMContribution) void {
        if (self.configuration_listener) |listener| self.configuration_service.?.unlistenConfigurationChange(listener);
        self.configuration_listener = null;
        self.configuration_service = null;
        if (self.activity) |activity| activity.detachConfiguration();
        if (self.changes) |view| view.detachConfiguration();
    }

    pub fn setConfiguration(self: *SCMContribution, service: ?*ConfigurationService) !void {
        if (self.activity) |activity| try activity.setConfiguration(service);
        try self.setViewConfiguration(service);
    }

    fn setViewConfiguration(self: *SCMContribution, service: ?*ConfigurationService) !void {
        if (self.configuration_listener) |listener| self.configuration_service.?.unlistenConfigurationChange(listener);
        self.configuration_service = service;
        self.configuration_listener = null;
        if (service) |config| self.configuration_listener = try config.listenConfigurationChange(self, onDidChangeConfiguration);
        self.applyViewConfiguration();
    }

    fn onDidChangeConfiguration(change: configuration.Change, self: *SCMContribution) !void {
        if (configuration.affectsConfiguration(change, "scm") or configuration.affectsConfiguration(change, "git") or
            configuration.affectsConfiguration(change, "explorer.decorations") or configuration.affectsConfiguration(change, "workbench.tree.renderIndentGuides"))
        {
            self.applyViewConfiguration();
            if (self.view_options) |options| options.surface.requestPresentation();
        }
    }

    fn applyViewConfiguration(self: *SCMContribution) void {
        const config = self.configuration_service orelse return;
        const service = config.interface();
        if (self.view_service) |views| views.setSingleSelection(std.mem.eql(u8, service.getString("scm.repositories.selectionMode") orelse "multiple", "single")) catch {};
        if (self.history) |view| view.setConfig(scm_history.Config.read(service));
        if (self.changes) |view| {
            view.setConfiguration(if (self.configuration_service) |service_config| service_config.interface() else null) catch {};
            view.setConfig(scm_view.Config.read(service));
        }
    }

    fn activeRun(self: *SCMContribution, reader: *autorunModule.AutorunReader) !void {
        var active: ?scm.ActiveRepository = null;
        if (self.view_service_api) |views| if (views.active_repository) |value| {
            active = value.read(&reader.reader);
        };
        if (self.history) |view| {
            var history_provider: ?*@import("../common/history.zig").ISCMHistoryProvider = null;
            if (active) |entry| if (entry.repository.provider.history_provider) |value| {
                history_provider = value.read(&reader.reader);
            };
            if (view.provider != history_provider) view.setProvider(history_provider);
        }
        self.applyProviderState();
    }

    fn onProviderChanged(_: void, self: *SCMContribution) !void {
        self.applyProviderState();
    }

    fn applyProviderState(self: *SCMContribution) void {
        const service = self.service_api orelse return;
        const repositories = service.repositories();
        for (repositories) |repository| {
            const provider = repository.provider;
            if (provider.input_box_visible) |visible| repository.input.setVisible(visible);
            if (provider.input_box_placeholder) |placeholder| repository.input.setPlaceholder(placeholder);
        }
        if (self.changes) |view| view.activeChanged();
        if (self.view_descriptors) |descriptors| {
            var any_history = false;
            if (self.context_keys) |keys| {
                any_history = switch (keys.getContextKeyValue("scm.historyProviderCount")) {
                    .number => |count| count > 0,
                    else => false,
                };
            } else {
                for (repositories) |entry| if (entry.provider.historyProvider() != null) {
                    any_history = true;
                    break;
                };
            }
            descriptors.setViewAvailable("graph", any_history);
        }
        if (self.container) |container| container.updateTitleArea();
    }

    /// Configure the view before mounting its history provider (initial query
    /// uses the configured filter and graph options).
    pub fn attachHistoryProvider(self: *SCMContribution, provider: *const scm.ISCMProvider, theme: ?*const ThemeColors) void {
        const history = self.history orelse return;
        if (theme) |palette| history.setThemeColors(palette);
        if (provider.historyProvider()) |history_provider| {
            if (history.provider != history_provider) history.setProvider(history_provider);
        }
    }

    /// The attached providers are borrowed. Tear down their listeners and
    /// destroy all views and services before the extension releases them.
    pub fn detachProvider(self: *SCMContribution) void {
        const allocator = self.allocator;
        if (self.container) |container| self.sidebar.?.disposeViewPaneContainer(self.view_descriptors.?, container);
        if (self.view_model) |model| {
            model.deinit();
            allocator.destroy(model);
        }
        self.container = null;
        self.view_model = null;
        if (self.view_descriptors) |descriptors| {
            descriptors.setViewAvailable("changes", false);
            descriptors.setViewAvailable("graph", false);
        }
        if (self.configuration_listener) |listener| self.configuration_service.?.unlistenConfigurationChange(listener);
        if (self.active_autorun) |reaction| reaction.destroy();
        if (self.history) |view| {
            view.deinit();
            allocator.destroy(view);
        }
        if (self.changes) |view| {
            view.deinit();
            allocator.destroy(view);
        }
        if (self.quick_diff_model_service) |models| models.setRepositoryResources(null) catch {};
        for (self.provider_bindings.items) |binding| binding.dispose(allocator);
        self.provider_bindings.deinit(allocator);
        const resource_events = self.resource_events;
        const activity = self.activity;
        const service = self.service;
        const api = self.service_api;
        const view_service = self.view_service;
        const view_api = self.view_service_api;
        const quick_service = self.quick_diff_service;
        const quick_api = self.quick_diff_api;
        const models = self.quick_diff_model_service;
        const models_api = self.quick_diff_model_api;
        const view_options = self.view_options;
        self.* = init(allocator);
        self.view_options = view_options;
        self.resource_events = resource_events;
        self.activity = activity;
        self.service = service;
        self.service_api = api;
        self.view_service = view_service;
        self.view_service_api = view_api;
        self.quick_diff_service = quick_service;
        self.quick_diff_api = quick_api;
        self.quick_diff_model_service = models;
        self.quick_diff_model_api = models_api;
    }

    pub fn refreshActiveRepository(self: *SCMContribution) void {
        const views = self.view_service_api orelse return;
        const entry = views.activeRepository() orelse return;
        entry.repository.provider.refresh();
    }

    const ChangesInput = pane_container.Pane.Input(scm_view.SCMViewPane, struct {
        fn get(ctx: *anyopaque) ?*scm_view.SCMViewPane {
            const self: *SCMContribution = @ptrCast(@alignCast(ctx));
            return self.changes;
        }
    }.get);

    const HistoryInput = pane_container.Pane.Input(scm_history.SCMHistoryViewPane, struct {
        fn get(ctx: *anyopaque) ?*scm_history.SCMHistoryViewPane {
            const self: *SCMContribution = @ptrCast(@alignCast(ctx));
            return self.history;
        }
    }.get);

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        const self: *SCMContribution = @ptrCast(@alignCast(context));
        if (self.sidebar_menus) |menus| menus.runTitleAction(id, null);
    }

    pub fn changesPane(self: *SCMContribution) pane_container.Pane {
        const views_common = @import("../../../common/views.zig");
        const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;
        const MenuService = @import("../../../../platform/actions/common/menuService.zig").MenuService;
        const IContext = @import("../../../../platform/contextkey/common/contextkey.zig").IContext;
        return .{
            .id = "changes",
            .title = "Changes",
            .context = self,
            .mount = struct {
                fn run(context: *anyopaque, parent: *ui.Node) !void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.changes) |view| try view.mountInput(parent);
                }
            }.run,
            .render_body = struct {
                fn run(context: *anyopaque, rect: ui.Rect, focused: bool) anyerror!void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    const view = owner.changes orelse return;
                    try view.render(rect, focused, .{ .show_header = false });
                }
            }.run,
            .get_view = ChangesInput.getView,
            .handle_key = ChangesInput.key,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.changes) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = ChangesInput.mouse,
            .pointer_at = ChangesInput.pointer,
            .clear_hover = ChangesInput.clear,
            .title_actions = struct {
                fn run(context: *anyopaque) []const views_common.TitleAction {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    const view = owner.changes orelse return &.{};
                    return view.titleActions();
                }
            }.run,
            .run_title_action = runTitleAction,
            .overflow_action_id = scm_view.CHANGES_MENU_ACTION_ID,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *MenuService, keys: IContext) !void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.changes) |view| try scm_view.appendSecondary(menu, service, keys, view);
                }
            }.run,
        };
    }

    pub fn historyPane(self: *SCMContribution) pane_container.Pane {
        const views_common = @import("../../../common/views.zig");
        const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;
        const MenuService = @import("../../../../platform/actions/common/menuService.zig").MenuService;
        const IContext = @import("../../../../platform/contextkey/common/contextkey.zig").IContext;
        return .{
            .id = "graph",
            .title = "Graph",
            .context = self,
            .mount = struct {
                fn run(context: *anyopaque, parent: *ui.Node) !void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.history) |view| try view.body.mount(parent);
                }
            }.run,
            .render_body = struct {
                fn run(context: *anyopaque, rect: ui.Rect, focused: bool) anyerror!void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    const view = owner.history orelse return;
                    try view.render(rect, focused);
                }
            }.run,
            .get_view = HistoryInput.getView,
            .handle_key = HistoryInput.key,
            .set_focused = struct {
                fn run(context: *anyopaque, focused: bool) void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.history) |pane| pane.setPaneFocused(focused);
                }
            }.run,
            .handle_mouse = HistoryInput.mouse,
            .pointer_at = HistoryInput.pointer,
            .clear_hover = HistoryInput.clear,
            .title_actions = struct {
                fn run(context: *anyopaque) []const views_common.TitleAction {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    const view = owner.history orelse return &.{};
                    return view.titleActions();
                }
            }.run,
            .run_title_action = runTitleAction,
            .overflow_action_id = scm_history.GRAPH_MENU_ACTION_ID,
            .append_secondary_actions = struct {
                fn run(context: *anyopaque, menu: *Menu, service: *MenuService, keys: IContext) !void {
                    const owner: *SCMContribution = @ptrCast(@alignCast(context));
                    if (owner.history) |view| try scm_history.appendSecondary(menu, service, keys, view);
                }
            }.run,
            .show_actions = .when_expanded,
        };
    }

    pub fn deinit(self: *SCMContribution) void {
        self.detachProvider();
        if (self.resource_events) |events| {
            events.deinit();
            self.allocator.destroy(events);
            self.resource_events = null;
        }
        if (self.view_service_api) |api| self.allocator.destroy(api);
        if (self.view_service) |service| service.destroy();
        self.view_service_api = null;
        self.view_service = null;
        if (self.quick_diff_model_api) |api| self.allocator.destroy(api);
        if (self.quick_diff_model_service) |models| {
            models.deinit();
            self.allocator.destroy(models);
        }
        if (self.quick_diff_api) |api| self.allocator.destroy(api);
        if (self.quick_diff_service) |service| {
            service.deinit();
            self.allocator.destroy(service);
        }
        self.quick_diff_model_api = null;
        self.quick_diff_model_service = null;
        self.quick_diff_service = null;
        self.quick_diff_api = null;
        if (self.service_api) |api| self.allocator.destroy(api);
        if (self.service) |service| {
            service.deinit();
            self.allocator.destroy(service);
        }
        self.service = null;
        self.service_api = null;
    }
};

pub const view_actions = scm_history.view_actions ++ scm_view.view_actions;

// "scm" is the native activity alias for the upstream VIEWLET_ID.
pub fn registerViewContainer(registry: *@import("../../../common/views.zig").ViewContainersRegistry, keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService) !void {
    _ = try registry.register(.{
        .id = "scm",
        .visibility_key = try keys.createKey("scmViewletVisible", .{ .boolean = false }),
        .title = "Source Control",
        .storage_id = "workbench.scm.views.state",
        .icon = terminal_icon.codicon(codicons.Codicon.sourceControl, "G"),
        .order = 2,
    }, .sidebar, .{});
}

pub fn registerViews(registry: *@import("../../../common/views.zig").ViewsRegistry, owner: *SCMContribution) !void {
    const Factory = @import("../../../common/views.zig").ViewFactory;
    // Repository-list view remains unported; native provider availability
    // replaces the upstream SCM context-key when expressions.
    try registry.registerViews(&.{
        .{ .id = "changes", .ctor_descriptor = Factory.bind(owner, SCMContribution.changesPane), .view_id = scm_view.SCMViewPane.ID, .name = "Changes", .order = 1, .weight = 40, .available = false },
        .{ .id = "graph", .ctor_descriptor = Factory.bind(owner, SCMContribution.historyPane), .view_id = scm_history.SCMHistoryViewPane.ID, .name = "Graph", .order = 2, .weight = 40, .available = false },
    }, "scm");
}

const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const pane_composite = @import("../../../services/panecomposite/browser/panecomposite.zig");
const views_service = @import("../../../services/views/common/viewsService.zig");

pub const show_scm_action: Action2 = .{
    .command = .{ .id = "workbench.view.scm", .title = "Show Source Control", .category = "View" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = showSourceControl,
};

fn showSourceControl(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(pane_composite.pane_composite_part_service_id);
    if (!try service.openPaneComposite("scm", .sidebar, true)) return;
    const views = try accessor.get(views_service.views_service_id);
    if (views.getViewWithId(scm_view.SCMViewPane)) |view| view.refresh();
}

pub const show_menu_action = @import("../../../browser/parts/sidebar/sidebarPart.zig").containerMenuAction("workbench.scm.action.showMenu", "Source Control More Actions", "scm");

/// Settings schema for the SCM and Git settings the terminal workbench reads.
pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "scm.diffDecorations",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "all" }, .{ .string = "gutter" }, .{ .string = "overview" }, .{ .string = "none" } },
        .description = "Controls when the Source Control decorations are shown in the editor.",
        .default = .{ .string = "all" },
        .scope = .RESOURCE,
    },
    .{
        .key = "scm.countBadge",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "all" }, .{ .string = "focused" }, .{ .string = "off" } },
        .description = "Controls the count badge on the Source Control icon.",
        .default = .{ .string = "all" },
        .scope = .WINDOW,
    },
    .{ .key = "scm.diffDecorationsGutterPattern.added", .value_type = "boolean", .description = "Show the added line decoration in the gutter.", .default = .{ .bool = false }, .scope = .RESOURCE },
    .{ .key = "scm.diffDecorationsGutterPattern.modified", .value_type = "boolean", .description = "Show the modified line decoration in the gutter.", .default = .{ .bool = true }, .scope = .RESOURCE },
};

pub const git_properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{ .key = "git.enabled", .value_type = "boolean", .description = "Whether Git is enabled.", .default = .{ .bool = true }, .scope = .WINDOW },
    .{ .key = "git.path", .value_type = "string", .value_types = &.{ "string", "null" }, .description = "Path and filename of the git executable.", .scope = .WINDOW },
    .{
        .key = "git.countBadge",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "all" }, .{ .string = "tracked" }, .{ .string = "off" } },
        .description = "Controls the count badge on the Source Control icon.",
        .default = .{ .string = "all" },
        .scope = .WINDOW,
    },
};
const quick_input_common = @import("../../../../platform/quickinput/common/quickInput.zig");
const QuickPickItem = quick_input_common.QuickPickItem;

/// Port of the `scm.setActiveProvider` command from `scm.contribution.ts`.
/// The RepositoryPicker items use the provider name and root path; the
/// terminal quick pick has no ThemeIcon slot for `getSCMRepositoryIcon`.
pub fn setActiveProviderAction(self: *SCMContribution) Action2 {
    return .{
        .command = .{ .id = "scm.setActiveProvider", .title = "Select Active Repository", .category = "Source Control" },
        .context = self,
        .run_fn = pickActiveRepository,
    };
}

const ProviderPickState = struct {
    allocator: Allocator,
    items: []QuickPickItem,
    view_service: scm.ISCMViewService,
    scm_service: scm.ISCMService,
};

fn pickActiveRepository(context: *anyopaque, accessor: Accessor) !void {
    const self: *SCMContribution = @ptrCast(@alignCast(context));
    const views = try accessor.get(scm.scm_view_service_id);
    const service = try accessor.get(scm.scm_service_id);
    const quick_input = try accessor.get(quick_input_common.quick_input_service_id);

    var visible: usize = 0;
    for (service.repositories()) |repository| {
        if (!repository.provider.is_hidden) visible += 1;
    }
    if (visible == 0) return;

    const items = try self.allocator.alloc(QuickPickItem, visible + 2);
    items[0] = .{ .item = .{
        .id = "auto",
        .label = "Auto",
        .description = "The active repository is updated based on active editor",
    } };
    items[1] = .{ .separator = .{ .label = "" } };
    var index: usize = 2;
    for (service.repositories()) |repository| {
        if (repository.provider.is_hidden) continue;
        items[index] = .{ .item = .{
            .id = repository.id,
            .label = repository.provider.name,
            .description = repository.provider.root_path orelse "",
        } };
        index += 1;
    }

    const state = self.allocator.create(ProviderPickState) catch |err| {
        self.allocator.free(items);
        return err;
    };
    state.* = .{ .allocator = self.allocator, .items = items, .view_service = views.*, .scm_service = service.* };
    const active = views.activeRepository();
    const active_id: []const u8 = if (active) |value| (if (value.pinned) value.repository.id else "auto") else "auto";
    quick_input.pick(items, .{
        .placeholder = "Select the active repository, type to filter all repositories",
        .active_id = active_id,
    }, handleProviderPick, state) catch |err| {
        self.allocator.free(items);
        self.allocator.destroy(state);
        return err;
    };
}

fn handleProviderPick(context: *anyopaque, picked: ?*const quick_input_common.Item) !void {
    const state: *ProviderPickState = @ptrCast(@alignCast(context));
    defer {
        state.allocator.free(state.items);
        state.allocator.destroy(state);
    }
    const item = picked orelse return;
    if (std.mem.eql(u8, item.id, "auto")) {
        state.view_service.pinActiveRepository(null);
        return;
    }
    const repository = state.scm_service.getRepository(item.id) orelse return;
    state.view_service.pinActiveRepository(repository);
}
