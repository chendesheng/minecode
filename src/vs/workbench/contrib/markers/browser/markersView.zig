// Port of the main-window Problems list in
// `src/vs/workbench/contrib/markers/browser/markersView.ts`.
// The terminal renders resource and marker rows as `ui` DOM nodes under a
// `domViewSurface.BodySurface`; `MarkersView` keeps the row model, range map,
// selection, scrolling, preview/opening and hit testing. The filter widget,
// table/tree switcher, quick fixes, related-information children and persisted
// widget state are still unported.

const std = @import("std");
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const domViewSurface = @import("../../../../base/browser/ui/domViewSurface.zig");
const markers = @import("../../../../platform/markers/common/markers.zig");
const marker_service_mod = @import("../../../../platform/markers/common/markerService.zig");
const MarkerService = marker_service_mod.MarkerService;
const MarkerChangeEvent = marker_service_mod.MarkerChangeEvent;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const model_mod = @import("./markersModel.zig");
const MarkersModel = model_mod.MarkersModel;
const ResourceMarkers = model_mod.ResourceMarkers;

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

pub const Host = struct {
    context: *anyopaque,
    open_editor: *const fn (context: *anyopaque, marker: *const markers.Marker, preserve_focus: bool, pinned: bool) anyerror!void,
    selection_changed: *const fn (context: *anyopaque) void,
    workspace_root: *const fn (context: *anyopaque) ?[]const u8,
    focus_editor: *const fn (context: *anyopaque) void,
};

