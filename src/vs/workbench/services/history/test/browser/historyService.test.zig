// Adapted editor-history cases for the TUI quick-open history subset.

const std = @import("std");
const history = @import("../../browser/historyService.zig");
const editor = @import("../../../../common/editor.zig");
const text_editor = @import("../../../../browser/parts/editor/textEditor.zig");
const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;

test "historyService: save listener follows storage and service lifetime" {
    const StorageService = @import("../../../../../platform/storage/common/storage.zig").StorageService;
    const first = try StorageService.init(std.testing.allocator);
    defer first.deinit();
    const second = try StorageService.init(std.testing.allocator);
    defer second.deinit();
    const before = first.interface().on_will_save_state.listenerCount();
    const other = second.interface().on_will_save_state.listenerCount();
    {
        var service = history.HistoryService.init(std.testing.allocator);
        defer service.deinit();
        try service.setStorageService(first.interface());
        try std.testing.expectEqual(before + 1, first.interface().on_will_save_state.listenerCount());
        try service.setStorageService(second.interface());
        try std.testing.expectEqual(before, first.interface().on_will_save_state.listenerCount());
        try std.testing.expectEqual(other + 1, second.interface().on_will_save_state.listenerCount());
    }
    try std.testing.expectEqual(other, second.interface().on_will_save_state.listenerCount());
}

test "historyService: most recent first and deduplicated" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();

    try service.add("/a");
    try service.add("/b");
    try service.add("/a");
    try std.testing.expectEqual(@as(usize, 2), service.getHistory().len);
    try std.testing.expectEqualStrings("/a", service.getHistory()[0]);
    try std.testing.expectEqualStrings("/b", service.getHistory()[1]);
}

test "historyService: caps the history and supports removal" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    service.max = 2;

    try service.add("/a");
    try service.add("/b");
    try service.add("/c");
    try std.testing.expectEqual(@as(usize, 2), service.getHistory().len);
    try std.testing.expectEqualStrings("/c", service.getHistory()[0]);

    service.remove("/c");
    try std.testing.expectEqual(@as(usize, 1), service.getHistory().len);
    try std.testing.expectEqualStrings("/b", service.getHistory()[0]);
}

fn selection(allocator: std.mem.Allocator, line: usize) !editor.IEditorPaneSelection {
    const snapshot = try text_editor.TextEditorPaneSelection.create(allocator, Selection.init(line, 1, line, 1));
    return snapshot.interface();
}

test "historyService: navigation stacks filter and scope entries" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();

    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 1), 1, .USER);
    try service.recordNavigation(1, "/b", try selection(std.testing.allocator, 2), 1, .NAVIGATION);

    const back = service.goBack(.DEFAULT, .NONE, 1, "/b").?;
    try std.testing.expectEqualStrings("/a", back.path);
    const forward = service.goForward(.DEFAULT, .NONE, 1, "/a").?;
    try std.testing.expectEqualStrings("/b", forward.path);

    try std.testing.expect(service.goBack(.DEFAULT, .NAVIGATION, 1, "/b") == null);
    try std.testing.expect(service.goBack(.DEFAULT, .EDITS, 1, "/b") == null);
}

test "historyService: group and editor scoped stacks are independent" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();

    // The configured scope decides which stack records and navigates.
    service.setNavigationScope(.EDITOR_GROUP);
    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 1), 1, .USER);
    try service.recordNavigation(1, "/a2", try selection(std.testing.allocator, 2), 1, .USER);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 3), 1, .USER);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 4), 1, .USER);

    const group_back = service.goBack(.EDITOR_GROUP, .NONE, 1, "/a2").?;
    try std.testing.expectEqualStrings("/a", group_back.path);

    service.setNavigationScope(.EDITOR);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 3), 1, .USER);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 4), 1, .USER);
    const editor_back = service.goBack(.EDITOR, .NONE, 2, "/b").?;
    try std.testing.expectEqualStrings("/b", editor_back.path);
}

