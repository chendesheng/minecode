// Port of vscode/extensions/git-base/src/test/foldingProvider.test.ts.
const std = @import("std");
const TestModel = @import("../../../../vs/editor/test/common/port/testSupport.zig").TestModel;
const Range = @import("../../../../vs/editor/common/languages.zig").FoldingRange;
const Provider = @import("../foldingProvider.zig").GitCommitFoldingProvider;

fn check(text: []const u8, expected: []const Range) !void {
    const a = std.testing.allocator;
    var fixture = try TestModel.init(a, text, "git-commit");
    defer fixture.deinit();
    var provider: Provider = .{};
    const api = provider.interface();
    const result = (try api.provide_folding_ranges(api.context, a, fixture.model.interface(), .None)).?;
    defer a.free(result);
    try std.testing.expectEqualDeep(expected, result);
}

test "git-commit folding ignores empty and single line blocks" {
    try check("", &.{});
    try check("Subject\n# comment\nbody\ndiff --git a b", &.{});
}

test "git-commit folding ends comments and diffs at each transition and EOF" {
    try check("Subject\n# first\n# second\ndiff --git a b\n+foo\ndiff --git c d\n-bar\n# a\n# b", &.{
        .{ .start = 2, .end = 3, .kind = .comment },
        .{ .start = 4, .end = 5 },
        .{ .start = 6, .end = 7 },
        .{ .start = 8, .end = 9, .kind = .comment },
    });
    try check("diff --git a b\n+foo", &.{.{ .start = 1, .end = 2 }});
}
