// Problems-view window state for the terminal workbench: the view instance,
// persisted filter/view-mode state and quick-fix request controller now live
// with the markers owner. The window supplies its live services and the
// MarkersView host on first reveal.
const std = @import("std");
const Allocator = std.mem.Allocator;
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
const marker_service_mod = @import("../../../../platform/markers/common/markerService.zig");
const MarkerChangeEvent = marker_service_mod.MarkerChangeEvent;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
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
    marker_listener: ?Emitter(MarkerChangeEvent).ListenerId = null,
    listened_service: ?*MarkerService = null,

    pub fn init(allocator: Allocator) Controller {
        return .{
            .allocator = allocator,
            .state = .{ .allocator = allocator },
            .quickfix = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Controller) void {
        self.detachMarkerListener();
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

    pub fn listenMarkerChanges(self: *Controller, service: *MarkerService, context: anytype, comptime callback: anytype) !void {
        if (self.marker_listener != null) return;
        self.marker_listener = try service.on_marker_changed.listen(context, callback);
        self.listened_service = service;
    }

    pub fn detachMarkerListener(self: *Controller) void {
        if (self.marker_listener) |listener| {
            if (self.listened_service) |service| service.on_marker_changed.unlisten(listener);
            self.marker_listener = null;
        }
        self.listened_service = null;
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
