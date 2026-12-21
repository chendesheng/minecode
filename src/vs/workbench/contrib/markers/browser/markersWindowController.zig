// Problems-view window state for the terminal workbench: the view instance,
// persisted filter/view-mode state and quick-fix request controller now live
// with the markers owner. The view resolves services on first reveal.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const markers_view = @import("markersView.zig");
const MarkersView = markers_view.MarkersView;
const markers_quickfix = @import("markersQuickFix.zig");
const markers_view_state = @import("markersViewState.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const ListService = @import("../../../../platform/list/browser/listService.zig").ListService;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const codeeditor = @import("../../../browser/codeeditor.zig");

pub const Controller = struct {
    allocator: Allocator,
    view: ?MarkersView = null,
    factory: Factory = undefined,
    mode_key: ?contextkey.IContextKey = null,
    keys: ?contextkey.IContextKeyService = null,
    state: markers_view_state.State,
    quickfix: markers_quickfix.Controller,
    activity: @import("markers.contribution.zig").ActivityUpdater = .{},
    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    // ViewPaneContainer.createView instantiates its descriptor on first
    // reveal. The terminal body supplies the stable placement for the view.
    pub const Factory = struct {
        instantiation: *@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService,
        window: *@import("../../../../base/common/windowDispatch.zig").Queue,
        lists: *ListService,
        storage: *storage_mod.StorageService,
        highlight_host: codeeditor.Host,
        icons: @import("../../../browser/themeColors.zig").IconSource,
    };

    pub fn register(self: *Controller, pane: *composite.PaneCompositePart, factory: Factory) !void {
        self.factory = factory;
        try pane.registerBody(@import("../common/markers.zig").Markers.MARKERS_CONTAINER_ID, .{
            .context = self,
            .title_menu_id = @import("../../../../platform/actions/common/actions.zig").menu_ids.ViewTitle,
            .mount = mountBody,
            .single_view = .from(MarkersView, &self.view),
            .set_focused = setFocused,
            .layout_controls = layoutControls,
            .unmount = unmountBody,
            .layout = layoutBody,
        });
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view == null) try self.factory.instantiation.invokeFunction(createView, .{self});
        try self.view.?.mount(parent);
    }

    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view) |*view| view.setListFocused(focused);
    }

    fn unmountBody(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view) |*view| view.filter_widget.blur();
    }

    fn layoutControls(context: *anyopaque, parent: *ui.Node, bounds: ui.Rect, options: composite.CompositeLayout) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view) |*view| view.filter_widget.layout(
            parent,
            bounds,
            options.content,
            options.color("input.foreground", .{ 204, 204, 204 }),
            options.color("input.background", .{ 60, 60, 60 }),
            options.color("badge.foreground", .{ 255, 255, 255 }),
            options.color("badge.background", .{ 77, 77, 77 }),
            options.palette,
        );
    }

    fn layoutBody(context: *anyopaque, _: *ui.Node, options: composite.CompositeLayout) !bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        const view = if (self.view) |*view| view else return false;
        try view.render(options.content, options.focused, .{ .show_header = false });
        return true;
    }

    pub fn init(allocator: Allocator) Controller {
        return .{
            .allocator = allocator,
            .state = .{ .allocator = allocator },
            .quickfix = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Controller) void {
        self.quickfix.deinit();
        self.state.deinit();
        if (self.view) |*view| {
            view.deinit();
            self.view = null;
        }
        if (self.mode_key) |key| key.dispose();
    }

    // Panel title actions query the default mode before the first reveal.
    pub fn bindContextKeys(self: *Controller, service: contextkey.IContextKeyService) !void {
        self.mode_key = try @import("markersTreeViewer.zig").MarkersViewModel.bindViewMode(service);
        self.keys = service;
    }

    fn createView(accessor: ServicesAccessor, self: *Controller) !void {
        const keys = self.keys orelse return error.MissingContextKeyService;
        self.view = @as(MarkersView, undefined);
        self.view.?.init(self.allocator, keys, self.mode_key.?, self.factory.window) catch |err| {
            self.view = null;
            return err;
        };
        errdefer {
            self.quickfix.deinit();
            self.view.?.deinit();
            self.view = null;
        }
        const workspace = try accessor.get(@import("../../../services/workspaces/common/workspaceContextService.zig").workspace_context_service_id);
        const configuration_api = (try accessor.get(configuration.configuration_service_id)).*;
        self.view.?.filter_widget.toolbar_services = .{
            .menu = try accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id),
            .popup = (try accessor.get(@import("../../../../platform/contextview/browser/contextMenuService.zig").context_menu_service_id)).*,
            .keys = keys,
            .view_id = @import("../common/markers.zig").Markers.MARKERS_VIEW_ID,
        };
        self.view.?.icon_listener = try self.factory.icons.bindIcons(&self.view.?);
        self.view.?.setThemePalette(self.factory.icons.palette);
        try self.view.?.bindConfiguration(workspace, configuration_api);
        self.view.?.layout_service = (try accessor.get(@import("../../../services/layout/browser/layoutService.zig").layout_service_id)).*;
        self.view.?.labels = (try accessor.get(@import("../../../../platform/label/common/label.zig").label_service_id)).*;
        self.view.?.file_service = (try accessor.get(@import("../../../../platform/files/common/files.zig").file_service_id)).*;
        const editors = try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id);
        try self.view.?.bindEditorService(editors.*);
        try self.quickfix.attach(accessor, &self.view.?);
        self.view.?.range_highlights = .init(self.allocator, self.factory.highlight_host);
        self.view.?.setService(try accessor.get(@import("../../../../platform/markers/common/markerService.zig").marker_service_id));
        try self.view.?.attachList(self.factory.lists);
        self.state.configuration = configuration_api;
        self.state.storage = self.factory.storage;
        self.state.view = &self.view.?;
        errdefer self.state.view = null;
        try self.state.ensureMemento();
        self.state.restoreFilterState();
        _ = try self.view.?.view_model.on_did_change_view_mode.listen(&self.state, markers_view_state.State.saveViewMode);
        self.view.?.setViewMode(self.state.savedViewMode() orelse self.state.viewModeFromConfiguration());
    }
};
