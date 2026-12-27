// Port of the `incrementFileName` cases in
// src/vs/workbench/contrib/files/test/browser/fileActions.test.ts and the
// `getContext` cases in explorerView.test.ts.

const std = @import("std");
const file_actions = @import("../../browser/fileActions.zig");
const explorer_view = @import("../../browser/views/explorerView.zig");
const ExplorerItem = @import("../../common/explorerModel.zig").ExplorerItem;

const IncrementCase = struct {
    name: []const u8,
    folder: bool,
    strategy: file_actions.IncrementalNaming,
    expected: []const u8,
};

const increment_cases = [_]IncrementCase{
    .{ .name = "test.js", .folder = false, .strategy = .simple, .expected = "test copy.js" },
    .{ .name = "test copy.js", .folder = false, .strategy = .simple, .expected = "test copy 2.js" },
    .{ .name = "test copy 005.js", .folder = false, .strategy = .simple, .expected = "test copy 6.js" },
    .{ .name = "test copy 9007199254740992.js", .folder = false, .strategy = .simple, .expected = "test copy 9007199254740992 copy.js" },
    .{ .name = "copy.js", .folder = false, .strategy = .simple, .expected = "copy copy.js" },
    .{ .name = "copy 2.js", .folder = false, .strategy = .simple, .expected = "copy 2 copy.js" },
    .{ .name = "test", .folder = false, .strategy = .simple, .expected = "test copy" },
    .{ .name = "test.", .folder = false, .strategy = .simple, .expected = "test copy." },
    .{ .name = ".test", .folder = false, .strategy = .simple, .expected = ".test copy" },
    .{ .name = "..test", .folder = false, .strategy = .simple, .expected = ". copy.test" },
    .{ .name = "test copy 5", .folder = false, .strategy = .simple, .expected = "test copy 6" },
    .{ .name = "test", .folder = true, .strategy = .simple, .expected = "test copy" },
    .{ .name = "test copy", .folder = true, .strategy = .simple, .expected = "test copy 2" },
    .{ .name = "test copy 005", .folder = true, .strategy = .simple, .expected = "test copy 6" },
    .{ .name = "test copy 9007199254740992", .folder = true, .strategy = .simple, .expected = "test copy 9007199254740992 copy" },
    .{ .name = "copy", .folder = true, .strategy = .simple, .expected = "copy copy" },
    .{ .name = "copy 2", .folder = true, .strategy = .simple, .expected = "copy 2 copy" },
    .{ .name = "test.js", .folder = true, .strategy = .simple, .expected = "test.js copy" },
    .{ .name = "test.js copy 5", .folder = true, .strategy = .simple, .expected = "test.js copy 6" },
    .{ .name = "test copy 0", .folder = true, .strategy = .simple, .expected = "test copy" },
    .{ .name = "test copy 1", .folder = true, .strategy = .simple, .expected = "test copy 2" },
    .{ .name = "test.js", .folder = false, .strategy = .smart, .expected = "test.1.js" },
    .{ .name = "test", .folder = true, .strategy = .smart, .expected = "test.1" },
    .{ .name = "test.1.js", .folder = false, .strategy = .smart, .expected = "test.2.js" },
    .{ .name = "test.001.js", .folder = false, .strategy = .smart, .expected = "test.002.js" },
    .{ .name = "test.009.js", .folder = false, .strategy = .smart, .expected = "test.010.js" },
    .{ .name = "test-1.js", .folder = false, .strategy = .smart, .expected = "test-2.js" },
    .{ .name = "test-001.js", .folder = false, .strategy = .smart, .expected = "test-002.js" },
    .{ .name = "test-099.js", .folder = false, .strategy = .smart, .expected = "test-100.js" },
    .{ .name = "test_1.js", .folder = false, .strategy = .smart, .expected = "test_2.js" },
    .{ .name = "test.1", .folder = true, .strategy = .smart, .expected = "test.2" },
    .{ .name = "test.001", .folder = true, .strategy = .smart, .expected = "test.002" },
    .{ .name = "test-1", .folder = true, .strategy = .smart, .expected = "test-2" },
    .{ .name = "test_1", .folder = true, .strategy = .smart, .expected = "test_2" },
    .{ .name = "test.9007199254740992.js", .folder = false, .strategy = .smart, .expected = "test.9007199254740992.1.js" },
    .{ .name = "test.9007199254740992", .folder = true, .strategy = .smart, .expected = "test.9007199254740992.1" },
    .{ .name = "1.test.js", .folder = false, .strategy = .smart, .expected = "2.test.js" },
    .{ .name = "1.js", .folder = false, .strategy = .smart, .expected = "2.js" },
    .{ .name = "9007199254740992.js", .folder = false, .strategy = .smart, .expected = "9007199254740992.1.js" },
    .{ .name = "001.test.js", .folder = false, .strategy = .smart, .expected = "002.test.js" },
    .{ .name = "1-test.js", .folder = false, .strategy = .smart, .expected = "2-test.js" },
    .{ .name = "1_test.js", .folder = false, .strategy = .smart, .expected = "2_test.js" },
    .{ .name = "9007199254740992.test.js", .folder = false, .strategy = .smart, .expected = "9007199254740992.test.1.js" },
    .{ .name = "001004", .folder = false, .strategy = .smart, .expected = "001005" },
    .{ .name = "9007199254740992", .folder = false, .strategy = .smart, .expected = "9007199254740992.1" },
    .{ .name = "file", .folder = false, .strategy = .smart, .expected = "file1" },
    .{ .name = "file1", .folder = false, .strategy = .smart, .expected = "file2" },
    .{ .name = "file9007199254740992", .folder = false, .strategy = .smart, .expected = "file9007199254740992.1" },
    .{ .name = "1.test", .folder = true, .strategy = .smart, .expected = "2.test" },
    .{ .name = "9007199254740992.test", .folder = true, .strategy = .smart, .expected = "9007199254740992.test.1" },
    .{ .name = "001.test", .folder = true, .strategy = .smart, .expected = "002.test" },
    .{ .name = "1-test", .folder = true, .strategy = .smart, .expected = "2-test" },
};

