// Adapted from the non-AI behavior of
// `src/vs/workbench/contrib/search/test/browser/searchView.test.ts`.
//
// Upstream's two cases exercise keyword suggestions from the AI search model,
// which this port omits. The message/confirmation grammar that the terminal
// view renders is covered instead.

const std = @import("std");
const view_mod = @import("../../browser/searchView.zig");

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
        const message = try view_mod.buildResultCountMessage(allocator, case.results, case.files);
        defer allocator.free(message);
        try std.testing.expectEqualStrings(case.expected, message);
    }
}

test "Search View: replace-all confirmation and after messages" {
    const allocator = std.testing.allocator;
    const confirmation1 = try view_mod.buildReplaceAllConfirmationMessage(allocator, 1, 1, "omega");
    defer allocator.free(confirmation1);
    try std.testing.expectEqualStrings("Replace 1 occurrence across 1 file with 'omega'?", confirmation1);

    const confirmation2 = try view_mod.buildReplaceAllConfirmationMessage(allocator, 2, 1, "");
    defer allocator.free(confirmation2);
    try std.testing.expectEqualStrings("Replace 2 occurrences across 1 file?", confirmation2);

    const after1 = try view_mod.buildAfterReplaceAllMessage(allocator, 1, 2, "omega");
    defer allocator.free(after1);
    try std.testing.expectEqualStrings("Replaced 1 occurrence across 2 files with 'omega'.", after1);

    const after2 = try view_mod.buildAfterReplaceAllMessage(allocator, 0, 0, "");
    defer allocator.free(after2);
    try std.testing.expectEqualStrings("Replaced 0 occurrences across 0 files.", after2);
}

const ui = @import("ui");
const search_mod = @import("../../../../services/search/common/search.zig");
const workspace_mod = @import("../../../../services/workspaces/common/workspaceContextService.zig");
const configuration_mod = @import("../../../../services/configuration/browser/configurationService.zig");
const search_configuration = @import("../../common/searchConfiguration.zig");
const terminal_view = @import("../../browser/searchViewTerminal.zig");
const searchview_css = @import("../../browser/media/searchview_css.zig");
const SearchRange = search_mod.SearchRange;
const search_actions = @import("../../browser/searchViewTerminal.zig");

