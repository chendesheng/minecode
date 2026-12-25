// Port of the main-window Problems list in
// `src/vs/workbench/contrib/markers/browser/markersView.ts`.
// The terminal renders resource and marker rows as reusable `ui` DOM templates
// through the shared `ui.RowHost`; `MarkersView` keeps the row model, range
// map, selection, scrolling, preview/opening and hit testing. The terminal
// mounts FilterWidget as one row on demand. Its InputBox owns focus and
// editing, and the window queue delivers the delayed filter event.
// Relative file arguments retain native path matching until a model has
// an absolute URI. Resolved inputs use the marker model's comparison key.

const std = @import("std");
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const FilterWidget = @import("../../../browser/parts/views/viewFilter.zig").FilterWidget;
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");
const Allocator = std.mem.Allocator;
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const markers = @import("../../../../platform/markers/common/markers.zig");
const marker_service_mod = @import("../../../../platform/markers/common/markerService.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const EditorResourceAccessor = @import("../../../common/editor.zig").EditorResourceAccessor;
const IEditorService = @import("../../../services/editor/common/editorService.zig").IEditorService;
const MarkerService = marker_service_mod.MarkerService;
const MarkerChangeEvent = marker_service_mod.MarkerChangeEvent;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const model_mod = @import("./markersModel.zig");
const MarkersModel = model_mod.MarkersModel;
const ResourceMarkers = model_mod.ResourceMarkers;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const MarkersFilters = @import("markersViewActions.zig").MarkersFilters;
const filter_mod = @import("./markersFilterOptions.zig");
const table_mod = @import("./markersTable.zig");
const common_markers = @import("../common/markers.zig");
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const MarkersViewMode = common_markers.MarkersViewMode;

pub const RowKind = enum { resource, marker };

pub const Row = struct {
    kind: RowKind,
    resource: *ResourceMarkers,
    marker: ?*markers.Marker = null,
    depth: usize = 0,
};

pub const MarkerRow = struct {
    resource: *ResourceMarkers,
    marker: *markers.Marker,
    row_index: usize,
};

pub const Counts = struct {
    errors: usize = 0,
    warnings: usize = 0,
    infos: usize = 0,
};

const Fingerprint = struct {
    key: []u8,
    line: u32,
    column: u32,
    message: []u8,

    fn deinit(self: *Fingerprint, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.message);
    }
};

