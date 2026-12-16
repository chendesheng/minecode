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
    try std.testing.expectEqual(0, view.markerCount());
    try view.filters.toggle(.show_errors);
    try std.testing.expectEqual(2, observer.calls);
    try std.testing.expectEqual(1, view.markerCount());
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
    changes: usize = 0,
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
    fn changed(context: *anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.changes += 1;
    }
    fn root(_: *anyopaque) ?[]const u8 {
        return "/repo";
    }
    fn focus(context: *anyopaque) void {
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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });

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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });

    const down = ui.KeyEvent{ .key = .down };
    try testing.expect(try view.handleKey(&down));
    try testing.expectEqual(@as(usize, 1), host.previews);
    try testing.expectEqualStrings("two", view.selectedMarker().?.message);

    const enter = ui.KeyEvent{ .key = .enter };
    try testing.expect(try view.handleKey(&enter));
    try testing.expectEqual(@as(usize, 1), host.opens);
    try testing.expectEqual(2, host.opened_line.?);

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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });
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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });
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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });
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
    try view.attach(&service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });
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
    try view.attach(&markers_service, .{
        .context = &host,
        .selection_changed = TestHost.changed,
        .workspace_root = TestHost.root,
        .focus_editor = TestHost.focus,
    });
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
