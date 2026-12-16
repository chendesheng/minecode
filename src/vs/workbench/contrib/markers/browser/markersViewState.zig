// Problems-view persistence state (`viewMode`, filter, filters' history)
// extracted from the terminal window shell. The view itself lives in
// `markersView.zig`; this owner keeps the memento/store lifetime and reads the
// configured default view mode.
const std = @import("std");
const Allocator = std.mem.Allocator;
const MarkersView = @import("markersView.zig").MarkersView;
const markers_common = @import("../common/markers.zig");
const memento_mod = @import("../../../common/memento.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");

pub const State = struct {
    allocator: Allocator,
    configuration: configuration.IConfigurationService = undefined,
    storage: *storage_mod.StorageService = undefined,
    view: ?*MarkersView = null,
    memento_store: ?memento_mod.MementoStore = null,
    memento: ?memento_mod.Memento = null,

    pub fn deinit(self: *State) void {
        if (self.memento) |*memento| {
            self.saveViewState();
            memento.deinit();
            self.memento = null;
        }
        if (self.memento_store) |*store| {
            store.deinit();
            self.memento_store = null;
        }
        self.view = null;
    }

    pub fn viewModeFromConfiguration(self: *const State) markers_common.MarkersViewMode {
        const value = self.configuration.getString(markers_common.MARKERS_VIEW_MODE_SETTING) orelse return .tree;
        return markers_common.parseViewMode(value) orelse .tree;
    }

    pub fn ensureMemento(self: *State) !void {
        if (self.memento != null) return;
        self.memento_store = memento_mod.MementoStore.init(self.allocator);
        errdefer {
            self.memento_store.?.deinit();
            self.memento_store = null;
        }
        self.memento = try memento_mod.Memento.init(
            self.allocator,
            markers_common.Markers.MARKERS_VIEW_STORAGE_ID,
            self.storage,
            &self.memento_store.?,
        );
    }

    pub fn savedViewMode(self: *State) ?markers_common.MarkersViewMode {
        const memento = &(self.memento orelse return null);
        const scoped = memento.getMemento(.workspace, .machine) catch return null;
        const value = scoped.get("viewMode") orelse return null;
        return switch (value) {
            .string => |text| markers_common.parseViewMode(text),
            else => null,
        };
    }

    pub fn saveViewMode(_: markers_common.MarkersViewMode, self: *State) !void {
        self.saveViewState();
    }

    pub fn restoreFilterState(self: *State) void {
        const memento = &(self.memento orelse return);
        const scoped = memento.getMemento(.workspace, .machine) catch return;
        const view = self.view orelse return;
        if (scoped.get("filter")) |value| {
            if (value == .string) view.restoreFilter(value.string) catch {};
        }
        var show_errors = true;
        var show_warnings = true;
        var show_infos = true;
        var active_file = false;
        var use_files_exclude = false;
        if (scoped.get("showErrors")) |value| if (value == .bool) {
            show_errors = value.bool;
        };
        if (scoped.get("showWarnings")) |value| if (value == .bool) {
            show_warnings = value.bool;
        };
        if (scoped.get("showInfos")) |value| if (value == .bool) {
            show_infos = value.bool;
        };
        if (scoped.get("activeFile")) |value| if (value == .bool) {
            active_file = value.bool;
        };
        if (scoped.get("useFilesExclude")) |value| if (value == .bool) {
            use_files_exclude = value.bool;
        };
        view.filters.set(.show_errors, show_errors) catch {};
        view.filters.set(.show_warnings, show_warnings) catch {};
        view.filters.set(.show_infos, show_infos) catch {};
        view.filters.set(.excluded_files, use_files_exclude) catch {};
        view.filters.set(.active_file, active_file) catch {};
        if (scoped.get("filterHistory")) |value| if (value == .array) {
            for (value.array.items) |item| if (item == .string) {
                view.filter_widget.addToHistory(item.string) catch {};
            };
        };
    }

    pub fn saveViewState(self: *State) void {
        const memento = &(self.memento orelse return);
        const scoped = memento.getMemento(.workspace, .machine) catch return;
        const view = self.view orelse return;
        scoped.put("viewMode", .{ .string = @tagName(view.viewMode()) }) catch return;
        scoped.put("filter", .{ .string = view.filter_widget.getFilterText() }) catch return;
        scoped.put("showErrors", .{ .bool = view.filters.get(.show_errors) }) catch return;
        scoped.put("showWarnings", .{ .bool = view.filters.get(.show_warnings) }) catch return;
        scoped.put("showInfos", .{ .bool = view.filters.get(.show_infos) }) catch return;
        scoped.put("activeFile", .{ .bool = view.filters.get(.active_file) }) catch return;
        scoped.put("useFilesExclude", .{ .bool = view.filters.get(.excluded_files) }) catch return;
        var history = std.json.Array.init(scoped.arena.allocator());
        for (view.filter_widget.history.items) |item| history.append(.{ .string = item }) catch return;
        scoped.put("filterHistory", .{ .array = history }) catch return;
        memento.saveMemento() catch {};
    }
};
