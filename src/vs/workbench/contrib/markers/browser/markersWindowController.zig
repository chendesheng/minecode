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
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const common = @import("../common/markers.zig");
const MarkersStatusBar = @import("markersStatusBar.zig").MarkersStatusBar;
const RangeHighlightDecorations = @import("../../../browser/codeeditor.zig").RangeHighlightDecorations;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub const Controller = struct {
    allocator: Allocator,
    view: ?MarkersView = null,
    state: markers_view_state.State,
    quickfix: markers_quickfix.Controller,
    markers_status: ?*MarkersStatusBar = null,
    range_highlights: ?*RangeHighlightDecorations = null,
    activity: @import("markers.contribution.zig").ActivityUpdater = .{},
    ui_window: ?*ui.Window = null,
    cursor_provider: ?ui.Window.CursorRegistration = null,
    content_rect_ctx: ?*anyopaque = null,
    content_rect_fn: ?*const fn (*anyopaque) ui.Rect = null,

    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    pub fn compositeBody(self: *Controller) composite.CompositeBody {
        return .{
            .context = self,
            .title_menu_id = @import("../../../../platform/actions/common/actions.zig").menu_ids.ViewTitle,
            .mount = mountBody,
            .has_view = hasView,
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

    fn layoutBody(context: *anyopaque, parent: *ui.Node, options: composite.CompositeLayout) !bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        const view = if (self.view) |*view| view else return false;
        try view.render(options.content, options.focused, .{ .show_header = false });
        // The filter travels with the retained composite when it is detached.
        try view.renderFilterOverlay(
            parent,
            parent.boundingRect(),
            options.content,
            options.color("input.foreground", .{ 204, 204, 204 }),
            options.color("input.background", .{ 60, 60, 60 }),
        );
        return true;
    }

    pub fn init(allocator: Allocator) Controller {
        return .{
            .allocator = allocator,
            .state = .{ .allocator = allocator },
            .quickfix = .{ .allocator = allocator },
        };
    }

    pub fn attachWindow(
        self: *Controller,
        window: ?*ui.Window,
        content_rect_ctx: ?*anyopaque,
        content_rect_fn: ?*const fn (*anyopaque) ui.Rect,
    ) void {
        if (self.cursor_provider) |reg| {
            self.cursor_provider = null;
            if (self.ui_window) |prev| prev.removeCursorProvider(reg);
        }
        self.ui_window = window;
        self.content_rect_ctx = content_rect_ctx;
        self.content_rect_fn = content_rect_fn;
        if (window) |win| {
            self.cursor_provider = win.addCursorProvider(.{
                .context = self,
                .resolve = resolveCursor,
                .priority = 250,
            }) catch null;
        }
    }

    fn resolveCursor(context: *anyopaque) ui.Window.CursorResult {
        const self: *Controller = @ptrCast(@alignCast(context));
        const view = if (self.view) |*v| v else return .pass;
        if (!view.filter_editing) return .pass;
        const get_rect = self.content_rect_fn orelse return .pass;
        const rect = get_rect(self.content_rect_ctx orelse return .pass);
        const caret = view.filterCursor(rect) orelse return .pass;
        return .{ .caret = .{ .row = caret.row, .col = caret.col } };
    }

    pub fn deinit(self: *Controller) void {
        self.attachWindow(null, null, null);
        self.quickfix.deinit();
        self.state.deinit();
        if (self.view) |*view| {
            view.deinit();
            self.view = null;
        }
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

    pub fn ensureView(
        self: *Controller,
        marker_service: ?*MarkerService,
        lists: *ListService,
        configuration_api: configuration.IConfigurationService,
        storage: *storage_mod.StorageService,
        view_host: MarkersViewHost,
    ) !void {
        if (self.view != null) return;
        self.view = MarkersView.init(self.allocator);
        self.quickfix.view = &self.view.?;
        errdefer {
            self.quickfix.view = null;
            self.view.?.deinit();
            self.view = null;
        }
        try self.view.?.attach(marker_service, view_host);
        try self.view.?.attachList(lists);
        self.state.configuration = configuration_api;
        self.state.storage = storage;
        self.state.view = &self.view.?;
        errdefer self.state.view = null;
        try self.state.ensureMemento();
        self.state.restoreFilterState();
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

    pub fn saveViewMode(self: *Controller, mode: common.MarkersViewMode) void {
        self.state.saveViewMode(mode);
    }
};