test "historyService: changing the navigation scope starts fresh stacks" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();

    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 1), 1, .USER);
    try service.recordNavigation(1, "/b", try selection(std.testing.allocator, 2), 1, .USER);
    try std.testing.expect(service.goBack(.DEFAULT, .NONE, 1, "/b") != null);

    service.setNavigationScope(.EDITOR_GROUP);
    try std.testing.expect(service.goBack(.DEFAULT, .NONE, 1, "/b") == null);
    try std.testing.expect(service.goBack(.EDITOR_GROUP, .NONE, 1, "/b") == null);

    service.setNavigationScope(.DEFAULT);
    try std.testing.expect(service.goBack(.DEFAULT, .NONE, 1, "/b") == null);
}

test "historyService: editor scoped stacks are per editor" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    service.setNavigationScope(.EDITOR);

    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 1), 1, .USER);
    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 2), 1, .USER);
    try service.recordNavigation(1, "/b", try selection(std.testing.allocator, 3), 1, .USER);

    const back = service.goBack(.EDITOR, .NONE, 1, "/a").?;
    try std.testing.expectEqualStrings("/a", back.path);
    // The /b stack only has its initial entry.
    try std.testing.expect(service.goBack(.EDITOR, .NONE, 1, "/b") == null);
}

test "loadHistory keeps opened editors first and appends stored files in saved MRU order" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    service.max = 4;
    try service.add("/open");
    try service.loadHistory(&.{ "/b", "/open", "/a", "/b", "/c", "/overflow" });
    const entries = service.getHistory();
    try std.testing.expectEqual(4, entries.len);
    for (entries, [_][]const u8{ "/open", "/b", "/a", "/c" }) |actual, expected| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    try service.add(service.getHistory()[2]);
    try std.testing.expectEqualStrings("/a", service.getHistory()[0]);
}

test "historyService: history.entries is workspace-scoped storage" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const storage_mod = @import("../../../../../platform/storage/common/storage.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..length];
    const first_db = try std.fs.path.join(allocator, &.{ root, "first.vscdb" });
    defer allocator.free(first_db);
    const second_db = try std.fs.path.join(allocator, &.{ root, "second.vscdb" });
    defer allocator.free(second_db);

    {
        const storage = try storage_mod.StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachWorkspaceStorage(io, first_db);
        var service = history.HistoryService.init(allocator);
        defer service.deinit();
        try service.setStorageService(storage.interface());
        try service.add("/first/a.zig");
        try service.add("/first/b.zig");
        try storage.flush(.shutdown);
    }
    {
        // Another folder's database must not see the first folder's history.
        const storage = try storage_mod.StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachWorkspaceStorage(io, second_db);
        var service = history.HistoryService.init(allocator);
        defer service.deinit();
        try service.setStorageService(storage.interface());
        try std.testing.expectEqual(@as(usize, 0), service.getHistory().len);
    }
    {
        // Reopening the first folder restores its own MRU list.
        const storage = try storage_mod.StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachWorkspaceStorage(io, first_db);
        var service = history.HistoryService.init(allocator);
        defer service.deinit();
        try service.setStorageService(storage.interface());
        const entries = service.getHistory();
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("/first/b.zig", entries[0]);
        try std.testing.expectEqualStrings("/first/a.zig", entries[1]);
    }
}

const glob = @import("../../../../../base/common/glob.zig");

const ToggleExclude = struct {
    exclude: bool = false,

    fn get(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]glob.ExcludeEntry {
        const self: *ToggleExclude = @ptrCast(@alignCast(context));
        if (!self.exclude) return allocator.alloc(glob.ExcludeEntry, 0);
        const entries = try allocator.alloc(glob.ExcludeEntry, 1);
        errdefer allocator.free(entries);
        entries[0] = .{ .pattern = try allocator.dupe(u8, "**/node_modules/**") };
        return entries;
    }
};

test "historyService: excludes keep resources out of the recent list" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    var state = ToggleExclude{ .exclude = true };
    service.setExcludeProvider(.{ .context = &state, .get = ToggleExclude.get });

    try service.add("/w/src/main.zig");
    try service.add("/w/node_modules/dep/index.zig");
    const entries = service.getHistory();
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("/w/src/main.zig", entries[0]);
}

test "historyService: changing excludes removes entries from the list" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    var state = ToggleExclude{};
    service.setExcludeProvider(.{ .context = &state, .get = ToggleExclude.get });

    try service.add("/w/src/main.zig");
    try service.add("/w/node_modules/dep/index.zig");
    try std.testing.expectEqual(@as(usize, 2), service.getHistory().len);

    state.exclude = true;
    service.refreshExcludes();
    const entries = service.getHistory();
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("/w/src/main.zig", entries[0]);
}

