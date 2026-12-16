// Problems-view window state for the terminal workbench: the view instance,
// persisted filter/view-mode state and quick-fix request controller now live
// with the markers owner. The window supplies its live services and the
// MarkersView host on first reveal.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const markers_view = @import("markersView.zig");
const MarkersView = markers_view.MarkersView;
const MarkersViewHost = markers_view.Host;
const markers_quickfix = @import("markersQuickFix.zig");
const markers_view_state = @import("markersViewState.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const Marker = @import("../../../../platform/markers/common/markers.zig").Marker;
const ListService = @import("../../../../platform/list/browser/listService.zig").ListService;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const MarkersStatusBar = @import("markersStatusBar.zig").MarkersStatusBar;
const RangeHighlightDecorations = @import("../../../browser/codeeditor.zig").RangeHighlightDecorations;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub const Controller = struct {
    allocator: Allocator,
    view: ?MarkersView = null,
    mode_key: ?contextkey.IContextKey = null,
    keys: ?contextkey.IContextKeyService = null,
    state: markers_view_state.State,
    quickfix: markers_quickfix.Controller,
    markers_status: ?*MarkersStatusBar = null,
    range_highlights: ?*RangeHighlightDecorations = null,
    activity: @import("markers.contribution.zig").ActivityUpdater = .{},
    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    pub fn compositeBody(self: *Controller) composite.CompositeBody {
        return .{
            .context = self,
            .title_menu_id = @import("../../../../platform/actions/common/actions.zig").menu_ids.ViewTitle,
            .mount = mountBody,
            .has_view = hasView,
            .layout_controls = layoutControls,
            .unmount = unmountBody,
            .layout = layoutBody,
        };
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view) |*view| try view.mount(parent);
    }

    fn hasView(context: *anyopaque) bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.view != null;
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
        if (self.range_highlights) |highlights| {
            highlights.destroy();
            self.range_highlights = null;
        }
    }

    pub fn clearHighlight(self: *Controller) void {
        if (self.range_highlights) |highlights| highlights.removeHighlightRange();
    }

    /// Keeps the editor range highlight in sync with the Problems selection.
    /// The highlight is shown only while Problems owns focus.
    pub fn updateHighlight(self: *Controller, focused: bool, editor: ?*Editor, io: std.Io) void {
        const highlights = self.range_highlights orelse return;
        const view = if (self.view) |*value| value else return self.clearHighlight();
        view.updateRangeHighlights(focused, editor, highlights, io);
    }

    // Panel title actions query the default mode before the first reveal.
    pub fn bindContextKeys(self: *Controller, service: contextkey.IContextKeyService) !void {
        self.mode_key = try @import("markersTreeViewer.zig").MarkersViewModel.bindViewMode(service);
        self.keys = service;
    }

    pub fn ensureView(
        self: *Controller,
        window: *@import("../../../../base/common/windowDispatch.zig").Queue,
        editors: @import("../../../services/editor/common/editorService.zig").IEditorService,
        marker_service: ?*MarkerService,
        lists: *ListService,
        workspace: *@import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService,
        configuration_api: configuration.IConfigurationService,
        storage: *storage_mod.StorageService,
        view_host: MarkersViewHost,
    ) !void {
        if (self.view != null) return;
        const keys = self.keys orelse return error.MissingContextKeyService;
        self.view = @as(MarkersView, undefined);
        self.view.?.init(self.allocator, keys, self.mode_key.?, window) catch |err| {
            self.view = null;
            return err;
        };
        self.quickfix.view = &self.view.?;
        errdefer {
            self.quickfix.view = null;
            self.view.?.deinit();
            self.view = null;
        }
        try self.view.?.bindConfiguration(workspace, configuration_api);
        try self.view.?.bindEditorService(editors);
        self.view.?.range_highlights = self.range_highlights;
        try self.view.?.attach(marker_service, view_host);
        try self.view.?.attachList(lists);
        self.state.configuration = configuration_api;
        self.state.storage = storage;
        self.state.view = &self.view.?;
        errdefer self.state.view = null;
        try self.state.ensureMemento();
        self.state.restoreFilterState();
        _ = try self.view.?.view_model.on_did_change_view_mode.listen(&self.state, markers_view_state.State.saveViewMode);
        self.view.?.setViewMode(self.state.savedViewMode() orelse self.state.viewModeFromConfiguration());
    }

    pub fn requestQuickFixes(self: *Controller, services: markers_quickfix.Services) void {
        self.quickfix.services = services;
        self.quickfix.requestSelection();
    }

    pub fn showQuickFixes(self: *Controller, services: markers_quickfix.Services, marker: *const Marker) void {
        self.quickfix.services = services;
        self.quickfix.showQuickFixes(marker) catch {};
    }
};
