// Port of `src/vs/editor/contrib/dropOrPasteInto/test/browser/editSort.test.ts`.
const std = @import("std");
const HierarchicalKind = @import("../../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const languages = @import("../../../../common/languages.zig");
const edit = @import("../../browser/edit.zig");

fn createTestEdit(kind: []const u8, args: languages.DocumentDropEdit) languages.DocumentDropEdit {
    var result = args;
    result.kind = HierarchicalKind.init(kind);
    return result;
}

test "sortEditsByYieldTo: noop for empty edits" {
    const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &.{});
    defer std.testing.allocator.free(sorted);
    try std.testing.expectEqual(@as(usize, 0), sorted.len);
}

test "sortEditsByYieldTo: yielded edit is sorted after target" {
    const edits = [_]languages.DocumentDropEdit{
        createTestEdit("a", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("b") }} }),
        createTestEdit("b", .{ .title = "", .insert_text = .{ .plain = "" } }),
    };
    const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &edits);
    defer std.testing.allocator.free(sorted);
    try std.testing.expectEqual(@as(usize, 2), sorted.len);
    try std.testing.expectEqualStrings("b", sorted[0].kind.?.value);
    try std.testing.expectEqualStrings("a", sorted[1].kind.?.value);
}

test "sortEditsByYieldTo: handles a chain of yield-to" {
    {
        const edits = [_]languages.DocumentDropEdit{
            createTestEdit("c", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("a") }} }),
            createTestEdit("a", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("b") }} }),
            createTestEdit("b", .{ .title = "", .insert_text = .{ .plain = "" } }),
        };
        const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &edits);
        defer std.testing.allocator.free(sorted);
        try std.testing.expectEqual(@as(usize, 3), sorted.len);
        try std.testing.expectEqualStrings("b", sorted[0].kind.?.value);
        try std.testing.expectEqualStrings("a", sorted[1].kind.?.value);
        try std.testing.expectEqualStrings("c", sorted[2].kind.?.value);
    }
    {
        const edits = [_]languages.DocumentDropEdit{
            createTestEdit("a", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("b") }} }),
            createTestEdit("c", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("a") }} }),
            createTestEdit("b", .{ .title = "", .insert_text = .{ .plain = "" } }),
        };
        const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &edits);
        defer std.testing.allocator.free(sorted);
        try std.testing.expectEqual(@as(usize, 3), sorted.len);
        try std.testing.expectEqualStrings("b", sorted[0].kind.?.value);
        try std.testing.expectEqualStrings("a", sorted[1].kind.?.value);
        try std.testing.expectEqualStrings("c", sorted[2].kind.?.value);
    }
}

test "sortEditsByYieldTo: does not reorder when yield-to is unused" {
    const edits = [_]languages.DocumentDropEdit{
        createTestEdit("c", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("x") }} }),
        createTestEdit("a", .{ .title = "", .insert_text = .{ .plain = "" }, .yield_to = &.{.{ .kind = HierarchicalKind.init("y") }} }),
        createTestEdit("b", .{ .title = "", .insert_text = .{ .plain = "" } }),
    };
    const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &edits);
    defer std.testing.allocator.free(sorted);
    try std.testing.expectEqual(@as(usize, 3), sorted.len);
    try std.testing.expectEqualStrings("c", sorted[0].kind.?.value);
    try std.testing.expectEqualStrings("a", sorted[1].kind.?.value);
    try std.testing.expectEqualStrings("b", sorted[2].kind.?.value);
}

test "sortEditsByYieldTo: handles mime-type yield-to" {
    const edits = [_]languages.DocumentDropEdit{
        createTestEdit("html", .{ .title = "", .insert_text = .{ .plain = "" }, .handled_mime_type = "text/html", .yield_to = &.{.{ .mime_type = "text/plain" }} }),
        createTestEdit("plain", .{ .title = "", .insert_text = .{ .plain = "" }, .handled_mime_type = "text/plain" }),
    };
    const sorted = try edit.sortEditsByYieldTo(languages.DocumentDropEdit, std.testing.allocator, &edits);
    defer std.testing.allocator.free(sorted);
    try std.testing.expectEqual(@as(usize, 2), sorted.len);
    try std.testing.expectEqualStrings("text/plain", sorted[0].handled_mime_type.?);
    try std.testing.expectEqualStrings("text/html", sorted[1].handled_mime_type.?);
}
