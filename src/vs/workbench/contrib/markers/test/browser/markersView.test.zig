// Tests for the portable Problems list state. The upstream
// `markersView.test.ts` exercises the Workbench widget; this port covers the
// row/selection behavior the terminal view consumes.

const ui = @import("ui");
const std = @import("std");
const markers = @import("../../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const view_mod = @import("../../browser/markersView.zig");
const MarkersViewModel = @import("../../browser/markersTreeViewer.zig").MarkersViewModel;
const ContextKeyService = @import("../../../../../platform/contextkey/common/contextkey.zig").ContextKeyService;
const list_service = @import("../../../../../platform/list/browser/listService.zig");

test "markersView: a replacement projection keeps the applied filter until input settles" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    const resource = markers.Resource{ .scheme = "file", .path = "/a.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .message = "one", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
        .{ .message = "second", .severity = markers.MarkerSeverity.Warning, .start_line_number = 2 },
    }, null);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var queue: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    {
        var view: view_mod.MarkersView = undefined;
        try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &queue);
        defer view.deinit();
        view.setService(&service);
        const widget = &view.filter_widget;
        const start = @import("../../../../../base/common/async.zig").nowMs(std.testing.io);
        try widget.setFilterText("one");
        try widget.setFilterText("second");
        const due = widget.delayed_filter_update.at.?;
        try std.testing.expect(due >= start + 300);
        try std.testing.expect(!queue.dispatch(due - 1));
        try std.testing.expectEqualStrings("second", widget.getFilterText());
        try std.testing.expectEqual(0, widget.history.items.len);
        try view.refresh();
        view.setViewMode(.table);
        try std.testing.expectEqual(2, view.table.?.length());
        try std.testing.expect(queue.dispatch(due));
        try std.testing.expectEqual(1, widget.history.items.len);
        try std.testing.expectEqualStrings("second", widget.history.items[0]);
        try std.testing.expectEqual(1, view.table.?.length());
        try std.testing.expectEqualStrings("second", view.table.?.items[0].marker.message);
        view.setViewMode(.tree);
        try std.testing.expectEqual(1, view.markerCount());
        try widget.setFilterText("one");
        try std.testing.expect(widget.delayed_filter_update.at != null);
    }
    try std.testing.expect(!queue.dispatch(std.math.maxInt(i64)));
}

test "markersView: filter changes publish the context before the projected rows" {
    const allocator = std.testing.allocator;
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var service = MarkerService.init(allocator);
    defer service.deinit();
    try service.changeOne("owner", .{ .scheme = "file", .path = "/test.zig" }, &.{
        .{ .message = "failure", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
    }, null);
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    view.setService(&service);

    const Observer = struct {
        keys: *ContextKeyService,
        view: *view_mod.MarkersView,
        calls: usize = 0,

        fn changed(_: void, self: *@This()) !void {
            self.calls += 1;
            const visible = self.keys.interface().getContextKeyValue("problems.filter.errors").boolean;
            try std.testing.expectEqual(@as(usize, @intFromBool(visible)), self.view.markerCount());
        }
    };
    var observer = Observer{ .keys = &keys, .view = &view };
    _ = try view.on_did_change.listen(&observer, Observer.changed);
    try view.filters.set(.show_errors, false);
    try view.filters.set(.show_errors, false);
    try std.testing.expectEqual(1, observer.calls);
    try std.testing.expect(view.filter_widget.more_filters_checked);
    try std.testing.expectEqual(0, view.markerCount());
    try std.testing.expectEqual(false, keys.getValue("problemsVisibility").boolean);
    try view.filters.toggle(.show_errors);
    try std.testing.expectEqual(2, observer.calls);
    try std.testing.expect(!view.filter_widget.more_filters_checked);
    try std.testing.expectEqual(1, view.markerCount());
    try std.testing.expect(keys.getValue("problemsVisibility").boolean);
}

test "markersView: live refresh preserves selection by marker identity" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    const resource = markers.Resource{ .scheme = "file", .path = "/a.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .message = "one", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
        .{ .message = "two", .severity = markers.MarkerSeverity.Warning, .start_line_number = 2 },
    }, null);

    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    view.setService(&service);
    try std.testing.expect(view.moveSelection(1));
    try std.testing.expectEqualStrings("two", view.selectedMarker().?.message);

    try service.changeOne("owner", resource, &.{
        .{ .message = "one", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
        .{ .message = "two", .severity = markers.MarkerSeverity.Warning, .start_line_number = 2 },
        .{ .message = "three", .severity = markers.MarkerSeverity.Info, .start_line_number = 3 },
    }, null);
    try std.testing.expectEqualStrings("two", view.selectedMarker().?.message);
}

test "markersView: clearing the selected resource during a marker event is safe" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    const resource = markers.Resource{ .scheme = "file", .path = "/cleared.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .message = "first", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
        .{ .message = "second", .severity = markers.MarkerSeverity.Warning, .start_line_number = 2 },
    }, null);

    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    view.setService(&service);
    try std.testing.expect(view.moveSelection(1));
    try std.testing.expectEqualStrings("second", view.selectedMarker().?.message);

    // This is the stack from the reported segfault: the change retires and then
    // frees the resource's bucket while the view still holds the selected
    // marker pointer. `refresh` must capture the selection before the service
    // releases the retired records, and must not retain the freed pointers.
    try service.changeOne("owner", resource, &.{}, null);

    try std.testing.expectEqual(@as(usize, 0), view.markerCount());
    try std.testing.expect(view.selectedMarker() == null);
    // A later refresh must operate only on the newly-built, empty model.
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 0), view.markerCount());
}

test "markersView: rows, counts and selection" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();

    const resource = markers.Resource{ .scheme = "file", .path = "/b.zig" };
    const resource2 = markers.Resource{ .scheme = "file", .path = "/a.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .severity = markers.MarkerSeverity.Warning, .message = "warn", .start_line_number = 3 },
    }, null);
    try service.changeOne("owner", resource2, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "error", .start_line_number = 8 },
    }, null);

    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    view.setService(&service);

    try std.testing.expectEqual(@as(usize, 2), view.markerCount());
    try std.testing.expectEqual(@as(usize, 2), view.resourceCount());
    try std.testing.expectEqual(@as(usize, 4), view.rowCount());
    try std.testing.expectEqual(@as(usize, 1), view.counts.errors);
    try std.testing.expectEqual(@as(usize, 1), view.counts.warnings);
    // Error resource sorts before the warning resource.
    try std.testing.expectEqualStrings("/a.zig", view.rows.items[0].resource.path);

    try std.testing.expect(view.moveSelection(1));
    try std.testing.expectEqualStrings("warn", view.selectedMarker().?.message);
    try std.testing.expect(!view.moveSelection(1));
}

const testing = std.testing;

const editor_service = @import("../../../../services/editor/common/editorService.zig");
const editor = @import("../../../../common/editor.zig");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;

