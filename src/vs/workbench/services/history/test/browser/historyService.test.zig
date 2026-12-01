// Adapted editor-history cases for the TUI quick-open history subset.

const std = @import("std");
const history = @import("../../browser/historyService.zig");
const editor = @import("../../../../common/editor.zig");
const text_editor = @import("../../../../browser/parts/editor/textEditor.zig");
const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;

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

    try service.recordNavigation(1, "/a", try selection(std.testing.allocator, 1), 1, .USER);
    try service.recordNavigation(1, "/a2", try selection(std.testing.allocator, 2), 1, .USER);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 3), 1, .USER);
    try service.recordNavigation(2, "/b", try selection(std.testing.allocator, 4), 1, .USER);

    const group_back = service.goBack(.EDITOR_GROUP, .NONE, 1, "/a2").?;
    try std.testing.expectEqualStrings("/a", group_back.path);
    const editor_back = service.goBack(.EDITOR, .NONE, 2, "/b").?;
    try std.testing.expectEqualStrings("/b", editor_back.path);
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
        service.setStorageService(storage.interface());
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
        service.setStorageService(storage.interface());
        try std.testing.expectEqual(@as(usize, 0), service.getHistory().len);
    }
    {
        // Reopening the first folder restores its own MRU list.
        const storage = try storage_mod.StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachWorkspaceStorage(io, first_db);
        var service = history.HistoryService.init(allocator);
        defer service.deinit();
        service.setStorageService(storage.interface());
        const entries = service.getHistory();
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("/first/b.zig", entries[0]);
        try std.testing.expectEqualStrings("/first/a.zig", entries[1]);
    }
}