test "historyService: deleted files and folders leave the recent list" {
    var service = history.HistoryService.init(std.testing.allocator);
    defer service.deinit();
    try service.add("/w/dir/b.zig");
    try service.add("/w/a.zig");
    try service.add("/w/ab.zig");

    const files = @import("../../../../../platform/files/common/files.zig");
    var directory = try files.FileChangesEvent.init(std.testing.allocator, &.{.{ .type = .DELETED, .resource = "file:///w/dir" }}, false);
    defer directory.deinit();
    try history.HistoryService.onDidFilesChange(directory, &service);
    var entries = service.getHistory();
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("/w/ab.zig", entries[0]);
    try std.testing.expectEqualStrings("/w/a.zig", entries[1]);

    var file = try files.FileChangesEvent.init(std.testing.allocator, &.{.{ .type = .DELETED, .resource = "file:///W/A.ZIG" }}, true);
    defer file.deinit();
    try history.HistoryService.onDidFilesChange(file, &service);
    entries = service.getHistory();
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("/w/ab.zig", entries[0]);
}

const WorkspaceContextService = @import("../../../workspaces/common/workspaceContextService.zig").WorkspaceContextService;

test "historyService: last active workspace root and file" {
    const allocator = std.testing.allocator;
    const workspace = try WorkspaceContextService.initWithFolders(allocator, "test", &.{ "/w/a", "/w/b" });
    defer workspace.deinit();
    var service = history.HistoryService.init(allocator);
    defer service.deinit();
    service.setWorkspaceContext(workspace);

    try service.add("/w/a/x.zig");
    try service.add("/w/b/y.zig");

    try std.testing.expectEqualStrings("/w/b", service.getLastActiveWorkspaceRoot(null, null).?);
    try std.testing.expectEqualStrings("/w/b/y.zig", service.getLastActiveFile(null, null).?);
    try std.testing.expect(service.getLastActiveWorkspaceRoot("vscode-userdata", null) == null);
    try std.testing.expect(service.getLastActiveFile("vscode-userdata", null) == null);
    try std.testing.expect(service.getLastActiveWorkspaceRoot("file", "authority") == null);
    try std.testing.expect(service.getLastActiveWorkspaceRoot("file", "") != null);
}

test "historyService: last active root for single and empty workspaces" {
    const allocator = std.testing.allocator;
    const single = try WorkspaceContextService.initWithFolders(allocator, "test", &.{"/w/only"});
    defer single.deinit();
    var service = history.HistoryService.init(allocator);
    defer service.deinit();
    service.setWorkspaceContext(single);
    try std.testing.expectEqualStrings("/w/only", service.getLastActiveWorkspaceRoot(null, null).?);
    try std.testing.expect(service.getLastActiveFile(null, null) == null);

    const empty = try WorkspaceContextService.initEmpty(allocator, "test");
    defer empty.deinit();
    service.setWorkspaceContext(empty);
    try std.testing.expect(service.getLastActiveWorkspaceRoot(null, null) == null);
}

