// Adapted from the non-AI behavior of
// `src/vs/workbench/contrib/search/test/browser/searchView.test.ts`.
//
// Upstream's two cases exercise keyword suggestions from the AI search model,
// which this port omits. The message/confirmation grammar that the terminal
// view renders is covered instead.

const std = @import("std");
const view = @import("../../browser/searchView.zig");

test "Search View: result count grammar" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        results: usize,
        files: usize,
        expected: []const u8,
    }{
        .{ .results = 1, .files = 1, .expected = "1 result in 1 file" },
        .{ .results = 1, .files = 2, .expected = "1 result in 2 files" },
        .{ .results = 2, .files = 1, .expected = "2 results in 1 file" },
        .{ .results = 2, .files = 2, .expected = "2 results in 2 files" },
    };
    for (cases) |case| {
        const message = try view.buildResultCountMessage(allocator, case.results, case.files);
        defer allocator.free(message);
        try std.testing.expectEqualStrings(case.expected, message);
    }
}

test "Search View: replace-all confirmation and after messages" {
    const allocator = std.testing.allocator;
    const confirmation1 = try view.buildReplaceAllConfirmationMessage(allocator, 1, 1, "omega");
    defer allocator.free(confirmation1);
    try std.testing.expectEqualStrings("Replace 1 occurrence across 1 file with 'omega'?", confirmation1);

    const confirmation2 = try view.buildReplaceAllConfirmationMessage(allocator, 2, 1, "");
    defer allocator.free(confirmation2);
    try std.testing.expectEqualStrings("Replace 2 occurrences across 1 file?", confirmation2);

    const after1 = try view.buildAfterReplaceAllMessage(allocator, 1, 2, "omega");
    defer allocator.free(after1);
    try std.testing.expectEqualStrings("Replaced 1 occurrence across 2 files with 'omega'.", after1);

    const after2 = try view.buildAfterReplaceAllMessage(allocator, 0, 0, "");
    defer allocator.free(after2);
    try std.testing.expectEqualStrings("Replaced 0 occurrences across 0 files.", after2);
}

const ui = @import("ui");
const search = @import("../../../../services/search/common/search.zig");
const workspace_mod = @import("../../../../services/workspaces/common/workspaceContextService.zig");
const configuration_mod = @import("../../../../services/configuration/browser/configurationService.zig");
const search_configuration = @import("../../common/searchConfiguration.zig");
const terminal_view = @import("../../browser/searchViewTerminal.zig");
const searchview_css = @import("../../browser/media/searchview_css.zig");
const SearchRange = search.SearchRange;
const search_actions = @import("../../browser/searchViewTerminal.zig");

const SearchDomFixture = struct {
    var context_byte: u8 = 0;

    fn startTextSearch(_: *anyopaque, _: *const search.TextQuery) anyerror!search.ISearchJob {
        return error.NoSearchService;
    }
    fn openResults(_: *anyopaque, _: @import("../../../searchEditor/browser/searchEditor.zig").Config, _: @import("../../../searchEditor/browser/searchEditorSerialization.zig").Snapshot) anyerror!void {}
    fn openMatch(_: *anyopaque, _: []const u8, _: ?@import("../../../../../editor/common/core/range.zig").Range) anyerror!void {}
    fn highlightRange(_: *anyopaque, _: []const u8, _: ?@import("../../../../../editor/common/core/range.zig").Range) void {}
    fn readFile(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        return null;
    }
    fn extraFiles(_: *anyopaque, allocator: std.mem.Allocator) anyerror![][]u8 {
        return try allocator.alloc([]u8, 0);
    }
    fn freePaths(_: *anyopaque, allocator: std.mem.Allocator, paths: [][]u8) void {
        allocator.free(paths);
    }
    const bulk = @import("../../../../../editor/browser/services/bulkEditService.zig");
    fn applyEdits(_: *anyopaque, _: @import("../../../../../editor/common/languages.zig").WorkspaceEdit, _: bulk.IBulkEditOptions, _: bulk.EditListener) anyerror!?@import("../../../../../base/common/lifecycle.zig").IDisposable {
        return error.UnexpectedEdit;
    }
    fn hasPreview(_: *anyopaque) bool {
        return false;
    }
    fn setPreview(_: *anyopaque, _: bulk.IBulkEditPreviewHandler) anyerror!@import("../../../../../base/common/lifecycle.zig").IDisposable {
        return error.UnexpectedPreview;
    }
    fn version(_: *anyopaque, _: []const u8) ?u32 {
        return null;
    }
    fn activeSelectionText(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]u8 {
        return null;
    }
    fn confirmReplaceAll(_: *anyopaque, _: []const u8) anyerror!void {}
};