pub const MarkersView = struct {
    pub const ID = @import("../common/markers.zig").Markers.MARKERS_VIEW_ID;
    host: ?Host = null,
    allocator: Allocator,
    service: ?*MarkerService = null,
    model: MarkersModel,
    rows: std.array_list.Managed(Row),
    marker_rows: std.array_list.Managed(MarkerRow),
    selection: usize = 0,
    scroll: usize = 0,
    counts: Counts = .{},
    /// Retained DOM body for the header, visible rows and the cell scrollbar.
    dom_body: ?domViewSurface.BodySurface = null,
    list_scroll_view: ui.ScrollView = undefined,
    on_did_change: Emitter(void),
    listener: ?Emitter(MarkerChangeEvent).ListenerId = null,
    /// Terminal icon resolver supplied by the workbench theme palette.
    icons: ?icon_presentation.IIconPresenter = null,

    pub fn setIconPresenter(self: *MarkersView, icons: ?icon_presentation.IIconPresenter) void {
        self.icons = icons;
    }

    pub fn init(allocator: Allocator) MarkersView {
        return .{
            .allocator = allocator,
            .model = MarkersModel.init(allocator),
            .rows = std.array_list.Managed(Row).init(allocator),
            .marker_rows = std.array_list.Managed(MarkerRow).init(allocator),
            .on_did_change = Emitter(void).init(allocator),
        };
    }

    /// Connect a mounted view after its owner has given it a stable address.
    pub fn attach(self: *MarkersView, service: ?*MarkerService, host: Host) !void {
        if (self.host == null) {
            _ = try self.on_did_change.listen(self, struct {
                fn changed(_: void, view: *MarkersView) !void {
                    const bindings = view.host orelse return;
                    bindings.selection_changed(bindings.context);
                }
            }.changed);
        }
        self.host = host;
        self.setService(service);
    }

    pub fn deinit(self: *MarkersView) void {
        self.unlisten();
        self.on_did_change.deinit();
        if (self.dom_body) |*body| body.deinit();
        self.rows.deinit();
        self.marker_rows.deinit();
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
        self.restoreSelection(fingerprint);
        self.clampSelection();
        try self.on_did_change.fire({});
    }

    fn rebuildRows(self: *MarkersView) !void {
        self.rows.clearRetainingCapacity();
        self.marker_rows.clearRetainingCapacity();
        self.counts = .{};

        for (self.model.resourceMarkers()) |group| {
            try self.rows.append(.{
                .kind = .resource,
                .resource = group,
                .depth = 0,
            });
            for (group.markers.items) |marker| {
                switch (marker.severity) {
                    markers.MarkerSeverity.Error => self.counts.errors += 1,
                    markers.MarkerSeverity.Warning => self.counts.warnings += 1,
                    markers.MarkerSeverity.Info => self.counts.infos += 1,
                    else => {},
                }
                const row_index = self.rows.items.len;
                try self.marker_rows.append(.{
                    .resource = group,
                    .marker = marker,
                    .row_index = row_index,
                });
                try self.rows.append(.{
                    .kind = .marker,
                    .resource = group,
                    .marker = marker,
                    .depth = 1,
                });
            }
        }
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
            for (self.marker_rows.items, 0..) |row, index| {
                if (!std.mem.eql(u8, row.resource.key, wanted.key)) continue;
                if (row.marker.start_line_number != wanted.line) continue;
                if (row.marker.start_column != wanted.column) continue;
                if (!std.mem.eql(u8, row.marker.message, wanted.message)) continue;
                self.selection = index;
                return;
            }
        }
        if (self.marker_rows.items.len == 0) {
            self.selection = 0;
        } else if (self.selection >= self.marker_rows.items.len) {
            self.selection = self.marker_rows.items.len - 1;
        }
    }

    fn clampSelection(self: *MarkersView) void {
        if (self.marker_rows.items.len == 0) {
            self.selection = 0;
            self.scroll = 0;
            return;
        }
        if (self.selection >= self.marker_rows.items.len) {
            self.selection = self.marker_rows.items.len - 1;
        }
    }

    pub fn markerCount(self: *const MarkersView) usize {
        return self.marker_rows.items.len;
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
        if (self.marker_rows.items.len == 0) return null;
        if (self.selection >= self.marker_rows.items.len) return null;
        return self.marker_rows.items[self.selection].marker;
    }

    /// Port of updateRangeHighlights and highlightCurrentSelectedMarkerRange.
    /// The terminal passes actual focus and the active code editor; URI
    /// identity is resolved at the filesystem boundary before highlighting.
    pub fn updateRangeHighlights(self: *const MarkersView, focused: bool, active_editor: ?*@import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor, highlights: *@import("../../../browser/codeeditor.zig").RangeHighlightDecorations, io: std.Io) void {
        highlights.removeHighlightRange();
        if (!focused) return;
        const marker = self.selectedMarker() orelse return;
        if (!std.mem.eql(u8, marker.resource.scheme, "file")) return;
        const editor = active_editor orelse return;
        if (!@import("../../../services/textfile/common/textFileService.zig").samePath(self.allocator, io, editor.path, marker.resource.path)) return;
        highlights.highlightRange(editor.path, editor.model.validateRange(markerRange(marker)));
    }

    pub fn selectedResource(self: *const MarkersView) ?*ResourceMarkers {
        if (self.marker_rows.items.len == 0) return null;
        if (self.selection >= self.marker_rows.items.len) return null;
        return self.marker_rows.items[self.selection].resource;
    }

    fn selectedResourceKey(self: *const MarkersView) ?[]const u8 {
        const group = self.selectedResource() orelse return null;
        return group.key;
    }

    pub fn moveSelection(self: *MarkersView, delta: isize) bool {
        if (self.marker_rows.items.len == 0) return false;
        const next = offsetClamped(self.selection, delta, self.marker_rows.items.len - 1);
        if (next == self.selection) return false;
        self.selection = next;
        self.on_did_change.fire({}) catch {};
        return true;
    }

    pub fn selectMarkerRow(self: *MarkersView, index: usize) bool {
        if (index >= self.marker_rows.items.len) return false;
        if (index == self.selection) return false;
        self.selection = index;
        self.on_did_change.fire({}) catch {};
        return true;
    }

    /// Row index of the selected marker in the flattened list, or null.
    pub fn selectedRowIndex(self: *const MarkersView) ?usize {
        if (self.marker_rows.items.len == 0) return null;
        if (self.selection >= self.marker_rows.items.len) return null;
        return self.marker_rows.items[self.selection].row_index;
    }

    pub const Thumb = struct { start: usize, length: usize };

    pub fn updateScroll(self: *MarkersView, height: usize) void {
        if (height == 0 or self.rows.items.len == 0) {
            self.scroll = 0;
            return;
        }
        const selected_row = self.selectedRowIndex() orelse {
            self.scroll = 0;
            return;
        };
        if (selected_row < self.scroll) self.scroll = selected_row;
        if (height > 0 and selected_row >= self.scroll + height) {
            self.scroll = selected_row - height + 1;
        }
        const max_scroll = self.rows.items.len -| height;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
    }

    pub fn scrollBy(self: *MarkersView, delta: isize, height: usize) void {
        const max_scroll = self.rows.items.len -| height;
        self.scroll = offsetClamped(self.scroll, delta, max_scroll);
    }

    pub fn scrollbarThumb(self: *const MarkersView, height: usize) Thumb {
        const total = self.rows.items.len;
        if (total <= height or height == 0) return .{ .start = 0, .length = height };
        const length = @max(@as(usize, 1), height * height / total);
        const max_start = height - length;
        const start = if (total - height == 0) 0 else self.scroll * max_start / (total - height);
        return .{ .start = start, .length = length };
    }

    pub fn handleKey(self: *MarkersView, event: *const ui.KeyEvent) !bool {
        const host = self.host orelse return false;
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
                host.focus_editor(host.context);
                return true;
            },
            else => return false,
        }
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

    /// The terminal editor service opens local file resources in the active group.
    pub fn openFileAtElement(self: *MarkersView, marker: *const markers.Marker, preserve_focus: bool, pinned: bool) !void {
        const host = self.host orelse return;
        if (!std.mem.eql(u8, marker.resource.scheme, "file")) return;
        try host.open_editor(host.context, marker, preserve_focus, pinned);
    }

    /// Clicking a marker row selects and previews it. Clicking a file group row
    /// selects its first marker, matching the tree's resource-row behavior.
    pub fn handleMouse(self: *MarkersView, event: *const ui.MouseEvent, rect: ui.Rect, options: RenderOptions) !bool {
        if (event.kind == .wheel) {
            const height = ui.cell.snap(rect.h) -| options.headerRows();
            const delta: isize = if (event.delta_y > 0) 3 else if (event.delta_y < 0) -3 else 0;
            self.scrollBy(delta, height);
            return true;
        }
        if (event.kind != .down and event.kind != .click) return false;
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (event.x < x or event.x >= x + width) return false;
        if (event.y < y or event.y >= y + height) return false;
        const list_top = y + options.headerRows();
        const list_height = height -| options.headerRows();
        if (event.y < list_top) return false;
        const visible_index = event.y - list_top;
        if (visible_index >= list_height) return false;
        self.updateScroll(list_height);
        const row_index = self.scroll + visible_index;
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

    pub fn render(self: *MarkersView, grid: *ui.CellGrid, rect: ui.Rect, focused: bool, options: RenderOptions) !void {
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        try self.renderDomBody(grid, x, y, width, height, focused, options);
    }

    fn bodySurface(self: *MarkersView) *domViewSurface.BodySurface {
        if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    /// Builds the header, the visible row window under a `ScrollView` and the
    /// terminal cell scrollbar as `ui` nodes, then blits the surface into the
    /// host grid. Selection and scroll state stay in this view; the DOM only
    /// replaces the cell painting.
    fn renderDomBody(
        self: *MarkersView,
        grid: *ui.CellGrid,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        options: RenderOptions,
    ) !void {
        const background = ui.Color{ .r = 30, .g = 30, .b = 33 };
        const doc = (try self.bodySurface().begin(width, height, background)) orelse return;
        const root = doc.root.?;
        const header_rows = options.headerRows();

        if (options.show_header) {
            const header = try fitText(self.allocator, "PROBLEMS", width -| 2, false);
            defer self.allocator.free(header);
            try appendCellText(doc, root, 1, 0, width -| 2, header, .{ .r = 220, .g = 220, .b = 220 }, focused, false, null);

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
                const fitted = try fitText(self.allocator, counts, counts.len, false);
                defer self.allocator.free(fitted);
                try appendCellText(doc, root, width -| counts.len -| 1, 0, counts.len, fitted, .{ .r = 170, .g = 170, .b = 170 }, false, false, background);
            }

            if (height > 1) {
                const divider = try repeatChar(self.allocator, '\u{2500}', width);
                defer self.allocator.free(divider);
                try appendCellText(doc, root, 0, 1, width, divider, .{ .r = 70, .g = 70, .b = 70 }, false, false, null);
            }
        }

        const list_height = height -| header_rows;
        if (self.markerCount() == 0) {
            const message = try fitText(self.allocator, "No problems detected", width -| 2, false);
            defer self.allocator.free(message);
            try appendCellText(doc, root, 1, header_rows, width -| 2, message, .{ .r = 150, .g = 150, .b = 150 }, false, false, background);
            try self.bodySurface().finish(grid, x, y, width, height);
            return;
        }

        self.updateScroll(list_height);
        if (list_height > 0) {
            try self.list_scroll_view.init(doc, root, .{
                .top = @floatFromInt(header_rows),
                .width = width,
                .height = list_height,
                .content_height = self.rowCount(),
                .initial_scroll = @min(self.scroll, self.rowCount()),
                .scrollbar = false,
                .background = null,
            });
            const content_width = self.list_scroll_view.viewportWidth();
            const workspace_root = if (self.host) |host| host.workspace_root(host.context) else null;
            const selected_marker = self.selectedMarker();
            const start = self.list_scroll_view.scrollTop();
            const end = @min(start + list_height, self.rowCount());
            var source = start;
            while (source < end) : (source += 1) {
                const entry = self.rowsSlice()[source];
                const selected = entry.kind == .marker and entry.marker == selected_marker;
                const row_bg = if (selected)
                    (if (focused) ui.Color{ .r = 38, .g = 79, .b = 120 } else ui.Color{ .r = 32, .g = 34, .b = 40 })
                else
                    background;
                const row_fg = if (selected) ui.Color{ .r = 240, .g = 240, .b = 240 } else ui.Color{ .r = 190, .g = 190, .b = 190 };

                const row = try doc.createElement(.div);
                try row.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = @floatFromInt(source) },
                    .width = .{ .cells = @floatFromInt(content_width) },
                    .height = .{ .cells = 1 },
                    .overflow = .hidden,
                    .background = background,
                    .pointer = .pointer,
                });
                _ = try self.list_scroll_view.contentNode().appendChild(row);

                switch (entry.kind) {
                    .resource => {
                        var label_buf: [1024]u8 = undefined;
                        const label = std.fmt.bufPrint(&label_buf, "{s} ({d})", .{
                            relativeLabel(entry.resource.path, workspace_root),
                            entry.resource.total(),
                        }) catch entry.resource.path;
                        const fitted = try fitText(self.allocator, label, content_width -| 2, false);
                        defer self.allocator.free(fitted);
                        try appendCellText(doc, row, 1, 0, content_width -| 2, fitted, .{ .r = 200, .g = 200, .b = 200 }, true, false, background);
                    },
                    .marker => {
                        const marker = entry.marker.?;
                        const indent = 3;
                        try appendCellText(doc, row, indent -| 1, 0, 2, severityGlyph(marker.severity, self.icons), severityColor(marker.severity), false, false, row_bg);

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
                        const fitted = try fitText(self.allocator, message, content_width -| indent -| 1, false);
                        defer self.allocator.free(fitted);
                        try appendCellText(doc, row, indent + 1, 0, content_width -| indent -| 1, fitted, row_fg, false, false, row_bg);
                    },
                }
            }
        }

        if (self.rowCount() > list_height and list_height > 0) {
            const thumb = self.scrollbarThumb(list_height);
            var index: usize = 0;
            while (index < list_height) : (index += 1) {
                const glyph: []const u8 = if (index >= thumb.start and index < thumb.start + thumb.length) "\u{2588}" else "\u{2502}";
                try appendCellText(doc, root, width -| 1, header_rows + index, 1, glyph, .{ .r = 108, .g = 108, .b = 108 }, false, false, null);
            }
        }

        try self.bodySurface().finish(grid, x, y, width, height);
    }
};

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