const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "historyService: back and forward are editor group aware" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const index = try seedFile(allocator, io, &tmp, "index.txt", "index");
            defer allocator.free(index);
            const other = try seedFile(allocator, io, &tmp, "other.html", "other");
            defer allocator.free(other);
            const window = try TestWindow.init(allocator, io, &.{index}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            const first = wb.activePane().?;
            const original = wb.activeTab().?;
            try wb.commands.execute("workbench.action.splitEditor");
            const second = wb.activePane().?;
            const duplicate = wb.activeTab().?;
            try std.testing.expect(first != second);
            try wb.editor_api.openEditor(other, .{ .pinned = true });
            const last = wb.activeTab().?;
            try std.testing.expect(last != duplicate);

            wb.focusStatusBar();
            try std.testing.expectEqual(.statusbar, wb.focus);
            try wb.commands.execute("workbench.action.navigateBack");
            try std.testing.expectEqual(.editor, wb.focus);
            try std.testing.expectEqual(second, wb.activePane().?);
            try std.testing.expectEqual(duplicate, wb.activeTab().?);
            try wb.commands.execute("workbench.action.navigateBack");
            try std.testing.expectEqual(first, wb.activePane().?);
            try std.testing.expectEqual(original, wb.activeTab().?);
            try wb.commands.execute("workbench.action.navigateForward");
            try std.testing.expectEqual(second, wb.activePane().?);
            try std.testing.expectEqual(duplicate, wb.activeTab().?);
            try wb.commands.execute("workbench.action.navigateForward");
            try std.testing.expectEqual(second, wb.activePane().?);
            try std.testing.expectEqual(last, wb.activeTab().?);
        }

        test "HistoryService records active editor changes before a frame and detaches old pane listeners" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try seedFile(allocator, io, &tmp, "history-event-a.txt", "a");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "history-event-b.txt", "b");
            defer allocator.free(path_b);
            const window = try TestWindow.init(allocator, io, &.{ path_a, path_b }, 60, 15);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.group_actions.activateIndex(0);
            const first = workbench.activeTab().?;
            try first.editor.insertText("x");
            try std.testing.expectEqualStrings(first.editor.path, workbench.history.default_stacks.edits.current().?.path);
            try workbench.group_actions.activateIndex(1);
            const second = workbench.activeTab().?;
            try second.editor.insertText("y");
            try std.testing.expectEqualStrings(second.editor.path, workbench.history.default_stacks.edits.current().?.path);
            try first.editor.insertText("z");
            try std.testing.expectEqualStrings(second.editor.path, workbench.history.default_stacks.edits.current().?.path);
        }

        test "Workbench: history receives public disk deletes and ignores private watches" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, std.testing.io, &tmp, "folder with space/notes.md", "notes");
            defer a.free(path);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.history.add(path);
            const folder = try tmp.dir.realPathFileAlloc(std.testing.io, "folder with space", a);
            defer a.free(folder);
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = folder, .cId = 3 }});
            try std.testing.expectEqual(1, wb.history.getHistory().len);
            wb.disk_resource_provider.emitFileChanges(&.{.{ .type = .DELETED, .resource = folder }});
            try std.testing.expectEqual(0, wb.history.getHistory().len);
        }

        test "Workbench: workbench.editor.navigationScope selects the history stack" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const GoScope = @import("../../common/history.zig").GoScope;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const wb_window = try TestWindow.init(allocator, io, &.{}, 80, 24);
            const wb = wb_window.workbench;
            defer wb_window.deinit();
            try wb.setUserSettingsPaths(&.{settings});

            try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "editorGroup" });
            try wb.configuration.?.reload();
            try std.testing.expectEqual(GoScope.EDITOR_GROUP, wb.history.navigation_scope);
            try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "editor" });
            try wb.configuration.?.reload();
            try std.testing.expectEqual(GoScope.EDITOR, wb.history.navigation_scope);
            try wb.setUserConfigurationValue("workbench.editor.navigationScope", .{ .string = "default" });
            try wb.configuration.?.reload();
            try std.testing.expectEqual(GoScope.DEFAULT, wb.history.navigation_scope);

            const other = try seedFile(allocator, io, &tmp, "other.json", "{\"workbench.editor.navigationScope\":\"editorGroup\"}");
            defer allocator.free(other);
            try wb.setUserSettingsPaths(&.{other});
            try std.testing.expectEqual(GoScope.EDITOR_GROUP, wb.history.navigation_scope);
            try wb.setUserSettingsPaths(&.{settings});
            try std.testing.expectEqual(GoScope.DEFAULT, wb.history.navigation_scope);
        }

        test "Remaining commands: history traverses filtered stops and previous index" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "history.txt", "one\ntwo\nthree\nfour");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const active_editor = wb.activeTab().?.editor;
            try active_editor.setCursorPosition(.{ .lineNumber = 1, .column = 2 });
            wb.history.recordActiveNavigation(.EDIT);
            try active_editor.setCursorPosition(.{ .lineNumber = 2, .column = 2 });
            wb.history.recordActiveNavigation(.EDIT);
            try active_editor.setCursorPosition(.{ .lineNumber = 3, .column = 2 });
            wb.history.recordActiveNavigation(.NAVIGATION);
            try wb.commands.execute("workbench.action.navigateToLastEditLocation");
            try std.testing.expectEqual(@as(usize, 2), active_editor.getSelection().positionLineNumber);
            try wb.commands.execute("workbench.action.navigateBackInEditLocations");
            try std.testing.expectEqual(@as(usize, 1), active_editor.getSelection().positionLineNumber);
            try wb.commands.execute("workbench.action.navigatePreviousInEditLocations");
            try std.testing.expectEqual(@as(usize, 2), active_editor.getSelection().positionLineNumber);
            try wb.commands.execute("workbench.action.navigateForwardInNavigationLocations");
            try std.testing.expectEqual(@as(usize, 3), active_editor.getSelection().positionLineNumber);
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("canNavigateBack").boolean);
            try wb.commands.execute("workbench.action.navigateBack");
            try std.testing.expectEqual(@as(usize, 2), active_editor.getSelection().positionLineNumber);
            try std.testing.expect(keys.getValue("canNavigateForward").boolean);
            try wb.commands.execute("workbench.action.navigateForward");
            try std.testing.expectEqual(@as(usize, 3), active_editor.getSelection().positionLineNumber);
        }

        test "historyService: Go to Definition records one entry at the cross-file target" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source_path = try seedFile(allocator, io, &tmp, "goto-source.txt", "jump\n");
            defer allocator.free(source_path);
            const target_path = try seedFile(allocator, io, &tmp, "goto-target.txt",
                \\line 1
                \\line 2
                \\line 3
                \\line 4
                \\target line
                \\line 6
            );
            defer allocator.free(target_path);
            const target_abs = try tmp.dir.realPathFileAlloc(io, "goto-target.txt", allocator);
            defer allocator.free(target_abs);
            const target_uri = try @import("../../../../../base/common/stdUri.zig").resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = target_abs });
            defer allocator.free(target_uri);
            const window = try TestWindow.init(allocator, io, &.{source_path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const Position = @import("../../../../../editor/common/core/position.zig").Position;
            const Range = @import("../../../../../editor/common/core/range.zig").Range;
            const languages = @import("../../../../../editor/common/languages.zig");
            const ITextModel = @import("../../../../../editor/common/model.zig").ITextModel;
            const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
            const Fake = struct {
                uri: []const u8,
                fn definition(context: *anyopaque, a: std.mem.Allocator, _: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const links = try a.alloc(languages.LocationLink, 1);
                    const range = Range.init(5, 1, 5, 12);
                    links[0] = .{ .uri = try a.dupe(u8, self.uri), .range = range, .target_selection_range = range };
                    return links;
                }
            };
            var fake = Fake{ .uri = target_uri };
            const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &fake, .provide_definition = Fake.definition });
            defer registration.dispose();
            const source_tab = wb.activeTab().?;
            const go_to_commands = @import("../../../../../editor/contrib/gotoSymbol/browser/goToCommands.zig");
            try std.testing.expect(try wb.symbol_navigation.runEditorCommand(&go_to_commands.definition));
            const open_deadline = @import("../../../../../base/common/timeCompat.zig").milliTimestamp(io) + 5000;
            while (true) {
                const active = wb.activeTab() orelse return error.NoActiveEditor;
                if (active != source_tab and active.editor.modelCursorPosition().lineNumber == 5) break;
                if (@import("../../../../../base/common/timeCompat.zig").milliTimestamp(io) >= open_deadline) return error.GoToDefinitionTimeout;
                _ = wb.window_events.dispatch(@import("../../../../../base/common/timeCompat.zig").milliTimestamp(io));
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            const target_tab = wb.activeTab().?;
            try std.testing.expect(target_tab != source_tab);
            try std.testing.expectEqual(@as(usize, 5), target_tab.editor.modelCursorPosition().lineNumber);
            const selections = &wb.history.default_stacks.selections;
            try std.testing.expectEqual(@as(usize, 2), selections.entries.items.len);
            try std.testing.expectEqualStrings(target_tab.editor.path, selections.current().?.path);
            try wb.commands.execute("workbench.action.navigateBack");
            try std.testing.expectEqual(source_tab, wb.activeTab().?);
            try wb.commands.execute("workbench.action.navigateForward");
            try std.testing.expectEqual(target_tab, wb.activeTab().?);
            try std.testing.expectEqual(@as(usize, 5), target_tab.editor.modelCursorPosition().lineNumber);
        }
    };
}