test "Search View: result body is DOM and keeps focus, hover and status link output" {
    const allocator = std.testing.allocator;
    const workspace = try workspace_mod.WorkspaceContextService.initEmpty(allocator, "search-dom-test");
    defer workspace.deinit();
    const configuration = try configuration_mod.ConfigurationService.init(allocator, std.testing.io, workspace, .{
        .defaults_json = &.{ search_configuration.defaults_json, "{\"search\":{\"showLineNumbers\":true}}" },
    });
    defer configuration.deinit();

    var query = try search.TextQuery.init(allocator, "alpha", &.{"/root"}, "", "", &.{});
    defer query.deinit();

    var copies = @import("../../../../services/workingCopy/common/workingCopyService.zig").WorkingCopyService.init(allocator);
    defer copies.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 20 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    const search_view = try terminal_view.SearchView.init(
        allocator,
        std.testing.io,
        workspace,
        configuration,
        .{ .context = &SearchDomFixture.context_byte, .start_text_search = SearchDomFixture.startTextSearch },
        .{
            .context = &SearchDomFixture.context_byte,
            .open_results = SearchDomFixture.openResults,
            .open_match = SearchDomFixture.openMatch,
            .highlight_range = SearchDomFixture.highlightRange,
            .read_file = SearchDomFixture.readFile,
            .extra_files = SearchDomFixture.extraFiles,
            .free_paths = SearchDomFixture.freePaths,
            .replace_service = .{
                .io = std.testing.io,
                .allocator = allocator,
                .bulk_edit = .{ .context = &SearchDomFixture.context_byte, .apply_fn = SearchDomFixture.applyEdits, .has_preview_handler_fn = SearchDomFixture.hasPreview, .set_preview_handler_fn = SearchDomFixture.setPreview },
                .working_copies = &copies,
                .version_context = &SearchDomFixture.context_byte,
                .model_version = SearchDomFixture.version,
            },
            .active_selection_text = SearchDomFixture.activeSelectionText,
            .confirm_replace_all = SearchDomFixture.confirmReplaceAll,
        },
    );
    defer search_view.deinit();

    search_view.model.result.setQuery(&query);
    try search_view.controller.messages.append(.{
        .text = try allocator.dupe(u8, "2 results in 1 file"),
    });

    const ranges = [_]SearchRange{SearchRange.init(0, 0, 0, 5)};
    const raw_match = try search.TextSearchMatch.init(
        allocator,
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu xi omicron",
        &ranges,
        .{ .match_lines = 1, .chars_per_line = 1000 },
    );
    var raw_file = search.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search.TextSearchMatch, 1),
    };
    raw_file.results[0] = raw_match;
    defer {
        for (raw_file.results) |*item| item.deinit();
        allocator.free(raw_file.results);
        allocator.free(raw_file.resource);
    }
    try search_view.model.result.add(&.{raw_file}, false);
    search_view.controller.viewer.refreshView();
    try std.testing.expectEqual(@as(usize, 2), search_view.rows.items.len);

    const rect = ui.Rect.fromFloats(0, 0, 60, 20);
    try search_view.layoutControls(parent, rect, rect, .{ .show_header = false });
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();

    // Structure: the body document owns the retained status and shared tree
    // row-host subtree, and the file row carries its ported CSS class.
    const body = search_view.body.element.?;
    try std.testing.expectEqual(parent, body.parent.?);
    const file_row = findNodeWithClass(body, @backingInt(searchview_css.Class.file_match)) orelse return error.ExpectedFileRow;
    // Relayout reuses the shared row host's node instead of clearing and
    // rebuilding the result body on every frame.
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    try std.testing.expectEqual(file_row, findNodeWithClass(body, @backingInt(searchview_css.Class.file_match)).?);

    // Composited frame: file label, match label and the match highlight span.
    {
        const grid = window.grid();
        const file_text = try grid.rowText(allocator, search_view.results_y);
        defer allocator.free(file_text);
        try std.testing.expect(std.mem.indexOf(u8, file_text, "a.txt") != null);
        const match_text = try grid.rowText(allocator, search_view.results_y + 1);
        defer allocator.free(match_text);
        try std.testing.expect(std.mem.indexOf(u8, match_text, "alpha") != null);
        const status_row = try grid.rowText(allocator, search_view.results_y - 1);
        defer allocator.free(status_row);
        try std.testing.expect(std.mem.indexOf(u8, status_row, "2 results in 1 file - Open in editor") != null);
        try std.testing.expect(std.mem.indexOf(u8, match_text, "1: alpha beta") != null);
        // The clipped line ends in the shared marker at the row edge.
        try std.testing.expect(std.mem.indexOf(u8, match_text, "\u{2026}") != null);
        const match_bg = ui.cell.packColor(ui.Color{ .r = 88, .g = 71, .b = 47 });
        try std.testing.expectEqual(match_bg, grid.bg[grid.index(6, search_view.results_y + 1)]);
    }

    // Hover: the row background and the action pointer come from the view's
    // existing hover tracking, not from the DOM.
    try std.testing.expect(search_view.handleMouse(&.{ .kind = .move, .x = 2, .y = search_view.results_y }));
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    {
        const grid = window.grid();
        const hover_bg = ui.cell.packColor(ui.Color{ .r = 42, .g = 42, .b = 46 });
        try std.testing.expectEqual(hover_bg, grid.bg[grid.index(2, search_view.results_y)]);
        try std.testing.expectEqual(ui.Pointer.pointer, search_view.pointerAt(58, search_view.results_y));
    }

    // Focus: the selected row uses the active-selection background and the
    // status link exposes its hit rect and pointer.
    search_view.focusResults();
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    {
        const grid = window.grid();
        const selected_bg = ui.cell.packColor(ui.Color{ .r = 55, .g = 65, .b = 80 });
        try std.testing.expectEqual(selected_bg, grid.bg[grid.index(2, search_view.results_y)]);
        try std.testing.expectEqual(@as(f64, "Open in editor".len), search_view.open_in_editor_rect.floatW());
        try std.testing.expectEqual(ui.Pointer.pointer, search_view.pointerAt(
            search_view.open_in_editor_rect.x.snap(),
            search_view.open_in_editor_rect.y.snap(),
        ));
    }
    try std.testing.expect(!search_view.controller.last_focus_input);
    search_view.onVisibilityChanged(false);
    try std.testing.expect(search_view.hovered_row == null);
    try std.testing.expect(!search_view.results_hovered);
    try std.testing.expect(search_view.controller.last_focus_input);
}