pub const MarkersView = struct {
    pub const ID = @import("../common/markers.zig").Markers.MARKERS_VIEW_ID;
    layout_service: ?@import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService = null,
    labels: ?@import("../../../../platform/label/common/label.zig").ILabelService = null,
    file_service: ?@import("../../../../platform/files/common/files.zig").IFileService = null,
    allocator: Allocator,
    service: ?*MarkerService = null,
    model: MarkersModel,
    view_model: @import("./markersTreeViewer.zig").MarkersViewModel,
    rows: std.ArrayList(Row),
    marker_rows: std.ArrayList(MarkerRow),
    selection: usize = 0,
    /// Independent focus row for listSelectionNavigation's updateFocus.
    focus_index: ?usize = null,
    /// `list.clear` represents an empty single selection explicitly.
    selection_active: bool = true,
    selection_slice: [1]usize = .{0},
    scroll: usize = 0,
    visible_rows: usize = 0,
    counts: Counts = .{},
    /// Retained DOM body for the header, empty state and the shared row host.
    body: ViewBody = .{},
    /// Body element the retained DOM templates were created in. A host may
    /// call `body.deinit()` before mounting the view again; the templates are
    /// then rebuilt for the new body instead of writing into a detached tree.
    dom_root: ?*ui.Node = null,
    /// Shared row host; it owns the mounted rows, scroll view and row template
    /// reuse. The view only updates its geometry and row placements.
    row_host: ?ui.RowHost = null,
    dom_placements: std.ArrayList(ui.RowPlacement),
    dom_width: usize = 0,
    /// Header and empty-message runs above the row host. `RowHost` rebuilds
    /// its own root on a geometry change, so the overlay is re-raised after
    /// every row render instead of relying on initial sibling order.
    overlay: ?*ui.Node = null,
    header_title: ?*ui.Node = null,
    header_counts: ?*ui.Node = null,
    header_divider: ?*ui.Node = null,
    empty_message: ?*ui.Node = null,
    filter_widget: FilterWidget,
    on_did_change: Emitter(void),
    workspace: ?*WorkspaceContextService = null,
    configuration_service: ?configuration.IConfigurationService = null,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    listener: ?Emitter(MarkerChangeEvent).ListenerId = null,
    /// Terminal icon resolver supplied by the workbench theme palette.
    icons: ?icon_presentation.IIconPresenter = null,
    icon_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    /// Live palette pointer from the workbench theme controller.
    theme_palette: ?*const ?*theme_colors_mod.ThemeColors = null,
    list_focus: ?list_service.ListFocus = null,
    widget_mode: MarkersViewMode = .tree,
    tree_visibility: contextkey.IContextKey,
    table: ?*table_mod.MarkersTable = null,
    filter_options: filter_mod.FilterOptions,
    filters: MarkersFilters,
    editor_service: ?IEditorService = null,
    range_highlights: ?@import("../../../browser/codeeditor.zig").RangeHighlightDecorations = null,
    active_editor_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    current_active_resource: ?[]u8 = null,
    relative_file: ?[]u8 = null,

    pub fn setIconPresenter(self: *MarkersView, icons: ?icon_presentation.IIconPresenter) void {
        self.icons = icons;
    }

    pub fn setThemePalette(self: *MarkersView, palette: *const ?*theme_colors_mod.ThemeColors) void {
        self.theme_palette = palette;
    }

    fn scrollbarStyle(self: *const MarkersView) theme_colors_mod.ScrollbarStyle {
        const palette: ?*const theme_colors_mod.ThemeColors = if (self.theme_palette) |holder| holder.* else null;
        return theme_colors_mod.scrollbarStyle(palette);
    }

    pub fn setViewMode(self: *MarkersView, mode: MarkersViewMode) void {
        _ = self.view_model.setViewMode(mode);
    }

    fn onDidChangeViewMode(mode: MarkersViewMode, self: *MarkersView) !void {
        // The outgoing widget still owns selection until the new projection mounts.
        const selected = self.selectedMarker();
        self.widget_mode = mode;
        if (self.table) |table| table.deinit();
        self.table = null;
        self.releaseDomState();
        if (mode == .table) self.resetTable() catch {};
        if (selected) |marker| {
            if (self.activeIndexForMarker(marker)) |index| {
                self.selection = index;
                self.selection_active = true;
            } else {
                self.selection = 0;
                self.selection_active = self.activeMarkerCount() > 0;
            }
        } else if (self.activeMarkerCount() == 0) {
            self.selection_active = false;
        }
        self.clampSelection();
        self.focus_index = if (self.selection_active and self.activeMarkerCount() > 0) self.selection else null;
        self.scroll = 0;
        self.syncTableSelection();
        self.updateFilterStats();
        self.notifyChanged();
    }

    pub fn viewMode(self: *const MarkersView) MarkersViewMode {
        return self.view_model.view_mode;
    }

    fn activeMarkerCount(self: *const MarkersView) usize {
        if (self.widget_mode == .table) {
            return if (self.table) |table| table.items.len else 0;
        }
        return self.marker_rows.items.len;
    }

    fn activeMarkerAt(self: *const MarkersView, index: usize) ?*markers.Marker {
        if (self.widget_mode == .table) {
            const table = self.table orelse return null;
            if (index >= table.items.len) return null;
            return table.items[index].marker;
        }
        if (index >= self.marker_rows.items.len) return null;
        return self.marker_rows.items[index].marker;
    }

    fn resourceForMarker(self: *const MarkersView, marker: *const markers.Marker) ?*ResourceMarkers {
        for (self.model.resourceMarkers()) |group| {
            for (group.markers.items) |candidate| {
                if (candidate == marker) return group;
            }
        }
        return null;
    }

    fn activeIndexForMarker(self: *const MarkersView, marker: *const markers.Marker) ?usize {
        if (self.widget_mode == .table) {
            const table = self.table orelse return null;
            for (table.items, 0..) |item, index| {
                if (item.marker == marker) return index;
            }
            return null;
        }
        for (self.marker_rows.items, 0..) |row, index| {
            if (row.marker == marker) return index;
        }
        return null;
    }

    fn displayRowCount(self: *const MarkersView) usize {
        return if (self.widget_mode == .table) self.activeMarkerCount() else self.rows.items.len;
    }

    pub fn bindConfiguration(self: *MarkersView, workspace: *WorkspaceContextService, service: configuration.IConfigurationService) !void {
        const listener = if (service.on_did_change_configuration) |changes|
            try changes.listenDisposable(self, onConfigurationChange)
        else
            null;
        if (self.configuration_listener) |old| old.dispose();
        self.configuration_listener = listener;
        self.configuration_service = service;
        self.workspace = workspace;
    }

    fn onConfigurationChange(change: configuration.Change, self: *MarkersView) !void {
        if (self.filters.get(.excluded_files) and configuration.affectsConfiguration(change, "files.exclude")) {
            try self.updateFilter();
        }
    }

    fn getFilesExcludeExpressions(self: *MarkersView) ![]const filter_mod.FilesExcludeRoot {
        const service = self.configuration_service orelse return &.{};
        const folders = (self.workspace orelse return &.{}).getWorkspace().folders.items;
        const roots = try self.allocator.alloc(filter_mod.FilesExcludeRoot, folders.len);
        for (folders, roots) |folder, *root| {
            root.* = .{
                .root = folder.resource,
                .value = service.getValueWithOverrides("files.exclude", .{ .resource = folder.resource }),
            };
        }
        return roots;
    }

    fn hasSibling(context: *anyopaque, path: []const u8, name: []const u8) bool {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        const files = self.file_service orelse return false;
        const directory = std.fs.path.dirname(path) orelse return false;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (std.fs.path.dirname(name) != null) {
            const candidate = std.fs.path.join(a, &.{ directory, name }) catch return false;
            _ = files.stat(.{ .scheme = "file", .path = .{ .raw = candidate } }) catch return false;
            return true;
        }
        // Match the exact sibling name even on a case-insensitive volume.
        const children = files.readDirectory(a, .{ .scheme = "file", .path = .{ .raw = directory } }) catch return false;
        for (children) |child| if (std.mem.eql(u8, child.name, name)) return true;
        return false;
    }

    fn makeFilterOptions(self: *MarkersView) !filter_mod.FilterOptions {
        const files_exclude_roots = if (self.filters.get(.excluded_files)) try self.getFilesExcludeExpressions() else &.{};
        defer self.allocator.free(files_exclude_roots);
        const files_exclude = if (self.filters.get(.excluded_files) and files_exclude_roots.len == 0 and self.configuration_service != null)
            self.configuration_service.?.getValue("files.exclude")
        else
            null;
        const sibling_query: ?filter_mod.SiblingQuery = if (self.filters.get(.excluded_files) and self.file_service != null)
            .{ .context = self, .callback = hasSibling }
        else
            null;
        return filter_mod.FilterOptions.initWithFilesExcludeRoots(
            self.allocator,
            self.filter_widget.getFilterText(),
            self.filters.get(.show_warnings),
            self.filters.get(.show_errors),
            self.filters.get(.show_infos),
            files_exclude,
            files_exclude_roots,
            sibling_query,
        );
    }

    fn filterResources(self: *MarkersView, buffer: *std.ArrayList(*ResourceMarkers)) ![]const *ResourceMarkers {
        if (!self.filters.get(.active_file)) return self.model.resourceMarkers();
        if (self.current_active_resource) |key| {
            if (self.model.getResourceMarkers(key)) |group| try buffer.append(self.allocator, group);
        } else if (self.relative_file) |path| {
            for (self.model.resourceMarkers()) |group| {
                if (std.mem.eql(u8, group.resource.scheme, "file") and sameActiveResourcePath(group.resource.path, path))
                    try buffer.append(self.allocator, group);
            }
        }
        return buffer.items;
    }

    fn resetTable(self: *MarkersView) !void {
        if (self.table == null) {
            self.table = try table_mod.MarkersTable.init(self.allocator, .{ .view_model = &self.view_model, .labels = self.labels });
        }
        var active_resources: std.ArrayList(*ResourceMarkers) = .empty;
        defer active_resources.deinit(self.allocator);
        const resources = try self.filterResources(&active_resources);
        try self.table.?.reset(&self.filter_options, resources);
    }

    /// Updates the table's selection/focus state from MarkersView state.
    fn syncTableSelection(self: *MarkersView) void {
        const table = self.table orelse return;
        if (self.selection_active and self.selection < table.length()) {
            table.setSelection(self.selection);
            table.setFocus(self.selection);
        } else {
            table.setSelection(null);
            table.setFocus(null);
        }
    }

    /// Marker text filter consumed by both tree and table projections.
    pub fn restoreFilter(self: *MarkersView, filter_text: []const u8) !void {
        try self.filter_widget.restoreText(filter_text);
        self.checkMoreFilters();
        try self.updateFilter();
    }

    fn onFilterTextChanged(_: []const u8, self: *MarkersView) !void {
        try self.updateFilter();
    }

    // Marker events and presentation consume the last applied options. Only
    // an input or filter event replaces them, as in MarkersView.updateFilter.
    fn updateFilter(self: *MarkersView) !void {
        const options = try self.makeFilterOptions();
        self.filter_options.deinit();
        self.filter_options = options;
        try self.refreshFilterProjection();
    }

    fn updateFilterStats(self: *MarkersView) void {
        const total = self.model.total();
        const filtered = self.markerCount();
        // MarkersTree.toggleVisibility owns this key. MarkersTable toggles
        // only its own container and leaves the tree key unchanged.
        if (self.widget_mode == .tree) self.tree_visibility.set(.{ .boolean = total > 0 and filtered > 0 });
        var buffer: [64]u8 = undefined;
        self.filter_widget.updateBadge(if (total == filtered or total == 0) null else std.fmt.bufPrint(&buffer, "Showing {d} of {d}", .{ filtered, total }) catch unreachable);
    }

    fn refreshFilterProjection(self: *MarkersView) !void {
        var fingerprint = self.captureSelection();
        defer if (fingerprint) |*value| value.deinit(self.allocator);
        try self.rebuildRows();
        if (self.widget_mode == .table) try self.resetTable();
        self.restoreSelection(fingerprint);
        self.clampSelection();
        self.focus_index = if (self.selection_active and self.activeMarkerCount() > 0) self.selection else null;
        self.scroll = 0;
        self.syncTableSelection();
        self.updateFilterStats();
        self.notifyChanged();
    }

    fn checkMoreFilters(self: *MarkersView) void {
        self.filter_widget.checkMoreFilters(!self.filters.get(.show_errors) or
            !self.filters.get(.show_warnings) or !self.filters.get(.show_infos) or
            self.filters.get(.excluded_files) or self.filters.get(.active_file));
    }

    fn onFiltersChanged(field: MarkersFilters.Change, self: *MarkersView) !void {
        self.checkMoreFilters();
        if (field == .active_file) return self.refreshFilterProjection();
        try self.updateFilter();
    }

    pub fn bindEditorService(self: *MarkersView, editors: IEditorService) !void {
        const listener = try editors.on_did_active_editor_change.listenDisposable(self, onActiveEditorChanged);
        errdefer listener.dispose();
        try self.setCurrentActiveEditor(editors.activeEditor());
        if (self.active_editor_listener) |old| old.dispose();
        self.active_editor_listener = listener;
        self.editor_service = editors;
    }

    fn onActiveEditorChanged(input: ?*EditorInput, self: *MarkersView) !void {
        try self.setCurrentActiveEditor(input);
        if (self.filters.get(.active_file)) {
            try self.refreshFilterProjection();
        } else try updateRangeHighlights({}, self);
    }

    fn clearCurrentActiveEditor(self: *MarkersView) void {
        if (self.current_active_resource) |key| self.allocator.free(key);
        if (self.relative_file) |path| self.allocator.free(path);
        self.current_active_resource = null;
        self.relative_file = null;
    }

    fn setCurrentActiveEditor(self: *MarkersView, input: ?*EditorInput) !void {
        self.clearCurrentActiveEditor();
        const uri = EditorResourceAccessor.getOriginalUri(input, .{ .support_side_by_side = .PRIMARY }) orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const resource = try markers.Resource.fromUri(scratch.allocator(), uri);
        if (std.mem.eql(u8, resource.scheme, "file") and resource.authority.len == 0 and
            resource.query.len == 0 and !std.fs.path.isAbsolute(resource.path))
        {
            if (resource.path.len > 0) self.relative_file = try self.allocator.dupe(u8, resource.path);
            return;
        }
        self.current_active_resource = try resource.comparisonKey(self.allocator);
    }

    pub fn focusFilter(self: *MarkersView) void {
        self.filter_widget.focus();
    }

    pub fn clearFilterText(self: *MarkersView) !void {
        try self.filter_widget.clearFilterText();
    }

    fn onAcceptFilterText(_: void, self: *MarkersView) !void {
        self.focusProblemsFromFilter();
    }

    pub fn focusProblemsFromFilter(self: *MarkersView) void {
        if (!self.filter_widget.hasFocus()) return;
        self.filter_widget.addToHistory(self.filter_widget.getFilterText()) catch {};
        self.filter_widget.blur();
        if (self.body.element) |body| _ = ViewBody.focusElement(body);
    }

    pub fn init(self: *MarkersView, allocator: Allocator, keys: contextkey.IContextKeyService, mode_key: contextkey.IContextKey, window: *@import("../../../../base/common/windowDispatch.zig").Queue) !void {
        const tree_visibility = try keys.createKey(common_markers.MARKERS_VISIBILITY_CONTEXT_KEY, .{ .boolean = false });
        const focus_key = try keys.createKey(common_markers.MARKERS_VIEW_FILTER_FOCUS_CONTEXT_KEY, .{ .boolean = false });
        var options = try filter_mod.FilterOptions.init(allocator, "", true, true, true);
        const filters = MarkersFilters.init(allocator, keys) catch |err| {
            options.deinit();
            return err;
        };
        self.* = .{
            .filter_options = options,
            .filters = filters,
            .allocator = allocator,
            .model = MarkersModel.init(allocator),
            .view_model = @import("./markersTreeViewer.zig").MarkersViewModel.init(allocator, mode_key),
            .rows = .empty,
            .marker_rows = .empty,
            .dom_placements = .empty,
            .tree_visibility = tree_visibility,
            .filter_widget = .init(allocator, focus_key, window),
            .on_did_change = Emitter(void).init(allocator),
        };
        errdefer self.deinit();
        _ = try self.view_model.on_did_change_view_mode.listen(self, onDidChangeViewMode);
        _ = try self.filters.on_did_change.listen(self, onFiltersChanged);
        _ = try self.filter_widget.on_did_change_filter_text.listen(self, onFilterTextChanged);
        _ = try self.filter_widget.on_did_accept_filter_text.listen(self, onAcceptFilterText);
    }

    pub fn attachList(self: *MarkersView, service: *list_service.ListService) !void {
        if (self.list_focus != null) return;
        self.list_focus = .init(service.allocator);
        errdefer {
            self.list_focus.?.deinit();
            self.list_focus = null;
        }
        const focus = if (self.list_focus) |*value| value else unreachable;
        _ = try focus.on_did_change.listen(self, updateRangeHighlights);
        _ = try focus.on_did_change_selection.listen(self, updateRangeHighlights);
        try service.register(.{
            .context = self,
            .focus = focus,
            .run = runListCommand,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .selection_navigation = true,
            .scroll_boundary = listScrollBoundary,
            .has_focus = listHasFocus,
            .focus_index = listFocusIndexHook,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .clear_selection = clearListSelection,
        });
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        return if (self.selectedMarker() != null) 1 else 0;
    }

    fn listHasFocus(context: *anyopaque) bool {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        return self.listFocusIndex() != null;
    }

    fn listFocusIndex(self: *const MarkersView) ?usize {
        if (self.activeMarkerCount() == 0) return null;
        return self.focus_index;
    }

    fn listFocusIndexHook(context: *anyopaque) ?usize {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        return self.listFocusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        if (self.activeMarkerCount() == 0 or self.selection >= self.activeMarkerCount()) return &.{};
        self.selection_slice[0] = self.selection;
        return self.selection_slice[0..1];
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        if (indices.len == 0 or indices[0] >= self.activeMarkerCount()) {
            if (!self.selection_active) return;
            self.selection_active = false;
            self.notifyChanged();
            return;
        }
        if (self.selection_active and self.selection == indices[0]) return;
        self.selection = indices[0];
        self.selection_active = true;
        self.notifyChanged();
    }

    fn clearListSelection(context: *anyopaque, _: bool) void {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        if (!self.selection_active and self.focus_index == null) return;
        self.selection_active = false;
        self.focus_index = null;
        self.notifyChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        return list_service.scrollBoundaryFor(
            @floatFromInt(self.scroll),
            @floatFromInt(self.displayRowCount()),
            @floatFromInt(self.visible_rows),
        );
    }

    pub fn setListFocused(self: *MarkersView, focused: bool) void {
        if (self.list_focus) |*focus| focus.setFocused(focused);
    }

    pub fn deinit(self: *MarkersView) void {
        if (self.icon_listener) |listener| listener.dispose();
        if (self.configuration_listener) |listener| listener.dispose();
        self.tree_visibility.dispose();
        self.filter_widget.deinit();
        self.filter_options.deinit();
        self.unlisten();
        if (self.list_focus) |*focus| focus.deinit();
        self.list_focus = null;
        if (self.range_highlights) |*highlights| highlights.deinit();
        self.filters.deinit();
        self.on_did_change.deinit();
        if (self.table) |table| table.deinit();
        self.table = null;
        if (self.active_editor_listener) |listener| listener.dispose();
        self.clearCurrentActiveEditor();
        if (self.row_host) |*host| {
            // `ViewBody.deinit()` may already have dropped the mounted subtree.
            if (self.body.element != null and self.dom_root == self.body.element) host.destroy();
            host.deinit();
            self.row_host = null;
        }
        self.dom_placements.deinit(self.allocator);
        self.body.deinit();
        self.rows.deinit(self.allocator);
        self.marker_rows.deinit(self.allocator);
        self.view_model.deinit();
        self.model.deinit();
        self.* = undefined;
    }

    fn unlisten(self: *MarkersView) void {
        if (self.listener) |listener| {
            if (self.service) |service| service.on_marker_changed.unlisten(listener);
            self.listener = null;
        }
    }

    pub fn setService(self: *MarkersView, service: ?*MarkerService) void {
        if (self.service == service) {
            self.refresh() catch {};
            return;
        }
        self.unlisten();
        self.service = service;
        if (service) |value| {
            self.listener = value.on_marker_changed.listen(self, onMarkerChanged) catch null;
        }
        self.refresh() catch {};
    }

    fn onMarkerChanged(_: MarkerChangeEvent, self: *MarkersView) !void {
        self.refresh() catch {};
    }

    pub fn refresh(self: *MarkersView) !void {
        var fingerprint = self.captureSelection();
        defer if (fingerprint) |*value| value.deinit(self.allocator);

        // Rows borrow marker records from the service. Clear them before the
        // model rebuild: on an allocation failure the rows would otherwise
        // keep pointers to markers the service retires when this event ends.
        self.rows.clearRetainingCapacity();
        self.marker_rows.clearRetainingCapacity();

        if (self.service) |service| {
            try self.model.refresh(service);
        } else {
            self.model.reset();
        }
        try self.rebuildRows();
        self.view_model.clear();
        for (self.model.resourceMarkers()) |group| {
            for (group.markers.items) |marker| _ = try self.view_model.add(marker);
        }
        if (self.widget_mode == .table) try self.resetTable();
        self.restoreSelection(fingerprint);
        self.clampSelection();
        self.focus_index = if (self.activeMarkerCount() == 0 or !self.selection_active) null else self.selection;
        self.updateFilterStats();
        self.notifyChanged();
    }

    fn rebuildRows(self: *MarkersView) !void {
        self.rows.clearRetainingCapacity();
        self.marker_rows.clearRetainingCapacity();
        self.counts = .{};

        for (self.model.resourceMarkers()) |group| {
            for (group.markers.items) |marker| {
                switch (marker.severity) {
                    markers.MarkerSeverity.Error => self.counts.errors += 1,
                    markers.MarkerSeverity.Warning => self.counts.warnings += 1,
                    markers.MarkerSeverity.Info => self.counts.infos += 1,
                    else => {},
                }
            }
        }

        var filtered_resources: std.ArrayList(*ResourceMarkers) = .empty;
        defer filtered_resources.deinit(self.allocator);
        const resources = try self.filterResources(&filtered_resources);
        const items = try self.filter_options.filterMarkers(self.allocator, resources, .tree);
        defer {
            for (items) |*item| item.deinit(self.allocator);
            self.allocator.free(items);
        }
        var included = std.AutoHashMap(*const markers.Marker, void).init(self.allocator);
        defer included.deinit();
        for (items) |item| try included.put(item.marker, {});

        for (self.model.resourceMarkers()) |group| {
            var wrote_resource = false;
            for (group.markers.items) |marker| {
                if (!included.contains(marker)) continue;
                if (!wrote_resource) {
                    try self.rows.append(self.allocator, .{
                        .kind = .resource,
                        .resource = group,
                        .depth = 0,
                    });
                    wrote_resource = true;
                }
                const row_index = self.rows.items.len;
                try self.marker_rows.append(self.allocator, .{
                    .resource = group,
                    .marker = marker,
                    .row_index = row_index,
                });
                try self.rows.append(self.allocator, .{
                    .kind = .marker,
                    .resource = group,
                    .marker = marker,
                    .depth = 1,
                });
            }
        }
    }

    fn notifyChanged(self: *MarkersView) void {
        if (self.widget_mode == .table) self.syncTableSelection();
        self.on_did_change.fire({}) catch {};
        if (self.list_focus) |*focus| focus.notifySelectionChanged();
    }

    fn captureSelection(self: *MarkersView) ?Fingerprint {
        const selected = self.selectedMarker() orelse return null;
        const key = self.selectedResourceKey() orelse return null;
        const key_copy = self.allocator.dupe(u8, key) catch return null;
        const message_copy = self.allocator.dupe(u8, selected.message) catch {
            self.allocator.free(key_copy);
            return null;
        };
        return .{
            .key = key_copy,
            .line = selected.start_line_number,
            .column = selected.start_column,
            .message = message_copy,
        };
    }

    fn restoreSelection(self: *MarkersView, fingerprint: ?Fingerprint) void {
        if (fingerprint) |wanted| {
            for (0..self.activeMarkerCount()) |index| {
                const marker = self.activeMarkerAt(index) orelse continue;
                const resource = self.resourceForMarker(marker) orelse continue;
                if (!std.mem.eql(u8, resource.key, wanted.key)) continue;
                if (marker.start_line_number != wanted.line) continue;
                if (marker.start_column != wanted.column) continue;
                if (!std.mem.eql(u8, marker.message, wanted.message)) continue;
                self.selection = index;
                self.selection_active = true;
                return;
            }
        }
        if (self.activeMarkerCount() == 0) {
            self.selection = 0;
        } else if (self.selection >= self.activeMarkerCount()) {
            self.selection = self.activeMarkerCount() - 1;
        }
    }

    fn clampSelection(self: *MarkersView) void {
        if (self.activeMarkerCount() == 0) {
            self.selection = 0;
            self.scroll = 0;
            return;
        }
        if (self.selection >= self.activeMarkerCount()) {
            self.selection = self.activeMarkerCount() - 1;
        }
    }

    pub fn markerCount(self: *const MarkersView) usize {
        return self.activeMarkerCount();
    }

    pub fn rowCount(self: *const MarkersView) usize {
        return self.rows.items.len;
    }

    pub fn resourceCount(self: *const MarkersView) usize {
        return self.model.resourceMarkers().len;
    }

    pub fn rowsSlice(self: *const MarkersView) []const Row {
        return self.rows.items;
    }

    pub fn markerRows(self: *const MarkersView) []const MarkerRow {
        return self.marker_rows.items;
    }

    pub fn selectedMarker(self: *const MarkersView) ?*markers.Marker {
        if (!self.selection_active) return null;
        return self.activeMarkerAt(self.selection);
    }

    /// Port of updateRangeHighlights. ListFocus reports the active widget
    /// and selection transitions that the browser reads through the DOM.
    fn updateRangeHighlights(_: void, self: *MarkersView) !void {
        const highlights = if (self.range_highlights) |*value| value else return;
        highlights.removeHighlightRange();
        const list = self.list_focus orelse return;
        if (!list.focused) return;
        const marker = self.selectedMarker() orelse return;
        if (std.mem.eql(u8, marker.resource.scheme, "file")) {
            highlights.highlightRange(marker.resource.path, markerRange(marker));
        }
    }

    pub fn selectedResource(self: *const MarkersView) ?*ResourceMarkers {
        if (!self.selection_active) return null;
        const marker = self.selectedMarker() orelse return null;
        return self.resourceForMarker(marker);
    }

    fn selectedResourceKey(self: *const MarkersView) ?[]const u8 {
        const group = self.selectedResource() orelse return null;
        return group.key;
    }

    pub fn moveSelection(self: *MarkersView, delta: isize) bool {
        const count = self.activeMarkerCount();
        if (count == 0) return false;
        const next = if (!self.selection_active)
            (if (delta >= 0) 0 else count - 1)
        else
            offsetClamped(self.selection, delta, count - 1);
        if (self.selection_active and next == self.selection) return false;
        self.selection = next;
        self.selection_active = true;
        self.focus_index = next;
        self.notifyChanged();
        return true;
    }

    pub fn selectMarkerRow(self: *MarkersView, index: usize) bool {
        if (index >= self.activeMarkerCount()) return false;
        if (self.selection_active and index == self.selection) return false;
        self.selection = index;
        self.selection_active = true;
        self.focus_index = index;
        self.notifyChanged();
        return true;
    }

    /// Row index of the selected marker in the flattened list, or null.
    pub fn selectedRowIndex(self: *const MarkersView) ?usize {
        if (!self.selection_active) return null;
        if (self.widget_mode == .table) {
            if (self.selection >= self.activeMarkerCount()) return null;
            return self.selection;
        }
        if (self.marker_rows.items.len == 0) return null;
        if (self.selection >= self.marker_rows.items.len) return null;
        return self.marker_rows.items[self.selection].row_index;
    }

    pub const Thumb = struct { start: usize, length: usize };

    pub fn updateScroll(self: *MarkersView, height: usize) void {
        const previous_scroll = self.scroll;
        const previous_height = self.visible_rows;
        self.visible_rows = height;
        if (height == 0 or self.displayRowCount() == 0) {
            self.scroll = 0;
            if (previous_scroll != self.scroll or previous_height != height) self.notifyScrollChanged();
            return;
        }
        const selected_row = self.selectedRowIndex() orelse {
            self.scroll = 0;
            if (previous_scroll != self.scroll or previous_height != height) self.notifyScrollChanged();
            return;
        };
        if (selected_row < self.scroll) self.scroll = selected_row;
        if (height > 0 and selected_row >= self.scroll + height) {
            self.scroll = selected_row - height + 1;
        }
        const max_scroll = self.displayRowCount() -| height;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
        if (previous_scroll != self.scroll or previous_height != height) self.notifyScrollChanged();
    }

    fn notifyScrollChanged(self: *MarkersView) void {
        if (self.list_focus) |*focus| focus.notifyScrollChanged();
    }

    fn onRowHostScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *MarkersView = @ptrCast(@alignCast(context orelse return));
        const max_scroll = self.displayRowCount() -| self.visible_rows;
        const next = @min(top, max_scroll);
        if (next == self.scroll) return;
        self.scroll = next;
        self.notifyScrollChanged();
        if (self.body.element) |body| if (body.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    pub fn scrollBy(self: *MarkersView, delta: isize, height: usize) void {
        const previous_scroll = self.scroll;
        const previous_height = self.visible_rows;
        self.visible_rows = height;
        const max_scroll = self.displayRowCount() -| height;
        self.scroll = offsetClamped(self.scroll, delta, max_scroll);
        if (previous_scroll != self.scroll or previous_height != height) self.notifyScrollChanged();
    }

    pub fn scrollbarThumb(self: *const MarkersView, height: usize) Thumb {
        const total = self.displayRowCount();
        if (total <= height or height == 0) return .{ .start = 0, .length = height };
        const length = @max(@as(usize, 1), height * height / total);
        const max_start = height - length;
        const start = if (total - height == 0) 0 else self.scroll * max_start / (total - height);
        return .{ .start = start, .length = length };
    }

    pub fn mount(self: *MarkersView, parent: *ui.Node) !void {
        if (self.body.element == null and self.dom_root != null) self.releaseDomState();
        try self.body.mountWithListener(parent, .{
            .context = self,
            .key_down = onKeyDown,
            .mouse_down = onMouse,
            .wheel = onMouse,
        });
    }

    /// Drops the retained DOM state for a body element that is no longer
    /// mounted. `RowHost.deinit` only releases templates and row state; the
    /// detached document subtree is already owned and collected by `ui`.
    fn releaseDomState(self: *MarkersView) void {
        if (self.row_host) |*host| host.deinit();
        self.row_host = null;
        self.dom_root = null;
        self.dom_width = 0;
        self.overlay = null;
        self.header_title = null;
        self.header_counts = null;
        self.header_divider = null;
        self.empty_message = null;
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *MarkersView = @ptrCast(@alignCast(context.?));
        if (self.handleMouse(event, event.current_target.?.boundingRect(), .{ .show_header = false }) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *MarkersView = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (event.key != .escape and (self.handleKey(event) catch false)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(self: *MarkersView, event: *const ui.KeyEvent) !bool {
        switch (event.key) {
            .up => return self.move(-1),
            .down => return self.move(1),
            .page_up => return self.move(-8),
            .page_down => return self.move(8),
            .home => return self.selectEdge(0),
            .end => return self.selectEdge(self.markerCount() -| 1),
            .enter => {
                if (self.selectedMarker()) |marker| {
                    try self.openFileAtElement(marker, false, true);
                    return true;
                }
                return false;
            },
            .escape => {
                const layout = self.layout_service orelse return false;
                layout.focusPart(.editor);
                return true;
            },
            else => return false,
        }
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        _ = try self.handleKey(&.{ .key = operation.key() });
    }

    fn move(self: *MarkersView, delta: isize) bool {
        const moved = self.moveSelection(delta);
        if (moved) self.previewSelection();
        return moved;
    }

    fn selectEdge(self: *MarkersView, index: usize) bool {
        const moved = self.selectMarkerRow(index);
        if (moved) self.previewSelection();
        return moved;
    }

    fn previewSelection(self: *MarkersView) void {
        const marker = self.selectedMarker() orelse return;
        self.openFileAtElement(marker, true, false) catch {};
    }

    /// Marker.range in markersModel.ts exposes the coordinates of the raw marker.
    pub fn markerRange(marker: *const markers.Marker) @import("../../../../editor/common/core/range.zig").Range {
        return .init(marker.start_line_number, marker.start_column, marker.end_line_number, marker.end_column);
    }

    pub fn showQuickFixes(self: *MarkersView, marker: *const markers.Marker) void {
        const row = self.view_model.get(marker) orelse return;
        row.quick_fix_action.run();
    }

    pub fn openFileAtElement(self: *MarkersView, marker: *const markers.Marker, preserve_focus: bool, pinned: bool) !void {
        const editors = self.editor_service orelse return;
        if (!std.mem.eql(u8, marker.resource.scheme, "file")) return;
        // Opening can dispatch a marker change before it returns. Keep the
        // selection and resource independent of the service-owned row.
        const selection = markerRange(marker);
        const path = try self.allocator.dupe(u8, marker.resource.path);
        defer self.allocator.free(path);
        try editors.openEditor(path, .{
            .selection_model = selection,
            .preserve_focus = preserve_focus,
            .pinned = pinned,
            .reveal_if_visible = true,
        });
        if (self.range_highlights) |*highlights| {
            if (preserve_focus) highlights.highlightRange(path, selection) else highlights.removeHighlightRange();
        }
    }

    /// Clicking a marker row selects and previews it. Clicking a file group row
    /// selects its first marker, matching the tree's resource-row behavior.
    pub fn handleMouse(self: *MarkersView, event: *const ui.MouseEvent, rect: ui.Rect, options: RenderOptions) !bool {
        if (event.kind == .wheel) {
            const table_header = if (self.widget_mode == .table) table_mod.header_row_height else 0;
            const height = rect.h.snap() -| options.headerRows() -| table_header;
            if (self.widget_mode == .table) {
                const delta: isize = if (event.delta_y > 0) 3 else if (event.delta_y < 0) -3 else 0;
                self.scrollBy(delta, height);
                return true;
            }
            if (self.row_host) |*host| return host.scroll_view.handleWheel(event);
            return false;
        }
        if (event.kind != .down and event.kind != .click) return false;
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (event.x < x or event.x >= x + width) return false;
        if (event.y < y or event.y >= y + height) return false;
        const table_header = if (self.widget_mode == .table) table_mod.header_row_height else 0;
        const list_top = y + options.headerRows() + table_header;
        const list_height = height -| options.headerRows() -| table_header;
        if (event.y < list_top) return false;
        const visible_index = event.y - list_top;
        if (visible_index >= list_height) return false;
        self.updateScroll(list_height);
        if (self.widget_mode == .table) {
            const table_index = self.scroll + visible_index;
            if (table_index >= self.activeMarkerCount()) return false;
            if (!self.selectMarkerRow(table_index)) return false;
            self.previewSelection();
            return true;
        }
        const row_index = if (event.target != null) self.rowIndexFromEventTarget(event) orelse return false else self.scroll + visible_index;
        if (row_index >= self.rowCount()) return false;
        const row = self.rowsSlice()[row_index];
        const marker_index = switch (row.kind) {
            .marker => self.markerIndexForRow(row_index) orelse return false,
            .resource => self.firstMarkerForResource(row.resource.key) orelse return false,
        };
        if (!self.selectMarkerRow(marker_index)) return false;
        self.previewSelection();
        return true;
    }

    /// Port of `ListView.getItemIndexFromEventTarget`: walk from a nested row
    /// target (label, icon, surface) to the indexed row, bounded by the row
    /// host's rows container and scrollable element. An indexed ancestor
    /// outside the rows cannot select an item.
    fn rowIndexFromEventTarget(self: *const MarkersView, event: *const ui.MouseEvent) ?usize {
        const host = if (self.row_host) |*value| value else return null;
        const scrollable = host.scroll_view.root;
        const rows_container = host.scroll_view.content;
        var current = event.target;
        while (current) |node| : (current = node.parent) {
            if (node == rows_container) break;
            if (!node.isElement() or !scrollable.contains(node)) break;
            const value = node.getAttribute("data-index") orelse continue;
            return std.fmt.parseUnsigned(usize, value, 10) catch continue;
        }
        return null;
    }

    fn markerIndexForRow(self: *const MarkersView, row_index: usize) ?usize {
        for (self.markerRows(), 0..) |row, index| {
            if (row.row_index == row_index) return index;
        }
        return null;
    }

    fn firstMarkerForResource(self: *const MarkersView, key: []const u8) ?usize {
        for (self.markerRows(), 0..) |row, index| {
            if (std.mem.eql(u8, row.resource.key, key)) return index;
        }
        return null;
    }

    pub const RenderOptions = struct {
        /// The panel title carries the view name and counts, so the embedded
        /// view starts directly with the list. Standalone callers keep the
        /// upstream-shaped "PROBLEMS" header row and divider.
        show_header: bool = true,

        fn headerRows(self: RenderOptions) usize {
            return if (self.show_header) 2 else 0;
        }
    };

    pub fn render(self: *MarkersView, rect: ui.Rect, focused: bool, options: RenderOptions) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        if (self.widget_mode == .table) {
            try self.renderTableBody(x, y, width, height, focused, options);
        } else {
            try self.renderDomBody(x, y, width, height, focused, options);
        }
    }

    const MarkersDomTemplate = struct {
        row: *ui.Node,
        surface: *ui.Node,
        label: *ui.Node,
        severity: *ui.Node,
        message: *ui.Node,
    };

    fn markersDomRenderer(self: *MarkersView) ui.RowRenderer {
        return .{
            .context = self,
            .render_template = markersDomTemplate,
            .render_element = markersDomElement,
            .dispose_template = disposeMarkersDomTemplate,
        };
    }

    fn disposeMarkersDomTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *MarkersDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn markersDomTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(MarkersDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try container.appendChild(try doc.createElement(.div));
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
        const label = try createDomRun(doc, surface);
        const severity = try createDomRun(doc, surface);
        const message = try createDomRun(doc, surface);
        try hideDomRun(label);
        try hideDomRun(severity);
        try hideDomRun(message);
        template.* = .{
            .row = container,
            .surface = surface,
            .label = label,
            .severity = severity,
            .message = message,
        };
        return @ptrCast(template);
    }

    fn markersDomElement(
        context: *anyopaque,
        _: *const anyopaque,
        index: usize,
        template_ptr: *anyopaque,
        details: ui.RowDetails,
    ) anyerror!void {
        const self: *MarkersView = @ptrCast(@alignCast(context));
        const template: *MarkersDomTemplate = @ptrCast(@alignCast(template_ptr));
        if (index >= self.rows.items.len) return;
        try dom_list.setRowIndex(template.row, index);
        const width = if (self.row_host) |*host| host.contentWidth() else self.dom_width;
        self.dom_width = width;

        const background = ui.Color{ .r = 30, .g = 30, .b = 33 };
        const row_bg = if (details.selected)
            (if (details.focused) ui.Color{ .r = 38, .g = 79, .b = 120 } else ui.Color{ .r = 32, .g = 34, .b = 40 })
        else
            background;
        const row_fg = if (details.selected) ui.Color{ .r = 240, .g = 240, .b = 240 } else ui.Color{ .r = 190, .g = 190, .b = 190 };
        const entry = self.rows.items[index];
        switch (entry.kind) {
            .resource => {
                try template.surface.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .percent = 100 },
                    .height = .{ .percent = 100 },
                    .display = .flex,
                    .align_items = .center,
                    .padding = .{ .left = 1, .right = 1 },
                    .overflow = .hidden,
                    .background = background,
                    .pointer = .pointer,
                });
                try hideDomRun(template.severity);
                try hideDomRun(template.message);
                var label_buf: [1024]u8 = undefined;
                var displayed_total: usize = 0;
                for (self.marker_rows.items) |marker_row| {
                    if (marker_row.resource == entry.resource) displayed_total += 1;
                }
                const relative = if (self.labels) |labels|
                    try labels.getUriLabel(self.allocator, entry.resource.resource.toUri(), .{ .relative = true })
                else
                    null;
                defer if (relative) |value| self.allocator.free(value);
                const label = std.fmt.bufPrint(&label_buf, "{s} ({d})", .{
                    relative orelse entry.resource.path,
                    displayed_total,
                }) catch entry.resource.path;
                try template.label.setStyle(.{
                    .flex_grow = 1,
                    .min_width = .{ .cells = 0 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .text_overflow = .ellipsis,
                    .color = .{ .r = 200, .g = 200, .b = 200 },
                    .bold = true,
                });
                try template.label.firstChild().?.setTextContent(label);
            },
            .marker => {
                const marker = entry.marker.?;
                try template.surface.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .percent = 100 },
                    .height = .{ .percent = 100 },
                    .display = .flex,
                    .align_items = .center,
                    .padding = .{ .left = 2, .right = 1 },
                    .overflow = .hidden,
                    .background = background,
                    .pointer = .pointer,
                });
                try hideDomRun(template.label);
                try template.severity.setStyle(.{
                    .width = .{ .cells = 2 },
                    .flex_shrink = 0,
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .color = severityColor(marker.severity),
                    .background = row_bg,
                });
                try template.severity.firstChild().?.setTextContent(severityGlyph(marker.severity, self.icons));

                var line_buf: [32]u8 = undefined;
                const position = std.fmt.bufPrint(&line_buf, "{d}:{d}", .{
                    marker.start_line_number,
                    marker.start_column,
                }) catch "";
                var message_buf: [1024]u8 = undefined;
                const message = if (marker.source) |source_name|
                    std.fmt.bufPrint(&message_buf, "{s}  {s}  ({s})", .{ position, marker.message, source_name }) catch marker.message
                else
                    std.fmt.bufPrint(&message_buf, "{s}  {s}", .{ position, marker.message }) catch marker.message;
                try template.message.setStyle(.{
                    .flex_grow = 1,
                    .min_width = .{ .cells = 0 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .text_overflow = .ellipsis,
                    .color = row_fg,
                    .background = row_bg,
                });
                try template.message.firstChild().?.setTextContent(message);
            },
        }
    }

    /// Builds the header and empty-state runs, then mounts the visible row
    /// window through the shared row host. Selection and scroll state stay in
    /// this view; the host owns row nodes, templates and scroll geometry.
    fn renderDomBody(
        self: *MarkersView,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        options: RenderOptions,
    ) !void {
        const background = ui.Color{ .r = 30, .g = 30, .b = 33 };
        const root = try self.body.layout(x, y, width, height, background);
        const doc = root.ownerDocument();
        if (self.dom_root != root) {
            self.releaseDomState();
            self.dom_root = root;
        }
        const header_rows = options.headerRows();
        const list_height = height -| header_rows;

        if (self.row_host == null) {
            self.row_host = try ui.RowHost.init(self.allocator, doc, root, self.markersDomRenderer(), .{
                .left = 0,
                .top = @floatFromInt(header_rows),
                .width = width,
                .height = list_height,
                .content_height = @floatFromInt(self.rowCount()),
                .initial_scroll = @min(self.scroll, self.rowCount()),
                .background = background,
                .track_color = self.scrollbarStyle().track,
                .thumb_color = self.scrollbarStyle().thumb,
                .thumb_hover_color = self.scrollbarStyle().hover,
                .thumb_active_color = self.scrollbarStyle().active,
                .handle_mouse_wheel = true,
                .wheel_scroll_scale = 3,
                .on_scroll = .{ .context = self, .callback = onRowHostScroll },
            });
        }
        const overlay = try self.ensureOverlay(doc, root);

        if (options.show_header) {
            try self.ensureHeaderNodes(doc, overlay);
            try setDomRunAt(self.header_title.?, 1, 0, width -| 2, "PROBLEMS", .{ .r = 220, .g = 220, .b = 220 }, focused, false, null);

            var count_buf: [64]u8 = undefined;
            var count_len: usize = 0;
            const base_counts = std.fmt.bufPrint(&count_buf, "\u{2716} {d}  \u{26A0} {d}", .{
                self.counts.errors,
                self.counts.warnings,
            }) catch "";
            count_len = base_counts.len;
            if (self.counts.infos > 0) {
                const info = std.fmt.bufPrint(count_buf[count_len..], "  \u{2139} {d}", .{self.counts.infos}) catch "";
                count_len += info.len;
            }
            const counts = count_buf[0..count_len];
            if (counts.len > 0 and width > counts.len + 1) {
                try setDomRunAt(self.header_counts.?, width -| counts.len -| 1, 0, counts.len, counts, .{ .r = 170, .g = 170, .b = 170 }, false, false, background);
            } else {
                try hideDomRun(self.header_counts.?);
            }

            if (height > 1) {
                const divider = try repeatChar(self.allocator, '\u{2500}', width);
                defer self.allocator.free(divider);
                try setDomRunAt(self.header_divider.?, 0, 1, width, divider, .{ .r = 70, .g = 70, .b = 70 }, false, false, null);
            } else {
                try hideDomRun(self.header_divider.?);
            }
        } else {
            if (self.header_title) |node| try hideDomRun(node);
            if (self.header_counts) |node| try hideDomRun(node);
            if (self.header_divider) |node| try hideDomRun(node);
        }

        if (self.markerCount() == 0) {
            if (self.empty_message == null) self.empty_message = try createDomRun(doc, overlay);
            try setDomRunAt(self.empty_message.?, 1, header_rows, width -| 2, "No problems detected", .{ .r = 150, .g = 150, .b = 150 }, false, false, background);
        } else if (self.empty_message) |node| {
            try hideDomRun(node);
        }

        try self.renderRowHost(width, header_rows, list_height, background, focused);
        if (root.lastChild() != overlay) _ = try root.appendChild(overlay);
    }

    fn renderTableBody(
        self: *MarkersView,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        options: RenderOptions,
    ) !void {
        const background = ui.Color{ .r = 30, .g = 30, .b = 33 };
        const root = try self.body.layout(x, y, width, height, background);
        const doc = root.ownerDocument();
        if (self.dom_root != root) {
            self.releaseDomState();
            self.dom_root = root;
        }
        const header_rows = options.headerRows();
        const table_height = height -| header_rows;
        if (table_height == 0) return;
        self.updateScroll(table_height -| table_mod.header_row_height);
        const overlay = try self.ensureOverlay(doc, root);

        if (options.show_header) {
            try self.ensureHeaderNodes(doc, overlay);
            try setDomRunAt(self.header_title.?, 1, 0, width -| 2, "PROBLEMS", .{ .r = 220, .g = 220, .b = 220 }, focused, false, null);
            var count_buf: [64]u8 = undefined;
            const base_counts = std.fmt.bufPrint(&count_buf, "\u{2716} {d}  \u{26A0} {d}", .{
                self.counts.errors,
                self.counts.warnings,
            }) catch "";
            if (self.counts.infos > 0) {
                var count_len = base_counts.len;
                const info = std.fmt.bufPrint(count_buf[count_len..], "  \u{2139} {d}", .{self.counts.infos}) catch "";
                count_len += info.len;
                if (count_len > 0 and width > count_len + 1) {
                    try setDomRunAt(self.header_counts.?, width -| count_len -| 1, 0, count_len, count_buf[0..count_len], .{ .r = 170, .g = 170, .b = 170 }, false, false, background);
                } else {
                    try hideDomRun(self.header_counts.?);
                }
            } else if (width > base_counts.len + 1) {
                try setDomRunAt(self.header_counts.?, width -| base_counts.len -| 1, 0, base_counts.len, base_counts, .{ .r = 170, .g = 170, .b = 170 }, false, false, background);
            } else {
                try hideDomRun(self.header_counts.?);
            }
            if (height > 1) {
                const divider = try repeatChar(self.allocator, '\u{2500}', width);
                defer self.allocator.free(divider);
                try setDomRunAt(self.header_divider.?, 0, 1, width, divider, .{ .r = 70, .g = 70, .b = 70 }, false, false, null);
            } else {
                try hideDomRun(self.header_divider.?);
            }
        } else {
            if (self.header_title) |node| try hideDomRun(node);
            if (self.header_counts) |node| try hideDomRun(node);
            if (self.header_divider) |node| try hideDomRun(node);
        }

        if (self.markerCount() == 0) {
            if (self.empty_message == null) self.empty_message = try createDomRun(doc, overlay);
            try setDomRunAt(self.empty_message.?, 1, header_rows + table_mod.header_row_height, width -| 2, "No problems detected", .{ .r = 150, .g = 150, .b = 150 }, false, false, background);
        } else if (self.empty_message) |node| {
            try hideDomRun(node);
        }

        const table = self.table orelse return;
        const scrollbar = self.scrollbarStyle();
        table.setScrollbarStyle(scrollbar.track, scrollbar.thumb, scrollbar.hover, scrollbar.active);
        table.setFocused(focused);
        table.setScrollTop(@floatFromInt(self.scroll));
        try table.render(doc, root, ui.Rect.fromFloats(
            @floatFromInt(x),
            @floatFromInt(y + header_rows),
            @floatFromInt(width),
            @floatFromInt(table_height),
        ), background);
        self.scroll = @intFromFloat(@floor(table.scrollTop()));
        if (root.lastChild() != overlay) _ = try root.appendChild(overlay);
    }

    fn ensureOverlay(self: *MarkersView, doc: *ui.Document, root: *ui.Node) !*ui.Node {
        if (self.overlay == null) {
            const overlay = try doc.createElement(.div);
            try overlay.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .pointer_events = .none,
            });
            self.overlay = overlay;
        }
        const overlay = self.overlay.?;
        if (overlay.parent != root) _ = try root.appendChild(overlay);
        return overlay;
    }

    fn ensureHeaderNodes(self: *MarkersView, doc: *ui.Document, overlay: *ui.Node) !void {
        if (self.header_title == null) self.header_title = try createDomRun(doc, overlay);
        if (self.header_counts == null) self.header_counts = try createDomRun(doc, overlay);
        if (self.header_divider == null) self.header_divider = try createDomRun(doc, overlay);
    }

    fn renderRowHost(self: *MarkersView, width: usize, header_rows: usize, list_height: usize, background: ui.Color, focused: bool) !void {
        const host = if (self.row_host) |*value| value else return;
        host.options.left = 0;
        host.options.top = @floatFromInt(header_rows);
        host.options.width = width;
        host.options.height = list_height;
        host.options.background = background;
        host.options.scrollbar = true;
        const scrollbar = self.scrollbarStyle();
        host.options.track_color = scrollbar.track;
        host.options.thumb_color = scrollbar.thumb;
        host.options.thumb_hover_color = scrollbar.hover;
        host.options.thumb_active_color = scrollbar.active;
        host.options.handle_mouse_wheel = true;
        host.options.wheel_scroll_scale = 3;

        self.updateScroll(list_height);
        const scroll = @min(self.scroll, self.rowCount() -| list_height);
        self.dom_placements.clearRetainingCapacity();
        const end = @min(scroll + list_height, self.rowCount());
        var index = @min(scroll, self.rowCount());
        while (index < end) : (index += 1) {
            try self.dom_placements.append(self.allocator, .{
                .index = index,
                .element = @ptrCast(&self.rows.items[index]),
                .top = @floatFromInt(index),
                .height = 1,
            });
        }
        try host.render(@floatFromInt(self.rowCount()), scroll, self.dom_placements.items, .{
            .selected = self.selectedRowIndex(),
            .focused = focused,
            .hovered = null,
            .list_hovered = false,
            .render_indent_guides = false,
        });
    }
};