const SearchDomFixture = struct {
    var context_byte: u8 = 0;

    fn startTextSearch(_: *anyopaque, _: *const search_mod.TextQuery) anyerror!search_mod.ISearchJob {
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

    var query = try search_mod.TextQuery.init(allocator, "alpha", &.{"/root"}, "", "", &.{});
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
    try search_view.controller.messages.append(allocator, .{
        .text = try allocator.dupe(u8, "2 results in 1 file"),
    });

    const ranges = [_]SearchRange{SearchRange.init(0, 0, 0, 5)};
    const raw_match = try search_mod.TextSearchMatch.init(
        allocator,
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu xi omicron",
        &ranges,
        .{ .match_lines = 1, .chars_per_line = 1000 },
    );
    var raw_file = search_mod.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search_mod.TextSearchMatch, 1),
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

    var query = try search_mod.TextQuery.init(allocator, "alpha", &.{"/root"}, "", "", &.{});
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
    const raw_match = try search_mod.TextSearchMatch.init(allocator, "alpha beta", &ranges, .{ .match_lines = 1, .chars_per_line = 1000 });
    var raw_file = search_mod.SearchFileResult{
        .allocator = allocator,
        .resource = try allocator.dupe(u8, "/root/a.txt"),
        .results = try allocator.alloc(search_mod.TextSearchMatch, 1),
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
        configuration.interface(),
    );
    const input = try SearchEditorInput.init(allocator, std.testing.io, query, "  1: alpha\n  2: alpha\n", 40, 10);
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

/// Mounted cases use the desktop factory supplied by the TUI test root.
pub fn Tests(comptime Host: type, comptime createView: anytype, comptime native: type) type {
    const fixture = @import("../../../../test/browser/workbenchTestServices.zig");
    const TestWindow = fixture.TestWindow(Host.TerminalWorkbench, createView);
    const seedFile = fixture.seedFile;
    const waitForSearch = native.waitForSearch;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const renderFrame = Host.renderFrame;
    const search_widget_mod = @import("../../browser/searchWidget.zig");

    return struct {
        test "Workbench: Search Replace binding follows view focus and removal" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "search-replace.json",
                \\[{"key":"ctrl+shift+r","command":"-search.action.toggleReplace"}]
            );
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebarFromWorkspace();
            try std.testing.expect(try wb.showActivityById("search"));
            const view = wb.search_window.view.?;
            const ctrl_r = ui.KeyEvent{ .key = .{ .char = 'r' }, .mods = .{ .ctrl = true } };
            const shifted = ui.KeyEvent{ .key = .{ .char = 'r' }, .mods = .{ .ctrl = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &ctrl_r));
            try std.testing.expect(view.widget.replace_visible);
            try std.testing.expectEqual(.replace, view.widget.focus_field);
            try std.testing.expectEqual(view.widget.replace.currentNode().?, wb.ui_window.document().focusedElement().?);
            try std.testing.expect(!wb.quick_access.isOpen());
            try wb.setKeybindingsPaths(&.{path});
            _ = dispatchWindowKey(wb, &shifted);
            try std.testing.expect(view.widget.replace_visible);
            try wb.setKeybindingsPaths(&.{});
            try std.testing.expect(dispatchWindowKey(wb, &shifted));
            try std.testing.expect(!view.widget.replace_visible);
            try std.testing.expectEqual(.search, view.widget.focus_field);
        }

        test "Workbench: Search options use the scoped action IDs and user overrides" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "search-options.json",
                \\[
                \\  {"key":"alt+c","command":"-toggleSearchCaseSensitive"},
                \\  {"key":"alt+w","command":"toggleSearchCaseSensitive","when":"searchViewletFocus"}
                \\]
            );
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebarFromWorkspace();
            try std.testing.expect(try wb.showActivityById("search"));
            const view = wb.search_window.view.?;
            const alt_c = ui.KeyEvent{ .key = .{ .char = 'c' }, .mods = .{ .alt = true } };
            const alt_w = ui.KeyEvent{ .key = .{ .char = 'w' }, .mods = .{ .alt = true } };
            const toggle = view.widget.controls[@backingInt(search_widget_mod.Control.match_case)].?;
            try std.testing.expect(dispatchWindowKey(wb, &alt_c));
            try std.testing.expect(view.widget.match_case);
            try std.testing.expectEqual(view.widget.colors.option_active, toggle.style().background.?);
            var frame = std.Io.Writer.Allocating.init(allocator);
            defer frame.deinit();
            try renderFrame(wb, &frame.writer);
            try std.testing.expectEqual(toggle, view.widget.controls[@backingInt(search_widget_mod.Control.match_case)].?);
            try wb.setKeybindingsPaths(&.{path});
            _ = dispatchWindowKey(wb, &alt_c);
            try std.testing.expect(view.widget.match_case);
            try std.testing.expect(dispatchWindowKey(wb, &alt_w));
            try std.testing.expect(!view.widget.match_case);
            try std.testing.expect(!view.widget.whole_word);
            try wb.setKeybindingsPaths(&.{});
            try std.testing.expect(dispatchWindowKey(wb, &alt_w));
            try std.testing.expect(view.widget.whole_word);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'r' }, .mods = .{ .alt = true } }));
            try std.testing.expect(view.widget.regex);
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'p' }, .mods = .{ .alt = true } }));
            try std.testing.expect(view.widget.preserve_case);
            try std.testing.expect(!wb.quick_access.isOpen());
            try std.testing.expect(try wb.showActivityById("explorer"));
            try std.testing.expect(dispatchWindowKey(wb, &.{ .key = .{ .char = 'p' }, .mods = .{ .alt = true } }));
            try std.testing.expect(wb.quick_access.isOpen());
        }

        test "Workbench: Search respects shortcut removals before mount and on reload" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "search-keybindings.json",
                \\[{"key":"alt+d","command":"-workbench.action.search.toggleQueryDetails"}]
            );
            defer allocator.free(path);

            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setKeybindingsPaths(&.{path});
            try wb.initSidebarFromWorkspace();
            try std.testing.expect(try wb.showActivityById("search"));
            const view = wb.search_window.view.?;
            const toggle = ui.KeyEvent{ .key = .{ .char = 'd' }, .mods = .{ .alt = true } };
            try std.testing.expect(!view.widget.details_visible);
            _ = dispatchWindowKey(wb, &toggle);
            try std.testing.expect(!view.widget.details_visible);

            try wb.setKeybindingsPaths(&.{});
            try std.testing.expect(dispatchWindowKey(wb, &toggle));
            try std.testing.expect(view.widget.details_visible);
            try wb.setKeybindingsPaths(&.{path});
            _ = dispatchWindowKey(wb, &toggle);
            try std.testing.expect(view.widget.details_visible);
        }

        test "Workbench: switching sidebar composites retains the Search form and results" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebarFromWorkspace();
            try std.testing.expect(try wb.showActivityById("search"));
            const search = wb.search_window.view.?;
            const container = wb.sidebar_part.pane.activeContainer().?;
            const form = search.widget.element.?;
            const results = search.body.element.?;
            try std.testing.expectEqual(container, form.parent.?);
            try std.testing.expectEqual(container, results.parent.?);
            try std.testing.expect(try wb.showActivityById("explorer"));
            try std.testing.expect(container.parent == null);
            try std.testing.expectEqual(container, form.parent.?);
            try std.testing.expectEqual(container, results.parent.?);
            try std.testing.expect(try wb.showActivityById("search"));
            try std.testing.expectEqual(container, wb.sidebar_part.pane.activeContainer().?);
            try std.testing.expectEqual(form, search.widget.element.?);
            try std.testing.expectEqual(results, search.body.element.?);
        }

        test "Search palette actions open the named view after the activity bar changes" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 20);
            defer window.deinit();
            const workbench = window.workbench;
            const views_mod = @import("../../../../services/views/common/viewsService.zig");
            const SearchView = @import("../../browser/searchViewTerminal.zig").SearchView;
            const views = try workbench.instantiation.invokeFunction(struct {
                fn get(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !views_mod.IViewsService {
                    return (try accessor.get(views_mod.views_service_id)).*;
                }
            }.get, .{});
            try workbench.initSidebarFromWorkspace();
            try std.testing.expect(views.getViewWithId(SearchView) == null);
            try std.testing.expect(try workbench.showActivityById("search"));
            try workbench.activity_bar_part.removeActivity("explorer");
            try std.testing.expectEqualStrings("search", workbench.activity_bar_part.activityAtVisibleIndex(0).?.id);
            try std.testing.expect(workbench.search_window.view != null);

            try std.testing.expect(try workbench.showActivityById("scm"));
            try std.testing.expect(views.getActiveViewWithId(SearchView) == null);
            try workbench.commands.execute("toggleSearchCaseSensitive");
            try std.testing.expect(!workbench.search_window.view.?.widget.match_case);
            try workbench.commands.execute("search.action.focusNextSearchResult");
            try std.testing.expectEqualStrings("search", workbench.activity_bar_part.active_id.?);
            try std.testing.expectEqual(workbench.search_window.view.?, views.getActiveViewWithId(SearchView).?);
            try workbench.commands.execute("toggleSearchCaseSensitive");
            try std.testing.expect(workbench.search_window.view.?.widget.match_case);
            try workbench.commands.execute("search.action.viewAsTree");
            try std.testing.expectEqual(.tree, workbench.search_window.view.?.controller.view_mode);
        }

        // Exercise the same deadlines and native worker wakeups as an idle window.
        test "Workbench: workspace search streams results and opens a match" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "search_me.txt", "alpha beta\ngamma alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.layout.setSize(.sidebar, 28);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.model.result.count());
            try std.testing.expectEqualStrings("2", workbench.activity_service.getContainerBadgeDescription("search").?);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const rendered = out.written();
            try std.testing.expect(std.mem.indexOf(u8, rendered, "SEARCH") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "alpha") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "2 results in 1 file") != null);

            // Clearing the model frees its nodes synchronously. The result event must
            // detach the borrowed terminal rows before another widget callback can
            // inspect their IDs to update the title actions.
            try std.testing.expect(view.rows.items.len > 0);
            view.model.result.clear();
            try std.testing.expectEqual(@as(usize, 0), view.rows.items.len);
            try std.testing.expectEqual(@as(usize, 0), view.depths.items.len);
            try std.testing.expect(!view.hasExpandedResults());
            try std.testing.expect(workbench.activity_service.getContainerBadgeDescription("search") == null);

            // Refill, then exercise the original clear-input path with live results.
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.model.result.count());
            view.controller.clearResults(true);
            try std.testing.expectEqual(@as(usize, 0), view.rows.items.len);
            try std.testing.expect(workbench.activity_service.getContainerBadgeDescription("search") == null);
        }

        test "Workbench: opening a search match selects its range" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "open_me.txt", "alpha beta\ngamma alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expect(view.rows.items.len > 0);

            var match_row: ?usize = null;
            for (view.rows.items, 0..) |row, index| {
                switch (row) {
                    .match => {
                        match_row = index;
                        break;
                    },
                    else => {},
                }
            }
            view.selected = match_row.?;
            view.results_focused = true;
            const enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expectEqual(@as(@TypeOf(view.handleKey(&enter)), .handled), view.handleKey(&enter));
            const tab = workbench.activeTab().?;
            const selections = try tab.editor.getSelections();
            defer allocator.free(selections);
            try std.testing.expectEqual(@as(usize, 1), selections.len);
            try std.testing.expectEqual(@as(usize, 1), selections[0].startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), selections[0].startColumn);
            try std.testing.expectEqual(@as(usize, 1), selections[0].endLineNumber);
            try std.testing.expectEqual(@as(usize, 6), selections[0].endColumn);
        }

        test "Workbench: opening a search result from another file does not restart the query" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const first = try seedFile(allocator, io, &tmp, "first.txt", "alpha beta\n");
            defer allocator.free(first);
            const second = try seedFile(allocator, io, &tmp, "second.txt", "gamma alpha\n");
            defer allocator.free(second);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const second_resource = try std.fs.path.join(allocator, &.{ root, "second.txt" });
            defer allocator.free(second_resource);

            const workbench_window = try TestWindow.init(allocator, io, &.{first}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.model.result.count());

            var second_row: ?usize = null;
            for (view.rows.items, 0..) |row, index| {
                switch (row) {
                    .match => |match| {
                        if (std.mem.eql(u8, match.parent_file.path, second_resource)) {
                            second_row = index;
                            break;
                        }
                    },
                    else => {},
                }
            }
            try std.testing.expect(second_row != null);
            view.selected = second_row.?;
            view.results_focused = true;
            const enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expectEqual(@as(@TypeOf(view.handleKey(&enter)), .handled), view.handleKey(&enter));

            // Navigating to the match leaves the current search intact.
            _ = workbench.window_events.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io) + 600);
            try std.testing.expect(!view.model.isSearching());
            try std.testing.expectEqual(@as(usize, 2), view.model.result.count());
        }

        test "Workbench: an inactive result model updates only its file and can regain matches" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "one.txt", "alpha");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "two.txt", "alpha");
            defer allocator.free(b);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{ a, b }, 80, 20);
            defer window.deinit();
            const w = window.workbench;
            try w.initSidebar(root);
            try w.findInFiles();
            const view = w.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(w);
            try std.testing.expectEqual(2, view.matchCount());
            const files = try view.model.result.matches(allocator);
            defer allocator.free(files);
            const editor = (@import("../../../../services/editor/browser/editorService.zig").EditorService{ .part = w.part }).findOpenFileTab(io, a).?.editor;
            const edited = if (files[0].model == editor.model) files[0] else files[1];
            const other = if (edited == files[0]) files[1] else files[0];
            const original_match = other.matches()[0];
            try std.testing.expect(edited.model == editor.model);
            if (w.activeTab().?.editor == editor) try w.commands.execute("workbench.action.nextEditorInGroup");
            try std.testing.expect(w.activeTab().?.editor != editor);
            try editor.applyTextEdits(&.{.{ .range = .init(1, 1, 1, 6), .text = "beta" }}, &.{});
            const deadline = edited.scheduler.at orelse return error.MissingFileMatchUpdate;
            while (w.window_events.nextTimeout(deadline - 1, 1) == 0) _ = w.window_events.dispatch(deadline - 1);
            try std.testing.expectEqual(2, view.matchCount());
            while (w.window_events.nextTimeout(deadline, 1) == 0) _ = w.window_events.dispatch(deadline);
            try std.testing.expectEqual(1, view.matchCount());
            try editor.applyTextEdits(&.{.{ .range = .init(1, 1, 1, 5), .text = "alpha alpha" }}, &.{});
            const second_deadline = edited.scheduler.at.?;
            while (w.window_events.nextTimeout(second_deadline, 1) == 0) _ = w.window_events.dispatch(second_deadline);
            try std.testing.expectEqual(3, view.matchCount());
            try std.testing.expect(other.matches()[0] == original_match);
            try std.testing.expect(!view.model.isSearching());
        }

        test "Workbench: search chevron and replace all confirmation update an open editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "replace_me.txt", "alpha beta\ngamma alpha\n");
            defer allocator.free(path);
            const closed_path = try seedFile(allocator, io, &tmp, "closed.txt", "alpha\n");
            defer allocator.free(closed_path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const x = view.last_rect.x.snap();
            const y = view.last_rect.y.snap() + view.header_rows;
            const control = view.widget.controlRect(.toggle_replace).?;
            const down = ui.MouseEvent{
                .kind = .down,
                .button = .left,
                .x = x + control.x.snap(),
                .y = y + control.y.snap(),
            };
            try std.testing.expect(!view.widget.replace_visible);
            try dispatchWindowPointer(workbench, down);
            try std.testing.expect(view.widget.replace_visible);
            try view.widget.setValue(.search, "alpha");
            try view.widget.setValue(.replace, "omega");
            view.model.setReplaceString("omega") catch {};
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 3), view.model.result.count());
            try renderFrame(workbench, &out.writer);
            const replace_all = view.widget.controlRect(.replace_all).?;
            const click = ui.MouseEvent{
                .kind = .down,
                .button = .left,
                .x = x + replace_all.x.snap(),
                .y = y + replace_all.y.snap(),
            };
            try dispatchWindowPointer(workbench, click);
            try std.testing.expect(view.replace_confirmation != null);
            try std.testing.expectEqual(@as(usize, 3), view.matchCount());
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(escape.default_prevented);
            try std.testing.expect(view.replace_confirmation == null);
            view.focus();
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter, .mods = .{ .alt = true, .ctrl = true } }));
            try std.testing.expect(view.replace_confirmation != null);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expect(view.replace_confirmation == null);
            try dispatchWindowPointer(workbench, click);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(view.controller.pending_replace != null);
            const deadline = @import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io) + 5000;
            while (view.controller.pending_replace != null and @import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io));
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(view.controller.pending_replace == null);
            var bytes: [64]u8 = undefined;
            try std.testing.expectEqualStrings("omega\n", try tmp.dir.readFile(io, "closed.txt", &bytes));
            try std.testing.expectEqualStrings("omega beta\ngamma omega\n", try tmp.dir.readFile(io, "replace_me.txt", &bytes));

            const tab = workbench.activeTab().?;
            var content = try tab.editor.model.getValue(null, false);
            defer content.deinit();
            try std.testing.expect(std.mem.indexOf(u8, content.items, "omega beta") != null);
            try std.testing.expect(std.mem.indexOf(u8, content.items, "gamma omega") != null);
        }

        test "Workbench: excludes gear toggles excluded and ignored files" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "visible.txt", "alpha\n");
            defer allocator.free(path);
            const ignored = try seedFile(allocator, io, &tmp, "ignored.txt", "alpha\n");
            defer allocator.free(ignored);
            const ignore_file = try seedFile(allocator, io, &tmp, ".gitignore", "ignored.txt\n");
            defer allocator.free(ignore_file);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 1), view.model.result.count());

            view.widget.setDetailsVisible(true);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const gear = view.widget.controlRect(.use_excludes).?;
            const x = view.last_rect.x.snap() + gear.x.snap();
            const y = view.last_rect.y.snap() + view.header_rows + gear.y.snap();
            const checked_bg = view.widget.colors.option_active;
            const presented = workbench.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(checked_bg), presented.bg[presented.index(x, y)]);
            try std.testing.expect(view.widget.use_excludes);

            // The pointer rests on the button while the user clicks it, so the
            // checked state has to stay visible under the hover rule (upstream sets
            // the active background inline, which a :hover rule does not override).
            const move = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
            try dispatchWindowPointer(workbench, move);
            try renderFrame(workbench, &out.writer);
            const hovered = workbench.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(checked_bg), hovered.bg[hovered.index(x, y)]);

            const click = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
            try dispatchWindowPointer(workbench, click);
            try std.testing.expect(!view.widget.use_excludes);
            try renderFrame(workbench, &out.writer);
            const unchecked = workbench.ui_window.grid();
            try std.testing.expect(unchecked.bg[unchecked.index(x, y)] != ui.cell.packColor(checked_bg));
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.model.result.count());

            try dispatchWindowPointer(workbench, click);
            try std.testing.expect(view.widget.use_excludes);
            try renderFrame(workbench, &out.writer);
            try waitForSearch(workbench);
            const checked_again = workbench.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(checked_bg), checked_again.bg[checked_again.index(x, y)]);
            try std.testing.expectEqual(@as(usize, 1), view.model.result.count());
        }

        test "Workbench: search shows no-results and honors showLineNumbers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "settings_search.txt", "prefix alpha beta\n");
            defer allocator.free(path);
            var settings_file = try tmp.dir.createFile(io, "search-settings.json", .{});
            try settings_file.writeStreamingAll(io, "{\"search.showLineNumbers\": true}");
            settings_file.close(io);
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_dir_len = try tmp.dir.realPath(io, &settings_buffer);
            const settings_path = try std.fs.path.join(allocator, &.{ settings_buffer[0..settings_dir_len], "search-settings.json" });
            defer allocator.free(settings_path);

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.layout.setSize(.sidebar, 28);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;

            try view.widget.setValue(.search, "zzz-not-found");
            try view.startSearch();
            try waitForSearch(workbench);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "No results found") != null);

            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            var rendered: std.Io.Writer.Allocating = .init(allocator);
            defer rendered.deinit();
            try renderFrame(workbench, &rendered.writer);
            const grid = workbench.ui_window.grid();
            const y = view.last_rect.y.snap() + view.results_y + 1;
            const row = try grid.rowText(allocator, y);
            defer allocator.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "1: prefix alpha beta") != null);
            const col = view.last_rect.x.snap() + @import("../../browser/searchResultsView.zig").matchIndentCells(1) + 3;
            const before = y * grid.cols + col;
            const match = before + "prefix ".len;
            const after = match + "alpha ".len;
            try std.testing.expectEqual(grid.fg[before], grid.fg[after]);
            try std.testing.expectEqual(grid.bg[before], grid.bg[after]);
            try std.testing.expect(grid.bg[before] != grid.bg[match]);
        }

        test "Workbench: typing a search query restarts results without stale collapse keys" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "typed_search.txt", "test tester testing\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;

            for ([_][]const u8{ "t", "te", "tes", "test" }) |query| {
                try view.widget.setValue(.search, query);
                const deadline = view.controller.debounce_at orelse return error.MissingSearchDebounce;
                try std.testing.expectEqual(deadline, view.model.delivery.timer.at.?);
                _ = workbench.window_events.dispatch(deadline - 1);
                try std.testing.expect(!view.model.isSearching());
                try waitForSearch(workbench);
            }

            var saw_file = false;
            var saw_match = false;
            for (view.rows.items, view.depths.items) |row, depth| {
                switch (row) {
                    .file => {
                        saw_file = true;
                        // List mode places files at the root; only tree mode nests them.
                        try std.testing.expectEqual(@as(usize, 0), depth);
                    },
                    .match => {
                        saw_match = true;
                        try std.testing.expectEqual(@as(usize, 1), depth);
                    },
                    else => {},
                }
            }
            try std.testing.expect(saw_file);
            try std.testing.expect(saw_match);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "test") != null);
        }

        test "Workbench: wheel scrolls search results without moving the selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var paths: std.ArrayList([]const u8) = .empty;
            defer {
                for (paths.items) |path| allocator.free(path);
                paths.deinit(allocator);
            }
            for (0..14) |index| {
                var name_buffer: [48]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "scroll_{d}.txt", .{index});
                const path = try seedFile(allocator, io, &tmp, name, "alpha\n");
                try paths.append(allocator, path);
            }
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, paths.items, 80, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(view.rows.items.len > view.visible_rows);

            const selected_before = view.selected;
            const scroll_before = view.scroll;
            const x = view.last_rect.x.snap() + 2;
            const y = view.last_rect.y.snap() + view.results_y + 1;
            const wheel = ui.MouseEvent{ .kind = .wheel, .x = x, .y = y, .delta_y = 1 };
            try dispatchWindowPointer(workbench, wheel);
            try std.testing.expect(view.scroll > scroll_before);
            try std.testing.expectEqual(selected_before, view.selected);

            var after: std.Io.Writer.Allocating = .init(allocator);
            defer after.deinit();
            try renderFrame(workbench, &after.writer);
            try std.testing.expect(view.scroll > scroll_before);
        }

        test "Workbench: search input focus follows presses, not hover" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "search_focus.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 16);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            view.focusReplace();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(view.panel_focused);
            try std.testing.expectEqual(search_widget_mod.Field.replace, view.widget.focus_field);
            try std.testing.expect(!view.widget.search.focused);
            try std.testing.expect(view.widget.replace.focused);

            // Idle mode-1003 motion over the search row is hover only: the replace
            // field keeps the caret and panel focus does not change.
            const x = view.last_rect.x.snap() + 2;
            const y = view.last_rect.y.snap() + view.header_rows + view.widget.layout.search_y;
            const hover = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
            try dispatchWindowPointer(workbench, hover);
            try std.testing.expect(view.panel_focused);
            try std.testing.expectEqual(search_widget_mod.Field.replace, view.widget.focus_field);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!view.widget.search.focused);
            try std.testing.expect(view.widget.replace.focused);

            // A press does move focus and the caret.
            const down = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try dispatchWindowPointer(workbench, down);
            try std.testing.expectEqual(search_widget_mod.Field.search, view.widget.focus_field);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(view.widget.search.focused);
            try std.testing.expect(!view.widget.replace.focused);

            // Leaving the side bar clears the visual focus as well as the controller
            // flag, so the caret does not keep looking focused behind the editor.
            workbench.focusEditor();
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!view.panel_focused);
            try std.testing.expect(!view.widget.search.focused);
            try std.testing.expect(!view.widget.replace.focused);
        }

        test "Workbench: search guides, preview ellipses and the Open in editor link" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = "prefix words before a significant amount of extra context alpha and more trailing words after the match alpha";
            const path = try seedFile(allocator, io, &tmp, "preview.txt", source);
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            try workbench.layout.setSize(.sidebar, 45);
            pumpSidebarForTests(workbench);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expectEqual(@as(usize, 2), view.matchCount());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const x = view.last_rect.x.snap();
            const y = view.last_rect.y.snap() + view.results_y + 1;
            const end = view.last_rect.right().snap();
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(x, y)]);
            const snippet = try grid.rowText(allocator, y);
            defer allocator.free(snippet);
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, snippet, "…"));
            try std.testing.expect(std.mem.indexOf(u8, snippet, "alpha") != null);

            const move = ui.MouseEvent{ .kind = .move, .x = x + 4, .y = y };
            try dispatchWindowPointer(workbench, move);
            try renderFrame(workbench, &out.writer);
            const hovered = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '│'), hovered.cluster[hovered.index(x, y)]);
            try std.testing.expect(hovered.cluster[hovered.index(end - 2, y)] != '│');

            const link = view.open_in_editor_rect;
            try std.testing.expectEqual(@as(f64, "Open in editor".len), link.floatW());
            const link_x = link.x.snap();
            const link_y = link.y.snap();
            const status = try hovered.rowText(allocator, link_y);
            defer allocator.free(status);
            try std.testing.expect(std.mem.indexOf(u8, status, "2 results in 1 file - Open in editor") != null);
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = link_x, .y = link_y });
            try std.testing.expectEqual(ui.Pointer.pointer, workbench.ui_window.pointer);
            try std.testing.expect(view.open_in_editor_hovered);
            try renderFrame(workbench, &out.writer);
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = link_x, .y = workbench.rows - 1 });
            try std.testing.expect(!view.open_in_editor_hovered);
            const after_hover = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, ' '), after_hover.cluster[after_hover.index(x, y)]);

            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = link_x, .y = link_y });
            const snapshot = workbench.activeTab().?;
            try std.testing.expectEqualStrings("Search: alpha", snapshot.input.getName());
            try std.testing.expect(snapshot.editor.read_only);
            var contents = try snapshot.editor.model.getValue(null, false);
            defer contents.deinit();
            const expected = try std.fmt.allocPrint(allocator, "2 results - 1 file\n\npreview.txt:\n  1: {s}\n", .{source});
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, contents.items);
            const decorations = try snapshot.editor.model.getAllDecorations(0, false);
            defer allocator.free(decorations);
            var match_line = try snapshot.editor.model.getLineContent(4);
            defer match_line.deinit();
            var matches: usize = 0;
            for (decorations) |decoration| {
                if (decoration.range.startLineNumber == 4 and
                    decoration.range.endColumn - decoration.range.startColumn == "alpha".len)
                {
                    const range = decoration.range;
                    try std.testing.expectEqualStrings("alpha", match_line.items[range.startColumn - 1 .. range.endColumn - 1]);
                    matches += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 2), matches);
        }

        test "Workbench: search aligns nested guides and keeps the link inline at the result limit" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "nested/results.txt", "alpha one\nalpha two\nalpha three\n");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json",
                \\{"search.maxResults":2,"workbench.activityBar.location":"top"}
            );
            defer allocator.free(settings);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            try workbench.layout.setSize(.sidebar, 45);
            pumpSidebarForTests(workbench);
            const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,half,center,round,outside,radius\x1b\\").?;
            workbench.setCellBorderCapabilities(caps);
            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            view.commandViewAsTree(true);
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expect(view.model.limitHit());
            try std.testing.expectEqual(@as(usize, 2), view.matchCount());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const x = view.last_rect.x.snap();
            const y = view.last_rect.y.snap() + view.results_y;
            const grid = workbench.ui_window.grid();
            const status = try grid.rowText(allocator, y - 1);
            defer allocator.free(status);
            try std.testing.expect(std.mem.indexOf(u8, status, "2 results in 1 file - Open in editor") != null);

            // The file is the folder's child, and the match is the file's child.
            const folder_col = x;
            const file_col = x + 2;
            try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(folder_col, y)]);
            try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(file_col, y + 1)]);
            const move = ui.MouseEvent{ .kind = .move, .x = x + 5, .y = y + 2 };
            try dispatchWindowPointer(workbench, move);
            try renderFrame(workbench, &out.writer);
            const hovered = workbench.ui_window.grid();
            try std.testing.expect(hovered.borderSetAt(folder_col, y + 1).strokeAt(ui.cell_border.Segment.v_top) != null);
            try std.testing.expect(hovered.borderSetAt(folder_col, y + 2).strokeAt(ui.cell_border.Segment.v_top) != null);
            try std.testing.expect(hovered.borderSetAt(file_col, y + 2).strokeAt(ui.cell_border.Segment.v_top) != null);
            try std.testing.expect(hovered.borderSetAt(file_col + 1, y + 2).strokeAt(ui.cell_border.Segment.v_top) == null);
        }

        test "Search title actions follow query and tree events before painting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const window = try TestWindow.init(allocator, io, &.{}, 60, 15);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root_buffer[0..root_len]);
            try std.testing.expect(try wb.showActivityById("search"));
            const view = wb.search_window.view.?;
            const commands = @import("../../common/constants.zig").SearchCommandIds;
            const pane = &wb.sidebar_part.pane;
            try std.testing.expectEqualStrings(commands.refresh_search_results, pane.primary_actions.items[0].id);
            try std.testing.expect(!pane.primary_actions.items[0].enabled);
            try view.widget.setValue(.search, "alpha");
            try std.testing.expect(pane.primary_actions.items[0].enabled);
            view.commandViewAsTree(true);
            try std.testing.expectEqualStrings(commands.view_as_list, pane.primary_actions.items[2].id);
            view.commandClear();
            try std.testing.expect(!pane.primary_actions.items[0].enabled);
        }
    };
}
