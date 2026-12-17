// Port of `src/vs/platform/opener/test/common/opener.test.ts`.
const std = @import("std");
const opener = @import("../../common/opener.zig");
const Selection = @import("../../../editor/common/editor.zig").ITextEditorSelection;

test "extractSelection recognizes file line and range fragments" {
    const cases = [_]struct { fragment: []const u8, expected: Selection }{
        .{ .fragment = "73", .expected = .point(73, 1) },
        .{ .fragment = "L73", .expected = .point(73, 1) },
        .{ .fragment = "L73:84", .expected = .point(73, 1) },
        .{ .fragment = "73,84", .expected = .point(73, 84) },
        .{ .fragment = "L73,84", .expected = .point(73, 84) },
        .{ .fragment = "73-83", .expected = .{ .start_line_number = 73, .start_column = 1, .end_line_number = 83, .end_column = 1 } },
        .{ .fragment = "L73-L83", .expected = .{ .start_line_number = 73, .start_column = 1, .end_line_number = 83, .end_column = 1 } },
        .{ .fragment = "L73-83", .expected = .{ .start_line_number = 73, .start_column = 1, .end_line_number = 83, .end_column = 1 } },
        .{ .fragment = "73-L83", .expected = .{ .start_line_number = 73, .start_column = 1, .end_line_number = 83, .end_column = 1 } },
        .{ .fragment = "73,84-83,52", .expected = .{ .start_line_number = 73, .start_column = 84, .end_line_number = 83, .end_column = 52 } },
        .{ .fragment = "L73,84-L83,52", .expected = .{ .start_line_number = 73, .start_column = 84, .end_line_number = 83, .end_column = 52 } },
    };
    for (cases) |case| {
        const result = opener.extractSelection(.{ .scheme = "file", .path = "/some/file.js", .fragment = case.fragment });
        try std.testing.expectEqual(case.expected, result.selection.?);
        try std.testing.expectEqualStrings("", result.resource.fragment);
        try std.testing.expectEqualStrings("/some/file.js", result.resource.path);
    }
    const unchanged = opener.extractSelection(.{ .scheme = "file", .path = "/some/file.js", .fragment = "heading" });
    try std.testing.expectEqual(null, unchanged.selection);
    try std.testing.expectEqualStrings("heading", unchanged.resource.fragment);
}