const TestHost = struct {
    active: Emitter(?*EditorInput) = .init(std.testing.allocator),
    visible: Emitter(void) = .init(std.testing.allocator),
    closed: Emitter(editor_service.IEditorCloseEvent) = .init(std.testing.allocator),
    opened_line: ?usize = null,
    previews: usize = 0,
    opens: usize = 0,
    focused: usize = 0,

    fn deinit(self: *TestHost) void {
        self.active.deinit();
        self.visible.deinit();
        self.closed.deinit();
    }

    pub fn interface(self: *TestHost) editor_service.IEditorService {
        return .{
            .context = self,
            .active_editor_pane_fn = activePane,
            .active_editor_fn = activeEditor,
            .open_editor_fn = openEditor,
            .request_open_editor = requestOpen,
            .get_editors = editors,
            .replace_editors = replaceEditors,
            .on_did_active_editor_change = &self.active,
            .on_did_visible_editors_change = &self.visible,
            .on_did_close_editor = &self.closed,
        };
    }

    fn activePane(_: *anyopaque) ?editor.IVisibleEditorPane {
        return null;
    }
    fn activeEditor(_: *anyopaque) ?*EditorInput {
        return null;
    }
    fn requestOpen(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions, _: editor_service.EditorTarget) !void {
        return error.UnexpectedRequest;
    }
    fn editors(_: *anyopaque, _: std.mem.Allocator) ![]editor_service.IEditorIdentifier {
        return &.{};
    }
    fn replaceEditors(_: *anyopaque, _: []const editor_service.EditorReplacement, _: editor.GroupIdentifier) !void {
        return error.UnexpectedReplacement;
    }
    fn openEditor(context: *anyopaque, _: []const u8, options: editor_service.OpenOptions) !void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        try std.testing.expectEqual(!options.preserve_focus, options.pinned);
        try std.testing.expect(options.reveal_if_visible);
        self.opened_line = (options.selection_model orelse return error.MissingSelection).startLineNumber;
        if (options.preserve_focus) self.previews += 1 else self.opens += 1;
    }
    fn focus(context: *anyopaque, part: @import("../../../../services/layout/browser/layoutService.zig").Parts) void {
        if (part != .editor) return;
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.focused += 1;
    }
};

test "problemsView: empty state and list rendering" {
    const allocator = testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    var host = TestHost{};
    defer host.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    const workspace = try @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService.initWithFolders(allocator, "test", &.{ "/other", "/repo" });
    defer workspace.deinit();
    var labels = @import("../../../../services/label/common/labelService.zig").LabelService{ .workspace = workspace };
    view.labels = labels.interface();
    view.workspace = workspace;
    view.setService(&service);

    try view.body.mount(parent);
    try view.render(ui.Rect.fromFloats(0, 0, 40, 10), true, .{});
    try ui_window.paintFrame();
    const empty = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(empty);
    try testing.expect(std.mem.indexOf(u8, empty, "No problems") != null);

    // Resizing rebuilds the shared row host; the header/empty overlay must be
    // raised above the new host root rather than disappearing behind it.
    try view.render(ui.Rect.fromFloats(0, 0, 20, 10), true, .{});
    try ui_window.paintFrame();
    const resized_empty = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(resized_empty);
    try testing.expect(std.mem.indexOf(u8, resized_empty, "No problems") != null);

    const resource = markers.Resource{ .scheme = "file", .path = "/repo/a.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "broken", .start_line_number = 3, .start_column = 1 },
    }, null);
    try view.render(ui.Rect.fromFloats(0, 0, 40, 10), true, .{});
    try ui_window.paintFrame();
    const header = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(header);
    try testing.expect(std.mem.indexOf(u8, header, "PROBLEMS") != null);
    const file_row = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(file_row);
    try testing.expect(std.mem.indexOf(u8, file_row, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, file_row, "repo • a.zig") != null);
    const marker_row = try ui_window.grid().rowText(allocator, 3);
    defer allocator.free(marker_row);
    try testing.expect(std.mem.indexOf(u8, marker_row, "3:1") != null);
    try testing.expect(std.mem.indexOf(u8, marker_row, "broken") != null);

    // A long message keeps its full text in the DOM and clips with the shared
    // text ellipsis at the row edge.
    try service.changeOne("owner", resource, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "a message that is longer than the narrow row", .start_line_number = 3, .start_column = 1 },
    }, null);
    try view.render(ui.Rect.fromFloats(0, 0, 16, 10), true, .{});
    try ui_window.paintFrame();
    const clipped_row = try ui_window.grid().rowText(allocator, 3);
    defer allocator.free(clipped_row);
    try testing.expect(std.mem.indexOf(u8, clipped_row, "a mess") != null);
    try testing.expect(std.mem.indexOf(u8, clipped_row, "narrow") == null);
    try testing.expect(std.mem.indexOf(u8, clipped_row, "\u{2026}") != null);
}

test "problemsView: selection previews, enter opens and escape focuses editor" {
    const allocator = testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    const resource = markers.Resource{ .scheme = "file", .path = "/repo/a.zig" };
    try service.changeOne("owner", resource, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "one", .start_line_number = 1 },
        .{ .severity = markers.MarkerSeverity.Warning, .message = "two", .start_line_number = 2 },
    }, null);

    var host = TestHost{};
    defer host.deinit();
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&service);

    const down = ui.KeyEvent{ .key = .down };
    try testing.expect(try view.handleKey(&down));
    try testing.expectEqual(@as(usize, 1), host.previews);
    try testing.expectEqualStrings("two", view.selectedMarker().?.message);

    const enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(try view.handleKey(&enter));
    try testing.expectEqual(@as(usize, 1), host.opens);
    try testing.expectEqual(2, host.opened_line.?);

    var layout = @import("../../../../browser/layout.zig").Layout.init(allocator);
    defer layout.deinit();
    var layout_api = layout.interface();
    layout_api.context = &host;
    layout_api.focus_part = TestHost.focus;
    view.layout_service = layout_api;
    const escape = ui.KeyEvent{ .key = .escape };
    try testing.expect(try view.handleKey(&escape));
    try testing.expectEqual(@as(usize, 1), host.focused);

    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    const click = ui.MouseEvent{ .kind = .down, .x = 4, .y = 3, .button = .left };
    try testing.expect(try view.handleMouse(&click, rect, .{}));
    try testing.expectEqual(@as(usize, 2), host.previews);
}

test "embedded Problems list clicks the displayed marker without a standalone header" {
    const allocator = std.testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    var host = TestHost{};
    defer host.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&service);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "first", .start_line_number = 1 },
        .{ .severity = markers.MarkerSeverity.Error, .message = "second", .start_line_number = 2 },
    }, null);
    const rect = ui.Rect.fromFloats(3, 4, 32, 4);
    try view.body.mount(parent);
    try view.render(rect, true, .{ .show_header = false });
    try ui_window.paintFrame();
    const row = try ui_window.grid().rowText(allocator, 6);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "second") != null);
    try std.testing.expect(try view.handleMouse(&.{ .kind = .down, .button = .left, .x = 10, .y = 6 }, rect, .{ .show_header = false }));
    try std.testing.expectEqualStrings("second", view.selectedMarker().?.message);
    try std.testing.expectEqual(1, host.previews);
}