test "Search View: shared result tree expands and collapses retained rows" {
    const allocator = std.testing.allocator;
    const workspace = try workspace_mod.WorkspaceContextService.initEmpty(allocator, "search-tree-test");
    defer workspace.deinit();
    const configuration = try configuration_mod.ConfigurationService.init(allocator, std.testing.io, workspace, .{
        .defaults_json = &.{search_configuration.defaults_json},
    });
    defer configuration.deinit();

    var query = try search.TextQuery.init(allocator, "alpha", &.{"/root"}, "", "", &.{});
    defer query.deinit();

    var copies = @import("../../../../services/workingCopy/common/workingCopyService.zig").WorkingCopyService.init(allocator);
    defer copies.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 20 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    const search_view = try terminal_view.SearchView.init(
        allocator,
        std.testing.io,
        workspace,
        configuration,
        .{ .context = &SearchDomFixture.context_byte, .start_text_search = SearchDomFixture.startTextSearch },
        .{
            .context = &SearchDomFixture.context_byte,
            .open_results = SearchDomFixture.openResults,
            .open_match = SearchDomFixture.openMatch,
            .highlight_range = SearchDomFixture.highlightRange,
            .read_file = SearchDomFixture.readFile,
            .extra_files = SearchDomFixture.extraFiles,
            .free_paths = SearchDomFixture.freePaths,
            .replace_service = .{
                .io = std.testing.io,
                .allocator = allocator,
                .bulk_edit = .{ .context = &SearchDomFixture.context_byte, .apply_fn = SearchDomFixture.applyEdits, .has_preview_handler_fn = SearchDomFixture.hasPreview, .set_preview_handler_fn = SearchDomFixture.setPreview },
                .working_copies = &copies,
                .version_context = &SearchDomFixture.context_byte,
                .model_version = SearchDomFixture.version,
            },
            .active_selection_text = SearchDomFixture.activeSelectionText,
            .confirm_replace_all = SearchDomFixture.confirmReplaceAll,
        },
    );
    defer search_view.deinit();

    search_view.model.result.setQuery(&query);
    const ranges = [_]SearchRange{SearchRange.init(0, 0, 0, 5)};
    const raw_match = try search.TextSearchMatch.init(allocator, "alpha beta", &ranges, .{ .match_lines = 1, .chars_per_line = 1000 });
    var raw_file = search.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search.TextSearchMatch, 1),
    };
    raw_file.results[0] = raw_match;
    defer {
        for (raw_file.results) |*item| item.deinit();
        allocator.free(raw_file.results);
        allocator.free(raw_file.resource);
    }
    try search_view.model.result.add(&.{raw_file}, false);
    search_view.controller.viewer.refreshView();
    try std.testing.expectEqual(@as(usize, 2), search_view.rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), search_view.depths.items[0]);
    try std.testing.expectEqual(@as(usize, 1), search_view.depths.items[1]);

    const rect = ui.Rect.fromFloats(0, 0, 60, 20);
    try search_view.layoutControls(parent, rect, rect, .{ .show_header = false });
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    const body = search_view.body.element.?;
    try std.testing.expect(findNodeWithClass(body, @backingInt(searchview_css.Class.line_match)) != null);

    search_view.focusResults();
    search_view.selected = 0;
    var left = ui.KeyEvent{ .key = .left };
    try std.testing.expectEqual(search_actions.Action.handled, search_view.handleKey(&left));
    try std.testing.expectEqual(@as(usize, 1), search_view.rows.items.len);
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    try std.testing.expect(findNodeWithClass(body, @backingInt(searchview_css.Class.line_match)) == null);

    var right = ui.KeyEvent{ .key = .right };
    try std.testing.expectEqual(search_actions.Action.handled, search_view.handleKey(&right));
    try std.testing.expectEqual(@as(usize, 2), search_view.rows.items.len);
    try search_view.render(parent, rect, .{ .show_header = false });
    try window.paintFrame();
    try std.testing.expect(findNodeWithClass(body, @backingInt(searchview_css.Class.line_match)) != null);
}

