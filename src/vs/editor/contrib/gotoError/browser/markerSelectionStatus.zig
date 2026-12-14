// Port of src/vs/editor/contrib/gotoError/browser/markerSelectionStatus.ts.
// The native editor may attach or replace the marker service after creation.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerChangeEvent = @import("../../../../platform/markers/common/markerService.zig").MarkerChangeEvent;
const ranges = @import("../../../common/core/range.zig");

pub const MarkerSelectionStatus = struct {
    pub const ID = "editor.contrib.markerSelectionStatus";
    editor: *Editor,
    selection: Subscription,
    model: Subscription,
    service: Subscription,
    marker: ?Subscription = null,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .selection = try editor.on_did_change_cursor_selection.listenSignal(self, update), .model = undefined, .service = undefined };
        errdefer self.selection.dispose();
        self.model = try editor.on_did_change_model.listenSignal(self, update);
        errdefer self.model.dispose();
        self.service = try editor.on_did_change_marker_service.listenSignal(self, bind);
        errdefer self.service.dispose();
        errdefer if (self.marker) |sub| sub.dispose();
        try self.bind();
        return self;
    }

    fn bind(self: *@This()) !void {
        if (self.marker) |sub| sub.dispose();
        self.marker = null;
        if (self.editor.marker_service) |service| self.marker = try service.on_marker_changed.listenDisposable(self, changed);
        try self.update();
    }

    fn changed(event: MarkerChangeEvent, self: *@This()) !void {
        const model = self.editor.getModel() orelse return;
        var arena = std.heap.ArenaAllocator.init(self.editor.allocator);
        defer arena.deinit();
        const resource = try markers.Resource.fromUri(arena.allocator(), model.uri());
        const key = try resource.key(arena.allocator());
        for (event.resources) |uri| if (std.mem.eql(u8, key, uri)) return self.update();
    }

    fn set(self: *@This(), value: bool) void {
        if (self.editor.selection_has_diagnostics == value) return;
        self.editor.selection_has_diagnostics = value;
        self.editor.on_did_change_selection_diagnostics.fire(value) catch {};
    }

    fn update(self: *@This()) !void {
        const model = self.editor.getModel() orelse return self.set(false);
        const service = self.editor.marker_service orelse return self.set(false);
        const selection = self.editor.getSelection();
        const range = ranges.Range.fromPositions(selection.getStartPosition(), selection.getEndPosition());
        const a = self.editor.allocator;
        var resource = try markers.Resource.fromUri(a, model.uri());
        defer resource.deinit(a);
        const severity = markers.MarkerSeverity;
        const items = try service.read(a, .{ .resource = resource, .severities = severity.Error | severity.Warning | severity.Info });
        defer a.free(items);
        for (items) |item| {
            const marker = ranges.Range.init(item.start_line_number, item.start_column, item.end_line_number, item.end_column);
            if (ranges.areIntersecting(&marker, &range)) return self.set(true);
        }
        self.set(false);
    }

    pub fn dispose(self: *@This()) void {
        self.set(false);
        if (self.marker) |sub| sub.dispose();
        self.selection.dispose();
        self.model.dispose();
        self.service.dispose();
        self.editor.allocator.destroy(self);
    }
};