test "problemsView: DOM body structure, focused header and pointer shape" {
    const allocator = testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    var host = TestHost{};
    defer host.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&service);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "broken", .start_line_number = 3, .start_column = 1 },
    }, null);

    const rect = ui.Rect.fromFloats(0, 0, 40, 10);
    try view.body.mount(parent);
    try view.render(rect, true, .{});
    try ui_window.paintFrame();

    // The body is a `ui` document: header, counts, divider and rows are DOM
    // text nodes, not cell painting.
    const doc = parent.ownerDocument();
    try testing.expectEqual(@as(usize, 40), doc.cols);
    try testing.expectEqual(@as(usize, 10), doc.rows);
    const body_text = try doc.root.?.textContentAlloc(allocator);
    defer allocator.free(body_text);
    try testing.expect(std.mem.indexOf(u8, body_text, "PROBLEMS") != null);
    try testing.expect(std.mem.indexOf(u8, body_text, "a.zig (1)") != null);
    try testing.expect(std.mem.indexOf(u8, body_text, "3:1  broken") != null);

    // Focus bolds the header text in the composited frame.
    const focused_grid = ui_window.grid();
    try testing.expect((focused_grid.attrs[focused_grid.index(1, 0)] & ui.cell.Attr.bold) != 0);
    // A list row is a pointer target through the surface hit test.
    try testing.expectEqual(ui.Pointer.pointer, (try ui_window.pointerAt(3, 2)).?);

    try view.render(rect, false, .{});
    try ui_window.paintFrame();
    const unfocused_grid = ui_window.grid();
    try testing.expect((unfocused_grid.attrs[unfocused_grid.index(1, 0)] & ui.cell.Attr.bold) == 0);
}

test "problemsView: row host reuses templates and resolves nested DOM targets" {
    const allocator = testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    var host = TestHost{};
    defer host.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 10 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&service);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "first", .start_line_number = 1 },
        .{ .severity = markers.MarkerSeverity.Warning, .message = "second", .start_line_number = 2 },
    }, null);

    const rect = ui.Rect.fromFloats(0, 0, 40, 6);
    try view.mount(parent);
    try view.render(rect, true, .{ .show_header = false });
    try ui_window.paintFrame();

    const second_row = findRowNode(parent, 2) orelse return error.TestUnexpectedResult;
    const second_surface = second_row.firstChild() orelse return error.TestUnexpectedResult;
    const second_message = messageSpan(second_row) orelse return error.TestUnexpectedResult;
    const second_text = try second_message.textContentAlloc(allocator);
    defer allocator.free(second_text);
    try testing.expect(std.mem.indexOf(u8, second_text, "second") != null);

    // A repaint driven by focus change keeps both the row node and its runs.
    try view.render(rect, false, .{ .show_header = false });
    try ui_window.paintFrame();
    try testing.expectEqual(second_row, findRowNode(parent, 2).?);
    try testing.expectEqual(second_surface, second_row.firstChild().?);
    try testing.expectEqual(second_message, messageSpan(second_row).?);

    // Refreshing markers without a row-count change reuses those nodes and
    // writes the new message into the existing text run.
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "first", .start_line_number = 1 },
        .{ .severity = markers.MarkerSeverity.Warning, .message = "changed", .start_line_number = 2 },
    }, null);
    try view.render(rect, true, .{ .show_header = false });
    try ui_window.paintFrame();
    try testing.expectEqual(second_row, findRowNode(parent, 2).?);
    try testing.expectEqual(second_message, messageSpan(second_row).?);
    const changed_text = try second_message.textContentAlloc(allocator);
    defer allocator.free(changed_text);
    try testing.expect(std.mem.indexOf(u8, changed_text, "changed") != null);

    // A mounted click hits a nested text run; the ancestor walk resolves the
    // recycled row's data-index and selects the new marker.
    try testing.expectEqualStrings("first", view.selectedMarker().?.message);
    var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 10, .y = 2 };
    _ = try ui_window.dispatchMouseAt(&click);
    try testing.expectEqualStrings("changed", view.selectedMarker().?.message);
    try testing.expectEqual(@as(usize, 1), host.previews);
    var click_first = ui.MouseEvent{ .kind = .down, .button = .left, .x = 10, .y = 1 };
    _ = try ui_window.dispatchMouseAt(&click_first);
    try testing.expectEqualStrings("first", view.selectedMarker().?.message);
    try testing.expectEqual(@as(usize, 2), host.previews);

    // A gap row has no indexed row target and leaves the selection alone.
    const selected_before_gap = view.selection;
    var gap = ui.MouseEvent{ .kind = .down, .button = .left, .x = 10, .y = 5 };
    _ = try ui_window.dispatchMouseAt(&gap);
    try testing.expectEqual(selected_before_gap, view.selection);
    try testing.expectEqual(@as(usize, 2), host.previews);

    // An indexed ancestor outside the scrollable rows must not resolve as a
    // list row, matching ListView.getItemIndexFromEventTarget.
    const outside = try parent.ownerDocument().createElement(.div);
    try outside.setAttribute("data-index", "1");
    _ = try parent.appendChild(outside);
    var outside_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 10, .y = 2, .target = outside };
    try testing.expect(!(try view.handleMouse(&outside_click, rect, .{ .show_header = false })));
    try testing.expectEqual(selected_before_gap, view.selection);

    // A focused key dispatched through the mounted body reaches the same
    // selection/preview path as the pointer without calling handleKey directly.
    var down_key = ui.KeyEvent{ .key = .down };
    try testing.expect(view.body.dispatchKey(&down_key));
    try testing.expectEqual(@as(?*ui.Node, view.body.element.?), ui_window.document().focusedElement());
    try testing.expectEqualStrings("changed", view.selectedMarker().?.message);
    try testing.expectEqual(@as(usize, 3), host.previews);
}

test "problemsView: host detach and remount rebuilds the retained row host" {
    const allocator = testing.allocator;
    var service = MarkerService.init(allocator);
    defer service.deinit();
    var host = TestHost{};
    defer host.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 8 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&service);
    try service.changeOne("owner", .{ .scheme = "file", .path = "/repo/a.zig" }, &.{
        .{ .severity = markers.MarkerSeverity.Error, .message = "survives", .start_line_number = 1 },
    }, null);

    const rect = ui.Rect.fromFloats(0, 0, 40, 8);
    try view.mount(parent);
    try view.render(rect, true, .{});
    try ui_window.paintFrame();
    try testing.expect(findRowNode(parent, 1) != null);

    // The workbench drops a panel view's body when another container is
    // activated, then mounts the same view instance again.
    view.body.deinit();
    try view.mount(parent);
    try view.render(rect, true, .{});
    try ui_window.paintFrame();
    const remounted_row = findRowNode(parent, 1) orelse return error.TestUnexpectedResult;
    try testing.expect(remounted_row.ownerDocument() == parent.ownerDocument());
    const text = try ui_window.grid().rowText(allocator, 3);
    defer allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "survives") != null);

    // A second detach leaves `ViewBody.deinit()` to drop the DOM subtree while
    // the view is deinitialized without being mounted again.
    view.body.deinit();
}

fn findRowNode(root: *ui.Node, index: usize) ?*ui.Node {
    var children = ui.dom.children(root);
    while (children.next()) |child| {
        if (!child.isElement()) continue;
        if (child.getAttribute("data-index")) |value| {
            const parsed = std.fmt.parseUnsigned(usize, value, 10) catch continue;
            if (parsed == index) return child;
        }
        if (findRowNode(child, index)) |found| return found;
    }
    return null;
}

fn messageSpan(row: *ui.Node) ?*ui.Node {
    const surface = row.firstChild() orelse return null;
    var children = ui.dom.children(surface);
    _ = children.next() orelse return null; // resource label
    _ = children.next() orelse return null; // severity glyph
    return children.next();
}

test "markersView: registers its list focus with IListService" {
    const allocator = std.testing.allocator;
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.attachList(&lists);
    view.setListFocused(true);
    try std.testing.expect(lists.lastFocusedList() != null);
    try std.testing.expect(lists.lastFocusedList().?.focus == &view.list_focus.?);
    try std.testing.expect(lists.lastFocusedList().?.focus.focused);
    view.setListFocused(false);
    try std.testing.expect(!lists.lastFocusedList().?.focus.focused);
}