test "Search Editor: release double-click opens the result and listeners are replaced" {
    const allocator = std.testing.allocator;
    const workspace = try workspace_mod.WorkspaceContextService.initEmpty(allocator, "search-editor-test");
    defer workspace.deinit();
    const configuration = try configuration_mod.ConfigurationService.init(allocator, std.testing.io, workspace, .{
        .defaults_json = &.{search_configuration.defaults_json},
    });
    defer configuration.deinit();

    const SearchEditor = @import("../../../searchEditor/browser/searchEditor.zig").SearchEditor;
    const SearchEditorInput = @import("../../../searchEditor/browser/searchEditorInput.zig").SearchEditorInput;
    const editor_browser = @import("../../../../../editor/browser/editorBrowser.zig");
    const Range = @import("../../../../../editor/common/core/range.zig").Range;
    const Position = @import("../../../../../editor/common/core/position.zig").Position;
    const query = try SearchEditor.init(
        allocator,
        std.testing.io,
        .{ .context = &SearchDomFixture.context_byte, .start_text_search = SearchDomFixture.startTextSearch },
        .{ .query = "alpha" },
        configuration,
    );
    const input = try SearchEditorInput.init(allocator, std.testing.io, "alpha", query, "  1: alpha\n  2: alpha\n", 40, 10);
    defer input.deinit();
    try query.setLocations(&.{.{ .line = 1, .path = "/root/a.txt" }});

    const Opened = struct {
        path: []const u8 = "",
        range: ?Range = null,
        fn open(context: *anyopaque, path: []const u8, range: ?Range) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.path = path;
            self.range = range;
        }
    };
    var first = Opened{};
    var second = Opened{};
    try query.registerEditorListeners(input.editor, &first, Opened.open);
    try query.registerEditorListeners(input.editor, &second, Opened.open);
    try std.testing.expectEqual(@as(usize, 1), input.editor.on_did_mouse_event.listenerCount());

    try std.testing.expect(query.go_to_location);
    try std.testing.expect(query.results != null);
    try input.editor.setCursorPosition(Position{ .lineNumber = 2, .column = 6 });
    try std.testing.expect((try query.targetAtCursor(input.editor)) != null);
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .detail = 1 };
    const target = editor_browser.MouseTarget{
        .type = .content_text,
        .position = Position{ .lineNumber = 2, .column = 6 },
    };
    try input.editor.on_did_mouse_event.fire(.{ .target = target, .event = &down });
    try std.testing.expect(!query.query_focused);

    var up = ui.MouseEvent{ .kind = .up, .button = .left, .detail = 2 };
    try input.editor.on_did_mouse_event.fire(.{ .target = target, .event = &up });
    try std.testing.expectEqualStrings("", first.path);
    try std.testing.expectEqualStrings("/root/a.txt", second.path);
    try std.testing.expectEqual(@as(usize, 2), second.range.?.startLineNumber);
    try std.testing.expectEqual(@as(usize, 2), input.editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 6), input.editor.modelCursorPosition().column);
    try std.testing.expect(up.default_prevented);
}

fn findNodeWithClass(node: *ui.Node, class_id: u16) ?*ui.Node {
    if (node.isElement() and std.mem.indexOfScalar(u16, node.classList(), class_id) != null) return node;
    var child = node.firstChild();
    while (child) |current| : (child = current.next) {
        if (findNodeWithClass(current, class_id)) |found| return found;
    }
    return null;
}