fn sameActiveResourcePath(resource_path: []const u8, active_path: []const u8) bool {
    if (active_path.len > resource_path.len) return false;
    const boundary = resource_path.len - active_path.len;
    for (resource_path[boundary..], active_path) |resource_ch, active_ch| {
        const resource_sep = resource_ch == '/' or resource_ch == '\\';
        const active_sep = active_ch == '/' or active_ch == '\\';
        if (resource_sep != active_sep or (!resource_sep and resource_ch != active_ch)) return false;
    }
    return boundary == 0 or resource_path[boundary - 1] == '/' or resource_path[boundary - 1] == '\\';
}

fn severityGlyph(severity: u32, icons: ?icon_presentation.IIconPresenter) []const u8 {
    const value: icon_presentation.Icon = switch (severity) {
        markers.MarkerSeverity.Error => icon_presentation.codicon(codicons.Codicon.@"error", "✖"),
        markers.MarkerSeverity.Warning => icon_presentation.codicon(codicons.Codicon.warning, "⚠"),
        markers.MarkerSeverity.Info => icon_presentation.codicon(codicons.Codicon.info, "ℹ"),
        else => icon_presentation.codicon(codicons.Codicon.lightbulb, "·"),
    };
    return if (icons) |presenter| presenter.resolveIcon(value) else value.fallback;
}