test "markersView: independent focus follows selection navigation" {
    const allocator = std.testing.allocator;
    var markers_service = MarkerService.init(allocator);
    defer markers_service.deinit();
    const resource = markers.Resource{ .scheme = "file", .path = "/focus.zig" };
    try markers_service.changeOne("owner", resource, &.{
        .{ .message = "one", .severity = markers.MarkerSeverity.Error, .start_line_number = 1 },
        .{ .message = "two", .severity = markers.MarkerSeverity.Warning, .start_line_number = 2 },
        .{ .message = "three", .severity = markers.MarkerSeverity.Info, .start_line_number = 3 },
    }, null);

    var host = TestHost{};
    defer host.deinit();
    var lists = list_service.ListService.init(allocator);
    defer lists.deinit();
    var keys = ContextKeyService.init(allocator);
    defer keys.deinit();
    var view: view_mod.MarkersView = undefined;
    var window_events: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    try view.init(allocator, keys.interface(), try MarkersViewModel.bindViewMode(keys.interface()), &window_events);
    defer view.deinit();
    try view.bindEditorService(host.interface());
    view.setService(&markers_service);
    try view.attachList(&lists);
    view.setListFocused(true);
    try std.testing.expectEqual(@as(?usize, 0), view.focus_index);

    try lists.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 1), view.focus_index);
    try std.testing.expectEqual(@as(usize, 1), view.selection);

    // The focus trait is independent: when it differs from selection, moving
    // focus preserves the selection instead of following it.
    view.selection = 0;
    view.focus_index = 1;
    try lists.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 2), view.focus_index);
    try std.testing.expectEqual(@as(usize, 0), view.selection);

    lists.clearSelection();
    try std.testing.expectEqual(@as(usize, 0), lists.selectionCount());
    try std.testing.expect(!lists.hasSelectionOrFocus());
    try std.testing.expect(view.selectedMarker() == null);
    try std.testing.expect(view.focus_index == null);

    // A cleared selection is a real empty selection; moving again starts a
    // new single selection instead of resurrecting the previous row.
    try std.testing.expect(view.moveSelection(1));
    try std.testing.expect(view.selection_active);
    try std.testing.expectEqual(@as(usize, 0), view.selection);
    try std.testing.expectEqualStrings("one", view.selectedMarker().?.message);
    try std.testing.expectEqual(@as(?usize, 0), view.focus_index);
}

