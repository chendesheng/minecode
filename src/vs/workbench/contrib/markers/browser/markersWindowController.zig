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

pub const Controller = struct {
    allocator: Allocator,
    view: ?MarkersView = null,
    state: markers_view_state.State,
    quickfix: markers_quickfix.Controller,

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