fn relativeLabel(path: []const u8, root: ?[]const u8) []const u8 {
    const base = root orelse return path;
    const trimmed = std.mem.trimEnd(u8, base, "/\\");
    if (trimmed.len == 0) return path;
    if (path.len <= trimmed.len + 1) return path;
    if (!std.mem.startsWith(u8, path, trimmed)) return path;
    if (path[trimmed.len] != '/' and path[trimmed.len] != '\\') return path;
    return path[trimmed.len + 1 ..];
}

/// Appends one positioned text run. The text node carries the paint style so
/// a selected row's color only covers the glyph cells, like the cell painter
/// this replaced. A null background lets the row fill show through.
fn appendCellText(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    text: []const u8,
    color: ui.Color,
    bold: bool,
    dim: bool,
    background: ?ui.Color,
) !void {
    if (width == 0 or text.len == 0) return;
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    const text_node = try doc.createText(text);
    try text_node.setStyle(.{ .color = color, .bold = bold, .dim = dim, .background = background });
    _ = try span.appendChild(text_node);
    _ = try parent.appendChild(span);
}

/// Port of the old `drawText` clipping: emit clusters until the next one would
/// cross `max_width`. The Problems rows never append an ellipsis.
fn fitText(allocator: Allocator, text: []const u8, max_width: usize, ellipsis: bool) ![]u8 {
    if (max_width == 0) return allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len and width < max_width) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        const cell_width = ui.dom.defaultMeasureWidth(decoded.cp);
        if (width + cell_width > max_width) break;
        try out.appendSlice(allocator, text[offset .. offset + decoded.len]);
        width += cell_width;
        offset += decoded.len;
    }
    if (ellipsis and offset < text.len and width < max_width) try out.appendSlice(allocator, "\u{2026}");
    return out.toOwnedSlice(allocator);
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
