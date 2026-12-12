// Port of `vscode-json-languageservice/src/test/folding.test.ts`.

const std = @import("std");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const FoldingRange = ls_mod.FoldingRange;
const FoldingRangeKind = ls_mod.types.FoldingRangeKind;

fn r(start_line: u32, end_line: u32, kind: ?FoldingRangeKind) FoldingRange {
    return .{ .start_line = start_line, .end_line = end_line, .kind = kind };
}

fn assertRanges(allocator: std.mem.Allocator, lines: []const []const u8, expected: []const FoldingRange, limit: ?usize) !void {
    const joined = try std.mem.join(allocator, "\n", lines);
    defer allocator.free(joined);
    var doc = try TextDocument.create(allocator, "test://foo/bar.json", "json", 1, joined);
    defer doc.deinit();

    const actual = try ls_mod.LanguageService.getFoldingRanges(allocator, &doc, .{ .range_limit = limit });
    defer allocator.free(actual);

    std.mem.sort(FoldingRange, actual, {}, struct {
        fn lt(_: void, a: FoldingRange, b: FoldingRange) bool {
            return a.start_line < b.start_line;
        }
    }.lt);

    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try std.testing.expectEqual(e.start_line, a.start_line);
        try std.testing.expectEqual(e.end_line, a.end_line);
        try std.testing.expectEqual(e.kind, a.kind);
    }
}

test "folding: one level, two levels, arrays, same line filter" {
    const allocator = std.testing.allocator;
    try assertRanges(allocator, &.{ "{", "\"foo\":\"bar\"", "}" }, &.{r(0, 1, .object)}, null);
    try assertRanges(allocator, &.{ "[", "{", "\"foo\":\"bar\"", "}", "]" }, &.{ r(0, 3, .array), r(1, 2, .object) }, null);
    try assertRanges(allocator, &.{ "[", "[", "],[", "1", "]", "]" }, &.{ r(0, 4, .array), r(2, 3, .array) }, null);
    try assertRanges(allocator, &.{ "[[", "[", "],[", "1", "]", "]]" }, &.{ r(0, 4, .array), r(2, 3, .array) }, null);
}

test "folding: comments and regions" {
    const allocator = std.testing.allocator;
    try assertRanges(allocator, &.{ "/*", " multi line", "*/" }, &.{r(0, 2, .comment)}, null);
    try assertRanges(allocator, &.{ "/*", "{", "\"foo\":\"bar\"", "}" }, &.{r(1, 2, .object)}, null);
    try assertRanges(allocator, &.{ "// #region", "{", "}", "// #endregion" }, &.{r(0, 3, .region)}, null);
}

test "folding: limit" {
    const allocator = std.testing.allocator;
    const input = [_][]const u8{
        "[",
        " [",
        "  [",
        "  ",
        "  ],",
        "  [",
        "   [",
        "  ",
        "   ],",
        "   [",
        "  ",
        "   ],",
        "  ],",
        "  [",
        "  ",
        "  ],",
        "  [",
        "  ",
        "  ]",
        " ]",
        "]",
    };
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array), r(6, 7, .array), r(9, 10, .array), r(13, 14, .array), r(16, 17, .array) }, null);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array), r(6, 7, .array), r(9, 10, .array), r(13, 14, .array), r(16, 17, .array) }, 8);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array), r(6, 7, .array), r(13, 14, .array), r(16, 17, .array) }, 7);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array), r(13, 14, .array), r(16, 17, .array) }, 6);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array), r(13, 14, .array) }, 5);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array), r(5, 11, .array) }, 4);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array), r(2, 3, .array) }, 3);
    try assertRanges(allocator, &input, &.{ r(0, 19, .array), r(1, 18, .array) }, 2);
    try assertRanges(allocator, &input, &.{r(0, 19, .array)}, 1);
}