test "Files: incrementFileName matches upstream simple and smart suites" {
    const allocator = std.testing.allocator;
    for (increment_cases) |case| {
        const result = try file_actions.incrementFileName(allocator, case.name, case.folder, case.strategy);
        defer allocator.free(result);
        try std.testing.expectEqualStrings(case.expected, result);
    }
}

test "Files: getContext follows focus and selection rules" {
    const allocator = std.testing.allocator;
    const s1 = try ExplorerItem.create(allocator, "/", "/", null, true);
    defer s1.destroy();
    const s2 = try ExplorerItem.create(allocator, "/path", "path", null, true);
    defer s2.destroy();
    const s3 = try ExplorerItem.create(allocator, "/path/to", "to", null, true);
    defer s3.destroy();
    const s4 = try ExplorerItem.create(allocator, "/path/to/stat", "stat", null, false);
    defer s4.destroy();

    {
        const focus = [_]*ExplorerItem{s1};
        const selection = [_]*ExplorerItem{ s2, s3, s4 };
        const result = try explorer_view.getContext(allocator, &focus, &selection, true, null);
        defer allocator.free(result);
        try std.testing.expectEqualSlices(*ExplorerItem, &selection, result);
    }
    {
        const focus = [_]*ExplorerItem{s1};
        const selection = [_]*ExplorerItem{ s1, s3, s4 };
        const result = try explorer_view.getContext(allocator, &focus, &selection, true, null);
        defer allocator.free(result);
        try std.testing.expectEqualSlices(*ExplorerItem, &selection, result);
    }
    {
        const focus = [_]*ExplorerItem{s1};
        const selection = [_]*ExplorerItem{ s3, s1, s4 };
        const result = try explorer_view.getContext(allocator, &focus, &selection, false, null);
        defer allocator.free(result);
        try std.testing.expectEqual(@as(usize, 1), result.len);
        try std.testing.expectEqual(s1, result[0]);
        const none = try explorer_view.getContext(allocator, &.{}, &selection, false, null);
        defer allocator.free(none);
        try std.testing.expectEqual(@as(usize, 0), none.len);
        const multi = try explorer_view.getContext(allocator, &.{}, &selection, true, null);
        defer allocator.free(multi);
        try std.testing.expectEqualSlices(*ExplorerItem, &selection, multi);
    }
}