fn severityColor(severity: u32) ui.Color {
    return switch (severity) {
        markers.MarkerSeverity.Error => .{ .r = 241, .g = 76, .b = 76 },
        markers.MarkerSeverity.Warning => .{ .r = 204, .g = 167, .b = 0 },
        markers.MarkerSeverity.Info => .{ .r = 55, .g = 148, .b = 255 },
        else => .{ .r = 138, .g = 138, .b = 138 },
    };
}

fn createDomRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn hideDomRun(span: *ui.Node) !void {
    try span.setStyle(.{ .display = .none });
}

fn setDomRun(
    span: *ui.Node,
    left: usize,
    width: usize,
    text: []const u8,
    color: ui.Color,
    bold: bool,
    dim: bool,
    background: ?ui.Color,
) !void {
    try setDomRunAt(span, left, 0, width, text, color, bold, dim, background);
}

/// Updates one positioned text run. The run keeps its span and text nodes
/// across renders so relayout only rewrites text and geometry.
fn setDomRunAt(
    span: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    text: []const u8,
    color: ui.Color,
    bold: bool,
    dim: bool,
    background: ?ui.Color,
) !void {
    if (width == 0 or text.len == 0) return hideDomRun(span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .color = color,
        .bold = bold,
        .dim = dim,
        .background = background,
    });
    try span.firstChild().?.setTextContent(text);
}

fn repeatChar(allocator: Allocator, codepoint: u21, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(codepoint, &buffer) catch 0;
    for (0..count) |_| try out.appendSlice(allocator, buffer[0..length]);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "MarkersView: active resource path comparison accepts Windows slashes" {
    try std.testing.expect(sameActiveResourcePath("C:\\work\\a.ts", "C:/work/a.ts"));
    try std.testing.expect(sameActiveResourcePath("C:\\work\\a.ts", "work/a.ts"));
    try std.testing.expect(!sameActiveResourcePath("C:\\work\\a.ts", "C:/work/b.ts"));
    try std.testing.expect(!sameActiveResourcePath("C:\\work\\a.ts", "k/a.ts"));
}