/// Mounted cases use the desktop factory supplied by the TUI test root.
pub fn Tests(comptime Host: type, comptime createView: anytype, comptime native: type) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Host.TerminalWorkbench, createView);
    const seedFile = fixture.seedFile;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const restoreContributions = TestWindow.restoreContributions;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    const findPanelTitleActionCell = TestWindow.findPanelTitleActionCell;
    const renderFrame = Host.renderFrame;
    const cursorCell = Host.cursorCell;
    const Allocator = std.mem.Allocator;
    const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
    const DEBUG_CONTAINER_ID = @import("../../../debug/browser/debug.contribution.zig").DEBUG_PANEL_ID;
    const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
    const markers_common = @import("../../common/markers.zig");
    const PROBLEMS_CONTAINER_ID = markers_common.Markers.MARKERS_CONTAINER_ID;
    const Range = @import("../../../../../editor/common/core/range.zig").Range;
    const languages = @import("../../../../../editor/common/languages.zig");
    const workbench_css = @import("../../../../browser/workbenchCss.zig");

    return struct {
        test "Workbench: Problems panel, status count and range highlight" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "diag.txt", "one\ntwo\nthree");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.language_extensions.enable();
            try restoreContributions(workbench);
            const service = &workbench.marker_service;

            const tab = workbench.activeTab() orelse return error.TestExpectedTab;
            var resource = markers.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{
                    .severity = markers.MarkerSeverity.Error,
                    .message = "boom",
                    .start_line_number = 2,
                    .start_column = 1,
                    .end_line_number = 2,
                    .end_column = 4,
                },
                .{ .severity = markers.MarkerSeverity.Warning, .message = "second", .start_line_number = 3, .end_line_number = 3 },
            }, null);

            try std.testing.expectEqualStrings("✖ 1 ⚠ 1", workbench.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID).?);
            const status = workbench.statusbar.main_part.model.findEntry("status.problems") orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, status.item.text(), "1") != null);

            try workbench.showProblems();
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqualStrings(PROBLEMS_CONTAINER_ID, workbench.geometry().activePanelId());
            try std.testing.expectEqual(@as(@TypeOf(workbench.focus), .panel), workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(PROBLEMS_CONTAINER_ID));
            const problems = &workbench.markers_controller.view.?;
            try std.testing.expect(problems.range_highlights.?.highlighted);
            problems.setListFocused(false);
            try std.testing.expect(!problems.list_focus.?.focused);
            try std.testing.expect(!problems.range_highlights.?.highlighted);
            problems.setListFocused(true);
            try std.testing.expect(problems.range_highlights.?.highlighted);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "PROBLEMS") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "diag.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "boom") != null);
            try std.testing.expect(workbench.markers_controller.view.?.range_highlights.?.highlighted);

            const down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(dispatchWindowKey(workbench, &down));
            try std.testing.expectEqual(@as(@TypeOf(workbench.focus), .panel), workbench.focus);
            try std.testing.expect(workbench.panel_part.hasCompositeFocus(PROBLEMS_CONTAINER_ID));
            try std.testing.expectEqual(@as(usize, 3), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(workbench.markers_controller.view.?.range_highlights.?.highlighted);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .up }));
            const enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(workbench, &enter));
            try std.testing.expectEqual(@as(usize, 2), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(!workbench.markers_controller.view.?.range_highlights.?.highlighted);

            try service.changeOne("test", resource, &.{}, null);
            try std.testing.expect(workbench.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID) == null);
        }

        test "Workbench: panel mounting creates Problems once without a window open callback" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 90, 16);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.markers_controller.view == null);
            try std.testing.expect(try wb.panel_part.openPaneCompositeWithFocus(PROBLEMS_CONTAINER_ID, false));
            const view = if (wb.markers_controller.view) |*value| value else return error.MissingProblemsView;
            const root = view.body.element orelse return error.MissingProblemsBody;
            try std.testing.expect(view.service == &wb.marker_service);
            _ = try wb.panel_part.pane.hideActiveComposite();
            try std.testing.expect(try wb.panel_part.openPaneCompositeWithFocus(PROBLEMS_CONTAINER_ID, false));
            try std.testing.expectEqual(root, wb.markers_controller.view.?.body.element.?);
        }

        test "Workbench: diagnostics outlive language activation and populate restored Problems" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 90, 16);
            defer window.deinit();
            const wb = window.workbench;
            try std.testing.expect(wb.language_extensions.features == null);
            const service = &wb.marker_service;
            const resource = markers.Resource{ .scheme = "file", .path = "/early.txt" };
            try service.changeOne("task", resource, &.{.{ .severity = markers.MarkerSeverity.Warning, .message = "early" }}, null);
            try restoreContributions(wb);
            try std.testing.expect(wb.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID) != null);
            const status = wb.statusbar.main_part.model.findEntry("status.problems") orelse return error.MissingProblems;
            try std.testing.expect(std.mem.endsWith(u8, status.item.text(), " 1"));
            try wb.showProblems();
            try std.testing.expect(wb.markers_controller.view.?.service == service);
            const before = wb.markers_controller.quickfix.services.language_features_api;
            try std.testing.expect(wb.language_extensions.editor_features == null);
            try wb.language_extensions.enable();
            try std.testing.expect(before.code_action_provider == &wb.language_extensions.features.?.code_action_provider);
            try std.testing.expect(wb.language_extensions.editor_features.?.markers == service);
            try std.testing.expectEqual(1, service.getStatistics().warnings);
            try service.changeOne("task", resource, &.{}, null);
            try std.testing.expect(wb.activity_service.getContainerBadgeDescription(PROBLEMS_CONTAINER_ID) == null);
        }

        test "Workbench: Problems view mode setting, context and title actions persist" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/settings.json", .{tmp.sub_path});
            defer allocator.free(settings_path);
            const window = try TestWindow.init(allocator, io, &.{}, 90, 16);
            defer window.deinit();
            const wb = window.workbench;
            const keys = wb.context_keys.interface();
            try wb.setUserSettingsPaths(&.{settings_path});
            wb.theme_controller.applyThemeSettings();
            try std.testing.expectEqualStrings("tree", keys.getContextKeyValue("problemsViewMode").string);

            try wb.setUserConfigurationValue(markers_common.MARKERS_VIEW_MODE_SETTING, .{ .string = "table" });
            try wb.showProblems();
            const view = &wb.markers_controller.view.?;
            try std.testing.expectEqual(markers_common.MarkersViewMode.table, view.viewMode());
            try std.testing.expectEqualStrings("table", keys.getContextKeyValue("problemsViewMode").string);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            try std.testing.expect(findPanelTitleActionCell(wb, markers_common.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID) != null);
            try std.testing.expect(findPanelTitleActionCell(wb, "workbench.action.toggleMaximizedPanel") != null);
            const tree_x = findPanelTitleActionCell(wb, markers_common.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID) orelse return error.TestUnexpectedResult;
            const tree_y = ui.cell.snap(wb.geometry().panelRect().y);
            try std.testing.expectEqual(@as(u32, 0xeb86), wb.ui_window.grid().cluster[wb.ui_window.grid().index(tree_x + 1, tree_y)]);

            try wb.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID);
            try std.testing.expectEqual(markers_common.MarkersViewMode.tree, view.viewMode());
            try std.testing.expectEqualStrings("tree", keys.getContextKeyValue("problemsViewMode").string);
            out.clearRetainingCapacity();
            try renderFrame(wb, &out.writer);
            try std.testing.expect(findPanelTitleActionCell(wb, markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID) != null);
            try std.testing.expect(findPanelTitleActionCell(wb, "workbench.action.toggleMaximizedPanel") != null);
            const table_x = findPanelTitleActionCell(wb, markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, 0xeb84), wb.ui_window.grid().cluster[wb.ui_window.grid().index(table_x + 1, tree_y)]);

            try wb.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID);
            try std.testing.expectEqual(markers_common.MarkersViewMode.table, view.viewMode());
            try std.testing.expectEqualStrings("table", keys.getContextKeyValue("problemsViewMode").string);
            const stored = wb.core.storage_api.get("memento/workbench.panel.markers", .workspace, null) orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, stored, "\"viewMode\":\"table\"") != null);
        }

        fn workbenchFrameHasText(workbench: anytype, allocator: std.mem.Allocator, needle: []const u8) !bool {
            const grid = workbench.ui_window.grid();
            for (0..grid.rows) |row| {
                const text = try grid.rowText(allocator, row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, needle) != null) return true;
            }
            return false;
        }

        fn applyProblemsInput(workbench: anytype) !void {
            const task = &workbench.markers_controller.view.?.filter_widget.delayed_filter_update;
            const due = task.at orelse return error.MissingFilterDeadline;
            for (0..256) |_| {
                if (task.at == null) return;
                _ = try workbench.window_events.dispatchChecked(due);
            }
            return error.FilterDeadlineWasNotDelivered;
        }

        test "Workbench: Problems filter toolbar opens scoped actions and returns to the query" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 110, 18);
            defer window.deinit();
            const wb = window.workbench;
            try wb.showProblems();
            const view = &wb.markers_controller.view.?;
            const widget = &view.filter_widget;
            try wb.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .text = "abc" } }));
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const doc = wb.ui_window.document();
            const input = widget.input.currentNode().?;
            const button = widget.button orelse return error.ExpectedFilterToolbar;
            try std.testing.expectEqualStrings("More Filters...", button.getAttribute("aria-label").?);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .tab }));
            try std.testing.expectEqual(button, doc.focusedElement().?);
            try std.testing.expect(!wb.context_keys.getValue("problemsFilterFocus").boolean);
            try std.testing.expect(button.hasClass(workbench_css.views.Class.focused));
            try renderFrame(wb, &out.writer);
            try std.testing.expect(cursorCell(wb) == null);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .enter }));
            const menu = wb.context_menu_service.current orelse return error.ExpectedFilterMenu;
            const items = menu.items.items;
            try std.testing.expectEqual(6, items.len);
            try std.testing.expectEqualStrings("Show Errors", items[0].label);
            try std.testing.expect(items[0].checked);
            try std.testing.expectEqualStrings("Show Warnings", items[1].label);
            try std.testing.expectEqualStrings("Show Infos", items[2].label);
            try std.testing.expectEqual(.separator, items[3].type);
            try std.testing.expectEqualStrings("Show Active File Only", items[4].label);
            try std.testing.expectEqualStrings("Show Excluded Files", items[5].label);
            try std.testing.expect(!items[4].checked and items[5].checked);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .home }));
            try std.testing.expectEqualStrings("Show Errors", menu.popup.?.focusedItem().?.label);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .enter }));
            try std.testing.expect(wb.context_menu_service.current == null);
            try std.testing.expect(!view.filters.get(.show_errors));
            try std.testing.expect(button.hasClass(workbench_css.views.Class.checked));
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = ' ' } }));
            try std.testing.expect(!wb.context_menu_service.current.?.items.items[0].checked);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .escape }));
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .backtab }));
            try std.testing.expectEqual(input, doc.focusedElement().?);
            try std.testing.expectEqualStrings("abc", widget.getFilterText());
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(input.boundingRect().x.snap() + 3, cursorCell(wb).?.col);

            const bounds = button.boundingRect();
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = bounds.x.snap() + 1, .y = bounds.y.snap() });
            try std.testing.expect(wb.context_menu_service.current != null);
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = bounds.x.snap() + 1, .y = bounds.y.snap() });
            try std.testing.expect(wb.context_menu_service.current != null);
            try chooseContextMenuItem(wb, "Show Errors");
            try std.testing.expect(view.filters.get(.show_errors));
            try std.testing.expect(!button.hasClass(workbench_css.views.Class.checked));
        }

        test "Workbench: Problems table mode renders rows and follows filter and tree switching" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            // The absolute path matches both queries. The workspace-relative
            // label and tree basename match neither, so only messages should match.
            const seeded = try seedFile(allocator, io, &tmp, "boom-sec-root/diag-table.txt", "one\ntwo\nthree");
            defer allocator.free(seeded);
            const path = try std.Io.Dir.cwd().realPathFileAlloc(io, seeded, allocator);
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 110, 18);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.language_extensions.enable();
            try restoreContributions(workbench);
            const service = &workbench.marker_service;
            const tab = workbench.activeTab() orelse return error.TestExpectedTab;
            var resource = markers.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "boom", .start_line_number = 2, .start_column = 1 },
                .{ .severity = markers.MarkerSeverity.Warning, .message = "second", .start_line_number = 3, .start_column = 1 },
            }, null);
            try workbench.showProblems();
            const view = &workbench.markers_controller.view.?;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "boom") != null);

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID);
            try std.testing.expectEqual(markers_common.MarkersViewMode.table, view.viewMode());
            try std.testing.expect(view.table != null);
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());
            try std.testing.expectEqual(@as(usize, 2), view.markerCount());
            const table_rows = view.table.?.items.ptr;
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(table_rows, view.table.?.items.ptr);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Message"));
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "diag-table.txt"));
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "boom"));
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "second"));
            const marker_view = view.view_model.get(view.selectedMarker().?) orelse return error.TestUnexpectedResult;
            marker_view.quick_fix_action.setQuickFixes(&.{"Fix"});
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "💡"));
            marker_view.quick_fix_action.setQuickFixes(&.{});
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .down }));
            try std.testing.expectEqualStrings("second", view.selectedMarker().?.message);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .up }));
            try std.testing.expectEqualStrings("boom", view.selectedMarker().?.message);

            try view.filter_widget.setFilterText("boom");
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            try std.testing.expectEqual(@as(usize, 1), view.markerCount());
            try std.testing.expect(view.selectedMarker() != null);
            try std.testing.expectEqualStrings("boom", view.selectedMarker().?.message);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "boom"));
            try std.testing.expect(!try workbenchFrameHasText(workbench, allocator, "second"));

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID);
            try std.testing.expectEqual(markers_common.MarkersViewMode.tree, view.viewMode());
            try std.testing.expectEqual(@as(usize, 1), view.markerCount());
            try std.testing.expectEqualStrings("boom", view.selectedMarker().?.message);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "boom"));
            try std.testing.expect(!try workbenchFrameHasText(workbench, allocator, "second"));
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT);
            try std.testing.expectEqualStrings("", view.filter_widget.getFilterText());
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.markerCount());
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "second"));
            try view.filter_widget.setFilterText("boom");
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 1), view.markerCount());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            try std.testing.expectEqualStrings("boom", view.table.?.items[0].marker.message);

            const keys = workbench.context_keys.interface();
            try std.testing.expect(keys.getContextKeyValue("problemsVisibility").boolean);
            try std.testing.expect(keys.getContextKeyValue("problems.filter.errors").boolean);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try std.testing.expect(view.filter_widget.hasFocus());
            try std.testing.expectEqualStrings("boom", view.filter_widget.getFilterText());
            try std.testing.expect(keys.getContextKeyValue("problemsFilterFocus").boolean);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expect(!view.filter_widget.hasFocus());
            try std.testing.expectEqualStrings("", view.filter_widget.getFilterText());
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());
            try std.testing.expect(!keys.getContextKeyValue("problemsFilterFocus").boolean);

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .text = "sec" } }));
            try std.testing.expectEqualStrings("sec", view.filter_widget.getFilterText());
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            try std.testing.expectEqualStrings("second", view.table.?.items[0].marker.message);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .backspace }));
            try std.testing.expectEqualStrings("se", view.filter_widget.getFilterText());
            const filter = view.filter_widget.input.currentNode() orelse return error.ExpectedFilterBeforePaint;
            const doc = filter.ownerDocument();
            try std.testing.expectEqual(filter, doc.focusedElement().?);
            try std.testing.expectEqual(filter, doc.text_cursor.?.owner);
            try std.testing.expectEqual(2, doc.text_cursor.?.column);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .left }));
            try std.testing.expectEqual(1, doc.text_cursor.?.column);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .end }));
            try std.testing.expectEqual(2, doc.text_cursor.?.column);
            try std.testing.expect(view.filter_widget.delayed_filter_update.at != null);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Filter: se"));
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Esc clears"));
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Showing 1 of 2"));
            try std.testing.expect(view.filter_widget.badge.hasClass(workbench_css.views.Class.badge));
            const problems = workbench.panel_part.pane.activeContainer().?;
            const caret = workbench.ui_window.textCursor() orelse return error.ExpectedFilterCursor;
            const filter_row = view.filter_widget.element.?;
            try std.testing.expect(filter_row.hasClass(workbench_css.views.Class.viewpane_filter));
            try std.testing.expectEqual(filter_row.boundingRect().x.snap() + 11, caret.col);
            try std.testing.expectEqual(filter.boundingRect().x.snap() + 2, caret.col);
            try std.testing.expectEqual(filter.boundingRect().y.snap(), caret.row);
            try std.testing.expect(filter_row.parent == problems and filter_row.contains(filter));
            try workbench.resize(48, 18);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!try workbenchFrameHasText(workbench, allocator, "Showing 1 of 2"));
            try std.testing.expectEqual(filter, doc.focusedElement().?);
            try workbench.resize(110, 18);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Showing 1 of 2"));
            try std.testing.expectEqual(filter, doc.focusedElement().?);
            try std.testing.expect(try workbench.openPanelContainer(DEBUG_CONTAINER_ID));
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(problems.parent == null);
            try std.testing.expect(!view.filter_widget.hasFocus());
            try std.testing.expect(doc.text_cursor == null or doc.text_cursor.?.owner != filter);
            try std.testing.expect(!try workbenchFrameHasText(workbench, allocator, "Filter: se"));
            // The inactive Problems filter must not consume Debug Console input.
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .text = "x" } }));
            try std.testing.expectEqualStrings("se", view.filter_widget.getFilterText());
            try workbench.showProblems();
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(filter, view.filter_widget.input.currentNode().?);
            try std.testing.expect(try workbenchFrameHasText(workbench, allocator, "Filter: se"));
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter }));
            try std.testing.expect(!view.filter_widget.hasFocus());
            try std.testing.expectEqual(view.body.element, doc.focusedElement());
            try std.testing.expectEqualStrings("se", view.filter_widget.getFilterText());

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT);
            try std.testing.expectEqualStrings("", view.filter_widget.getFilterText());
            try applyProblemsInput(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID);
            try std.testing.expect(!view.filters.get(.show_errors));
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            try std.testing.expectEqualStrings("second", view.table.?.items[0].marker.message);
            try std.testing.expect(!keys.getContextKeyValue("problems.filter.errors").boolean);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID);
            try std.testing.expect(view.filters.get(.show_errors));
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());

            const external = markers.Resource{ .scheme = "file", .path = "/elsewhere.ts" };
            try service.changeOne("test", external, &.{
                .{ .severity = markers.MarkerSeverity.Warning, .message = "external", .start_line_number = 1, .start_column = 1 },
            }, null);
            try std.testing.expectEqual(@as(usize, 3), view.table.?.length());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID);
            try std.testing.expect(view.filters.get(.active_file));
            try std.testing.expect(keys.getContextKeyValue("problems.filter.activeFile").boolean);
            try std.testing.expectEqual(@as(usize, 2), view.table.?.length());
            for (view.table.?.items) |item| try std.testing.expect(!std.mem.eql(u8, item.marker.message, "external"));
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID);
            try std.testing.expect(!view.filters.get(.active_file));
            try std.testing.expect(!keys.getContextKeyValue("problems.filter.activeFile").boolean);
            try std.testing.expectEqual(@as(usize, 3), view.table.?.length());

            const settings_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/settings.json", .{tmp.sub_path});
            defer allocator.free(settings_path);
            try workbench.setUserSettingsPaths(&.{settings_path});
            var exclude_value = try std.json.parseFromSlice(std.json.Value, allocator, "{\"**/diag-table.txt\":true}", .{});
            defer exclude_value.deinit();
            try workbench.setUserConfigurationValue("files.exclude", exclude_value.value);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try std.testing.expect(view.filters.get(.excluded_files));
            try std.testing.expect(keys.getContextKeyValue("problems.filter.excludedFiles").boolean);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            var sibling_rule = try std.json.parseFromSlice(std.json.Value, allocator, "{\"**/diag-table.txt\":{\"when\":\"$(basename).ts\"}}", .{});
            defer sibling_rule.deinit();
            try workbench.setUserConfigurationValue("files.exclude", sibling_rule.value);
            try std.testing.expectEqual(3, view.table.?.length());
            const sibling = try seedFile(allocator, io, &tmp, "boom-sec-root/diag-table.ts", "");
            defer allocator.free(sibling);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try std.testing.expectEqual(1, view.table.?.length());
            // Change the setting while the existing view is filtered.
            try workbench.setUserConfigurationValue("files.exclude", null);
            try std.testing.expectEqual(@as(usize, 3), view.table.?.length());
            try workbench.setUserConfigurationValue("files.exclude", exclude_value.value);
            try std.testing.expectEqual(@as(usize, 1), view.table.?.length());
            try std.testing.expectEqualStrings("external", view.table.?.items[0].marker.message);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try std.testing.expect(!view.filters.get(.excluded_files));
            try std.testing.expectEqual(@as(usize, 3), view.table.?.length());

            var ctrl_f = ui.KeyEvent{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_f));
            try std.testing.expect(view.filter_widget.hasFocus());
            try std.testing.expect(keys.getContextKeyValue("problemsFilterFocus").boolean);
            try std.testing.expectEqual(.none, view.filter_widget.badge.style().display.?);
            var ctrl_down = ui.KeyEvent{ .key = .down, .mods = .{ .ctrl = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &ctrl_down));
            try std.testing.expect(!view.filter_widget.hasFocus());

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 3), view.markerCount());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 2), view.markerCount());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 2), view.markerCount());
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 1), view.markerCount());
            try std.testing.expectEqualStrings("external", view.markerRows()[0].marker.message);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID);
            try std.testing.expectEqual(@as(usize, 3), view.markerCount());

            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .text = "boom" } }));
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter }));
            try std.testing.expectEqual(@as(usize, 3), view.filter_widget.history.items.len);
            try std.testing.expectEqualStrings("sec", view.filter_widget.history.items[0]);
            try std.testing.expectEqualStrings("se", view.filter_widget.history.items[1]);
            try std.testing.expectEqualStrings("boom", view.filter_widget.history.items[2]);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT);
            try std.testing.expectEqualStrings("", view.filter_widget.getFilterText());
            try std.testing.expectEqual(@as(usize, 3), view.filter_widget.history.items.len);
            try workbench.commands.execute(markers_common.Markers.MARKERS_VIEW_FOCUS_FILTER);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .up }));
            try std.testing.expectEqualStrings("boom", view.filter_widget.getFilterText());
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .up }));
            try std.testing.expectEqualStrings("se", view.filter_widget.getFilterText());
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .down }));
            try std.testing.expectEqualStrings("boom", view.filter_widget.getFilterText());
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .down }));
            try std.testing.expectEqualStrings("", view.filter_widget.getFilterText());
            try std.testing.expectEqual(@as(usize, 3), view.filter_widget.history.items.len);
        }

        test "Workbench: Problems follows active editor events and excludes a same-path virtual resource" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = try seedFile(allocator, io, &tmp, "first.txt", "first");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "second.txt", "second");
            defer allocator.free(second);
            const window = try TestWindow.init(allocator, io, &.{first}, 100, 18);
            defer window.deinit();
            const wb = window.workbench;
            try wb.showProblems();
            const view = &wb.markers_controller.view.?;
            try view.filters.set(.active_file, true);
            const uri = wb.activeTab().?.editor.model.uri();
            var resource = try markers.Resource.fromUri(allocator, uri);
            defer resource.deinit(allocator);
            var other = resource;
            other.scheme = "virtual";
            for ([_]markers.Resource{ resource, other }) |target| {
                try wb.marker_service.changeOne("test", target, &.{
                    .{ .severity = markers.MarkerSeverity.Error, .message = target.scheme, .start_line_number = 1, .start_column = 1 },
                }, null);
            }
            try std.testing.expectEqual(1, view.markerCount());
            try std.testing.expectEqualStrings("file", view.markerRows()[0].marker.message);
            try wb.openPath(second);
            try std.testing.expectEqual(0, view.markerCount());
            try wb.commands.execute("workbench.action.previousEditorInGroup");
            try std.testing.expectEqual(1, view.markerCount());
            try std.testing.expectEqualStrings("file", view.markerRows()[0].marker.message);
        }

        test "Workbench: Problems quick fixes wait for the selected model" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "later #1.txt", .data = "first" });
            const path = try tmp.dir.realPathFileAlloc(io, "later #1.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 100, 16);
            defer window.deinit();
            const wb = window.workbench;
            const resource = markers.Resource{ .scheme = "file", .path = path };
            try wb.marker_service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "early", .start_line_number = 1, .start_column = 1 },
            }, null);
            try wb.showProblems();
            const view = &wb.markers_controller.view.?;
            const row = view.view_model.get(view.selectedMarker().?).?;
            try std.testing.expect(row.model_listener != null);
            try wb.language_extensions.enable();
            try std.testing.expect(row.model_listener != null);
            const other = try seedFile(a, io, &tmp, "other.txt", "other");
            defer a.free(other);
            try wb.openPath(other);
            try std.testing.expect(row.model_listener != null);
            try wb.openPath(path);
            try std.testing.expect(row.model_listener == null);
            try std.testing.expect(row.action_set != null);
        }

        test "Workbench: Problems quick fixes cancel on marker removal and disposal" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "quickfix.txt", "one\ntwo\nthree");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
            const wb = window.workbench;
            defer window.deinit();
            try wb.language_extensions.enable();
            const service = &wb.marker_service;
            const tab = wb.activeTab() orelse return error.TestExpectedTab;
            var resource = markers.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "boom", .source = "test", .code = "TEST_CODE", .start_line_number = 2, .start_column = 1, .end_line_number = 2, .end_column = 4 },
                .{ .severity = markers.MarkerSeverity.Error, .message = "next", .start_line_number = 3, .start_column = 1, .end_line_number = 3, .end_column = 4 },
            }, null);

            const Disposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
            const Provider = struct {
                calls: usize = 0,
                cancellations: usize = 0,
                token: CancellationToken = .None,

                fn provide(_: *anyopaque, _: Allocator, _: ITextModel, _: Range, _: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
                    return error.UnexpectedSynchronousRequest;
                }

                fn request(context: *anyopaque, _: Allocator, _: ITextModel, _: Range, options: languages.CodeActionContext, token: CancellationToken, _: languages.CodeActionCallback) !?Disposable {
                    if (options.diagnostics == null) return null;
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    self.token = token;
                    return Disposable.from(@This(), self, cancel);
                }

                fn cancel(self: *@This()) void {
                    if (self.token.isCancellationRequested()) self.cancellations += 1;
                }
            };
            var provider: Provider = .{};
            const registration = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = Provider.provide, .request_code_actions = Provider.request, .provided_kinds = &.{"quickfix"} });
            defer registration.dispose();
            try wb.showProblems();
            try std.testing.expectEqual(1, provider.calls);
            try service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "replacement", .start_line_number = 3, .start_column = 1, .end_line_number = 3, .end_column = 4 },
            }, null);
            try std.testing.expectEqual(1, provider.cancellations);
            try std.testing.expectEqual(2, provider.calls);
            const view = &wb.markers_controller.view.?;
            view.view_model.remove(view.selectedMarker().?);
            try std.testing.expectEqual(2, provider.cancellations);
        }

        test "Workbench: Problems quick fixes discover, list and apply" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "quickfix.txt", "one\ntwo\nthree");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 16);
            const wb = window.workbench;
            defer window.deinit();
            try wb.language_extensions.enable();
            const service = &wb.marker_service;
            const tab = wb.activeTab() orelse return error.TestExpectedTab;
            var resource = markers.Resource.fromUri(allocator, tab.editor.model.uri()) catch return error.TestUnexpectedResult;
            defer resource.deinit(allocator);
            try service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "boom", .source = "test", .code = "TEST_CODE", .start_line_number = 2, .start_column = 1, .end_line_number = 2, .end_column = 4 },
            }, null);

            const Provider = struct {
                calls: usize = 0,
                runs: usize = 0,
                saw_diagnostics: bool = false,
                fn provide(context: *anyopaque, arena: Allocator, model: ITextModel, _: Range, action_context: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (action_context.only == null or !std.mem.eql(u8, action_context.only.?, "quickfix")) return .{};
                    self.calls += 1;
                    self.saw_diagnostics = action_context.diagnostics != null and action_context.diagnostics.?.array.items.len > 0;
                    const edits = try arena.dupe(languages.WorkspaceResourceEdit, &.{.{ .text = .{
                        .resource = model.uri(),
                        .range = Range.init(2, 1, 2, 4),
                        .text = "fixed",
                    } }});
                    return .{ .actions = try arena.dupe(languages.CodeAction, &.{
                        .{ .title = "Fix boom", .kind = "quickfix", .is_preferred = true, .edit = .{ .edits = edits } },
                        .{ .title = "Run fix command", .kind = "quickfix", .command = .{ .id = "test.quickFixRun", .title = "Run fix command" } },
                    }) };
                }
                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.runs += 1;
                }
            };
            var provider: Provider = .{};
            try wb.commands.registerCommand(.{ .id = "test.quickFixRun", .context = &provider, .run = Provider.run }, .{ .id = "test.quickFixRun", .title = "Run quick fix" }, .{ .show_in_palette = false });
            defer wb.commands.unregister("test.quickFixRun");
            const registration = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = Provider.provide, .provided_kinds = &.{"quickfix"} });
            defer registration.dispose();

            try wb.showProblems();
            const view = &wb.markers_controller.view.?;
            const marker = view.selectedMarker() orelse return error.TestExpectedMarker;
            try std.testing.expectEqualStrings("boom", marker.message);
            try std.testing.expectEqual(@as(usize, 1), provider.calls);
            try std.testing.expect(provider.saw_diagnostics);
            const quick_fix = &view.view_model.get(marker).?.quick_fix_action;
            try std.testing.expect(quick_fix.enabled);
            try std.testing.expect(quick_fix.auto_fixable);
            try std.testing.expectEqual(@as(usize, 2), quick_fix.quick_fixes.len);

            try wb.commands.execute(markers_common.Markers.MARKER_SHOW_QUICK_FIX);
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            var fix_index: ?usize = null;
            var command_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item != .item) continue;
                if (std.mem.eql(u8, item.item.label, "Fix boom")) fix_index = index;
                if (std.mem.eql(u8, item.item.label, "Run fix command")) command_index = index;
            }
            picker.setActiveIndex(fix_index orelse return error.TestExpectedFixAction);
            picker.accept();
            for (0..16) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            const line = try tab.editor.model.getLineContent(2);
            defer line.deinit();
            try std.testing.expectEqualStrings("fixed", line.items);

            try wb.commands.execute(markers_common.Markers.MARKER_SHOW_QUICK_FIX);
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.label, "Run fix command")) command_index = index;
            }
            picker.setActiveIndex(command_index orelse return error.TestExpectedFixCommand);
            picker.accept();
            try std.testing.expectEqual(@as(usize, 1), provider.runs);

            // A picker can remain visible during a diagnostics refresh. Even if
            // the replacement offers the same commands, the old pick is stale.
            try wb.commands.execute(markers_common.Markers.MARKER_SHOW_QUICK_FIX);
            picker.setActiveIndex(command_index.?);
            try service.changeOne("test", resource, &.{
                .{ .severity = markers.MarkerSeverity.Error, .message = "changed", .start_line_number = 1, .start_column = 1, .end_line_number = 1, .end_column = 2 },
            }, null);
            picker.accept();
            try std.testing.expectEqual(1, provider.runs);
        }

        test "Workbench: Problems view mode persists across a fresh window reload" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const workspace_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/workspace.vscdb", .{tmp.sub_path});
            defer allocator.free(workspace_path);
            const options: fixture.WorkbenchOptions = .{ .workspace_storage_path = workspace_path };
            {
                const window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 16, options, null);
                defer window.deinit();
                const wb = window.workbench;
                try wb.showProblems();
                try std.testing.expectEqual(markers_common.MarkersViewMode.tree, wb.markers_controller.view.?.viewMode());
                try wb.commands.execute(markers_common.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID);
                try std.testing.expectEqual(markers_common.MarkersViewMode.table, wb.markers_controller.view.?.viewMode());
                try wb.markers_controller.view.?.restoreFilter("boom");
                const filters = &wb.markers_controller.view.?.filters;
                try filters.set(.show_errors, false);
                try filters.set(.show_warnings, true);
                try filters.set(.show_infos, false);
                try filters.set(.active_file, true);
                try filters.set(.excluded_files, true);
                try wb.markers_controller.view.?.filter_widget.addToHistory("boom");
                try wb.markers_controller.view.?.filter_widget.addToHistory("second");
            }
            {
                const window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 16, options, null);
                defer window.deinit();
                const wb = window.workbench;
                try wb.showProblems();
                try std.testing.expectEqual(markers_common.MarkersViewMode.table, wb.markers_controller.view.?.viewMode());
                try std.testing.expectEqualStrings("boom", wb.markers_controller.view.?.filter_widget.getFilterText());
                try std.testing.expect(!wb.markers_controller.view.?.filters.get(.show_errors));
                try std.testing.expect(wb.markers_controller.view.?.filters.get(.show_warnings));
                try std.testing.expect(!wb.markers_controller.view.?.filters.get(.show_infos));
                try std.testing.expect(wb.markers_controller.view.?.filters.get(.active_file));
                try std.testing.expect(wb.markers_controller.view.?.filters.get(.excluded_files));
                try std.testing.expectEqual(@as(usize, 2), wb.markers_controller.view.?.filter_widget.history.items.len);
                try std.testing.expectEqualStrings("boom", wb.markers_controller.view.?.filter_widget.history.items[0]);
                try std.testing.expectEqualStrings("second", wb.markers_controller.view.?.filter_widget.history.items[1]);
                const keys = wb.context_keys.interface();
                try std.testing.expectEqualStrings("table", keys.getContextKeyValue("problemsViewMode").string);
            }
        }
    };
}
