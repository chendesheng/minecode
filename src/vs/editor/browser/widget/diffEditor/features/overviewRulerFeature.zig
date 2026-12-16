// Port of `src/vs/editor/browser/widget/diffEditor/features/overviewRulerFeature.ts`.
// Terminal adaptation: the two canvas rulers occupy one cell each and are DOM
// text/background nodes on the diff widget's retained chrome surface. Their
// half-cell marker projection reuses the editor's overview renderer. The
// viewport and its hit area share the modified scrollbar's half-row edges.
// Markers use the real model ranges converted
// to the actual vertical offsets, including the diff alignment zones.
// The scrollbar pointer gesture captures the native window, as upstream
// delegates to the editor's global scrollbar pointer monitor.
const std = @import("std");
const Allocator = std.mem.Allocator;

const view_model = @import("../diffEditorViewModel.zig");
/// Terminal defaults for `diffEditorOverview.{inserted,removed}Foreground`
/// composited over the dark editor background.
pub const inserted_foreground = [3]u8{ 55, 88, 13 };
pub const removed_foreground = [3]u8{ 158, 93, 80 };

const ui = @import("ui");
const diff_chrome = @import("../diffEditorChromeSurface.zig");
const window_dispatch = @import("../../../../../base/common/windowDispatch.zig");
const Editor = @import("../../codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ruler = @import("../../../viewParts/overviewRuler/decorationsOverviewRuler.zig");
const editor_scrollbar = @import("../../../viewParts/editorScrollbar/editorScrollbar.zig");
const TerminalScrollbar = editor_scrollbar.TerminalScrollbar;
const ScrollbarState = @import("../../../../../base/browser/ui/scrollbar/scrollbarState.zig").ScrollbarState;
const ViewEventHandler = @import("../../../../common/viewEventHandler.zig").ViewEventHandler;
const events = @import("../../../../common/viewEvents.zig");
const LineRange = @import("../../../../common/core/ranges/lineRange.zig").LineRange;
const observableModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");

pub const width: usize = 2;

pub const Markers = struct {
    original: []?ruler.Marker,
    modified: []?ruler.Marker,
};

fn disposeMarkers(_: ?*anyopaque, allocator: Allocator, value: Markers) void {
    if (value.original.len > 0) allocator.free(value.original);
    if (value.modified.len > 0) allocator.free(value.modified);
}

pub const OverviewRulerFeature = struct {
    allocator: Allocator,
    background: ?ui.Color = null,
    handler: ViewEventHandler = .{},
    markers_observable: *observableModule.ObservableValue(Markers, void),
    drag: ?struct { row: usize, state: ScrollbarState } = null,
    /// Pointer is over the viewport thumb (hover tint, upstream `.diffViewport:hover`).
    hovered: bool = false,
    height: usize = 0,
    capture_window: ?*window_dispatch.Queue = null,
    capture_host: ?CaptureHost = null,

    pub const CaptureHost = struct {
        context: *anyopaque,
        editor: *Editor,
        scrolled: *const fn (*anyopaque) void,
    };

    pub fn attachWindow(self: *OverviewRulerFeature, window: *window_dispatch.Queue, host: CaptureHost) void {
        if (self.capture_window != window or (self.capture_host != null and self.capture_host.?.editor != host.editor)) self.cancelDrag();
        self.capture_window = window;
        self.capture_host = host;
    }

    pub fn cancelDrag(self: *OverviewRulerFeature) void {
        if (self.capture_window) |window| window.releasePointer(self);
        self.drag = null;
    }

    fn captureDragStart(self: *OverviewRulerFeature) void {
        const window = self.capture_window orelse return;
        const down = window.inputContext().pointer orelse return;
        if (down.kind != .down or self.capture_host == null) return;
        if (self.drag) |*drag| {
            drag.row = down.y;
            window.capturePointer(.{ .context = self, .dispatch = capturedPointer, .cancel = cancelCapturedPointer });
        }
    }

    fn capturedPointer(context: *anyopaque, input: window_dispatch.PointerInput) bool {
        const self: *OverviewRulerFeature = @ptrCast(@alignCast(context));
        const host = self.capture_host orelse return false;
        const event: ui.MouseEvent = .{
            .kind = switch (input.kind) {
                .move => .move,
                .up => .up,
                .click => .click,
                else => return false,
            },
            .button = .left,
            .x = input.x,
            .y = input.y,
        };
        const handled = self.dispatchMouse(host.editor, &event);
        if (handled) host.scrolled(host.context);
        return handled;
    }

    fn cancelCapturedPointer(context: *anyopaque) void {
        const self: *OverviewRulerFeature = @ptrCast(@alignCast(context));
        self.cancelDrag();
    }

    pub fn init(self: *OverviewRulerFeature, allocator: Allocator, original: *Editor, modified: *Editor) !void {
        const markers = try observableModule.observableValue(Markers, void, allocator, "OverviewRulerFeature.markers", .{ .original = &.{}, .modified = &.{} }, null);
        errdefer markers.destroy();
        markers.dispose_value = disposeMarkers;
        self.* = .{ .allocator = allocator, .markers_observable = markers };
        self.handler = ViewEventHandler.init(self, .{
            .onLineMappingChanged = onMapping,
            .onZonesChanged = onZones,
            .onFlushed = onFlushed,
            .onScrollChanged = onScroll,
        });
        original.addViewEventHandler(&self.handler);
        modified.addViewEventHandler(&self.handler);
    }

    pub fn deinit(self: *OverviewRulerFeature, original: *Editor, modified: *Editor) void {
        self.cancelDrag();
        original.removeViewEventHandler(&self.handler);
        modified.removeViewEventHandler(&self.handler);
        self.markers_observable.destroy();
    }

    fn onMapping(_: *anyopaque, _: *const events.ViewLineMappingChangedEvent) bool {
        return true;
    }
    fn onZones(_: *anyopaque, _: *const events.ViewZonesChangedEvent) bool {
        return true;
    }
    fn onFlushed(_: *anyopaque, _: *const events.ViewFlushedEvent) bool {
        return true;
    }
    fn onScroll(_: *anyopaque, event: *const events.ViewScrollChangedEvent) bool {
        return event.scrollHeightChanged;
    }

    pub fn invalidate(self: *OverviewRulerFeature) void {
        self.handler.forceShouldRender();
    }

    fn appendZone(zones: *std.ArrayList(ruler.Decoration), allocator: Allocator, editor: *Editor, range: LineRange, color: [3]u8) !void {
        if (range.isEmpty() or range.startLineNumber == 0 or range.startLineNumber > editor.model.getLineCount()) return;
        const first = range.startLineNumber;
        const last = @min(range.endLineNumberExclusive - 1, editor.model.getLineCount());
        const start = editor.viewPositionOfModelPosition(.{ .lineNumber = first, .column = 1 }).lineNumber;
        const end = editor.viewPositionOfModelPosition(.{ .lineNumber = last, .column = editor.model.getLineMaxColumn(last) }).lineNumber;
        const layout = editor.viewLayout();
        // Ruler settings use one cell per unit, so absolute whitespace-aware
        // offsets become the one-based marker coordinates.
        const top: usize = @intFromFloat(layout.getVerticalOffsetForLineNumber(start, false));
        const bottom: usize = @intFromFloat(layout.getVerticalOffsetAfterLineNumber(end, false));
        try zones.append(allocator, .{ .start_line_number = top + 1, .end_line_number = @max(top + 1, bottom), .color = color, .lane = .full });
    }

    pub fn setBackground(self: *OverviewRulerFeature, background: ?ui.Color) void {
        self.background = background;
    }

    pub fn prepareRender(self: *OverviewRulerFeature, mappings: []const view_model.DiffMapping, original: *Editor, modified: *Editor, height: usize) !void {
        if (!self.handler.shouldRender() and self.height == height) return;
        var original_zones: std.ArrayList(ruler.Decoration) = .empty;
        defer original_zones.deinit(self.allocator);
        var modified_zones: std.ArrayList(ruler.Decoration) = .empty;
        defer modified_zones.deinit(self.allocator);
        for (mappings) |mapping| {
            try appendZone(&original_zones, self.allocator, original, mapping.line_range_mapping.original, removed_foreground);
            try appendZone(&modified_zones, self.allocator, modified, mapping.line_range_mapping.modified, inserted_foreground);
        }
        const left = try ruler.render(self.allocator, original_zones.items, &.{}, .{ .canvas_height = height, .outer_height = original.scrollHeight(), .hide_cursor = true });
        errdefer self.allocator.free(left);
        const right = try ruler.render(self.allocator, modified_zones.items, &.{}, .{ .canvas_height = height, .outer_height = modified.scrollHeight(), .hide_cursor = true });
        self.markers_observable.set(.{ .original = left, .modified = right }, null, null);
        self.height = height;
        self.handler.onDidRender();
    }

    fn glyph(vertical: ruler.Vertical) u21 {
        return switch (vertical) {
            .full => '█',
            .upper => '▀',
            .lower => '▄',
        };
    }

    pub fn currentMarkers(self: *const OverviewRulerFeature) Markers {
        return self.markers_observable.get();
    }

    pub fn markersObservable(self: *OverviewRulerFeature) @import("../../../../../base/common/observableInternal/base.zig").Observable(Markers) {
        return self.markers_observable.observable();
    }

    pub fn renderDom(self: *const OverviewRulerFeature, canvas: *diff_chrome.Canvas, x: usize, y: usize, modified: *Editor, removed: ui.Color, inserted: ui.Color, thumb: ui.Color) !void {
        const state = TerminalScrollbar.verticalState(modified.viewLayout());
        const halves = editor_scrollbar.thumbHalfGeometry(state, modified.textHeight());
        _ = try canvas.part("diff-overview-ruler", x, y, width, self.height);
        if (self.background) |background| try canvas.background(0, 0, width, self.height, background);
        const lanes = self.currentMarkers();
        for (0..self.height) |row| {
            const part = halves.partAt(row);
            for ([_][]?ruler.Marker{ lanes.original, lanes.modified }, [_]ui.Color{ removed, inserted }, 0..) |markers, color, lane| {
                // The diffViewport covers markers. At a half-row edge the
                // background can still show a marker in the uncovered half.
                const marker = markers[row];
                if (part == .full) {
                    try canvas.cell(lane, row, ' ', thumb, thumb, .default);
                } else if (part) |edge| {
                    const behind = if (marker != null and marker.?.vertical != edge) color else null;
                    try canvas.cell(lane, row, glyph(edge), thumb, behind, .default);
                } else {
                    try canvas.cell(lane, row, if (marker) |m| glyph(m.vertical) else ' ', color, null, .default);
                }
            }
        }
    }

    /// Pointer-down and wheel are delegated to the modified editor's vertical
    /// scrollbar state, just like the upstream diff overview root.
    pub fn dispatchMouse(self: *OverviewRulerFeature, editor: *Editor, event: *const ui.MouseEvent) bool {
        switch (event.kind) {
            .wheel => {
                _ = editor.scrollViewLines(event.delta_y);
                return true;
            },
            .down => {
                if (event.button != .left) return false;
                var state = TerminalScrollbar.verticalState(editor.viewLayout());
                if (!state.isNeeded()) return false;
                if (editor_scrollbar.thumbHalfGeometry(state, editor.textHeight()).partAt(event.y) == null) {
                    setScroll(editor, state.getDesiredScrollPositionFromOffset(@floatFromInt(event.y)));
                    state = TerminalScrollbar.verticalState(editor.viewLayout());
                }
                self.drag = .{ .row = event.y, .state = state };
                self.captureDragStart();
                return true;
            },
            .move => {
                if (self.drag) |drag| {
                    const delta = @as(f64, @floatFromInt(event.y)) - @as(f64, @floatFromInt(drag.row));
                    setScroll(editor, drag.state.getDesiredScrollPositionFromDelta(delta));
                    return true;
                }
                const state = TerminalScrollbar.verticalState(editor.viewLayout());
                self.hovered = editor_scrollbar.thumbHalfGeometry(state, editor.textHeight()).partAt(event.y) != null;
                return true;
            },
            .up, .click, .dblclick, .cancel => {
                if (self.drag != null) {
                    self.cancelDrag();
                    return true;
                }
            },
        }
        return false;
    }

    fn setScroll(editor: *Editor, desired: f64) void {
        _ = editor.setScrollTop(@intFromFloat(@max(0, desired)));
    }
};

pub fn EditorTests(comptime editor_factory: type) type {
    return struct {
        test "overviewRulerFeature: per-side markers for each change kind" {
            const allocator = std.testing.allocator;
            const diff_provider = @import("../../../../common/diff/documentDiffProvider.zig");
            const lines_original = [_][]const u8{ "a", "b", "c" };
            const lines_modified = [_][]const u8{ "a", "B", "c", "d" };
            var provider = diff_provider.LineDiffProvider.init(.advanced);
            var diff = try provider.computeDiffFromLines(allocator, &lines_original, &lines_modified, .{
                .ignoreTrimWhitespace = false,
                .io = std.testing.io,
                .maxComputationTimeMs = 0,
                .computeMoves = false,
            });
            defer diff_provider.deinitDiff(allocator, &diff);
            const original = try editor_factory.createFromText(allocator, std.testing.io, "a\nb\nc", "a.txt", 40, 8);
            defer {
                original.deinit();
                allocator.destroy(original);
            }
            const modified = try editor_factory.createFromText(allocator, std.testing.io, "a\nB\nc\nd", "b.txt", 40, 8);
            defer {
                modified.deinit();
                allocator.destroy(modified);
            }
            const mappings = try allocator.alloc(view_model.DiffMapping, diff.changes.len);
            defer allocator.free(mappings);
            for (mappings, diff.changes) |*mapping, change| mapping.* = .{ .line_range_mapping = change };
            var feature: OverviewRulerFeature = undefined;
            try feature.init(allocator, original, modified);
            defer feature.deinit(original, modified);
            try feature.prepareRender(mappings, original, modified, 8);
            var has_original = false;
            var has_modified = false;
            for (feature.currentMarkers().original) |marker| if (marker != null) {
                has_original = true;
            };
            for (feature.currentMarkers().modified) |marker| if (marker != null) {
                has_modified = true;
            };
            try std.testing.expect(has_original);
            try std.testing.expect(has_modified);
        }
    };
}
