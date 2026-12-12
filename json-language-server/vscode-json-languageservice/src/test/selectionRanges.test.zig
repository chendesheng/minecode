// Port of `vscode-json-languageservice/src/test/selectionRanges.test.ts`.

const std = @import("std");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const SelectionRange = ls_mod.SelectionRange;

const Pair = struct { usize, []const u8 };

fn assertRanges(allocator: std.mem.Allocator, content_with_cursor: []const u8, expected: []const Pair) !void {
    const offset = std.mem.indexOfScalar(u8, content_with_cursor, '|').?;
    const content = try std.mem.concat(allocator, u8, &.{
        content_with_cursor[0..offset],
        content_with_cursor[offset + 1 ..],
    });
    defer allocator.free(content);

    var ls = try ls_mod.getLanguageService(allocator, .{});
    defer ls.deinit();

    var doc = try TextDocument.create(allocator, "test://foo.json", "json", 1, content);
    defer doc.deinit();
    var json_doc = try ls.parseJSONDocument(&doc);
    defer json_doc.deinit();

    const positions = [_]ls_mod.Position{doc.positionAt(offset)};
    const actual = try ls_mod.LanguageService.getSelectionRanges(allocator, &doc, &positions, &json_doc);
    defer {
        for (actual) |*sr| sr.deinit(allocator);
        allocator.free(actual);
    }

    var idx: usize = 0;
    var curr: ?*const SelectionRange = &actual[0];
    while (curr) |c| : (idx += 1) {
        try std.testing.expect(idx < expected.len);
        const start_off = doc.offsetAt(c.range.start);
        const slice = doc.getTextRange(c.range);
        try std.testing.expectEqual(expected[idx][0], start_off);
        try std.testing.expectEqualStrings(expected[idx][1], slice);
        curr = c.parent;
    }
    try std.testing.expectEqual(expected.len, idx);
}

test "selectionRanges: strings, primitives, properties, objects, arrays" {
    const allocator = std.testing.allocator;
    try assertRanges(allocator, "\"ab|cd\"", &.{ .{ 1, "abcd" }, .{ 0, "\"abcd\"" } });
    try assertRanges(allocator, "\"|abcd\"", &.{ .{ 1, "abcd" }, .{ 0, "\"abcd\"" } });
    try assertRanges(allocator, "|\"abcd\"", &.{.{ 0, "\"abcd\"" }});
    try assertRanges(allocator, "|true", &.{.{ 0, "true" }});
    try assertRanges(allocator, "567.|7", &.{.{ 0, "567.7" }});
    try assertRanges(allocator, "nu|ll", &.{.{ 0, "null" }});

    try assertRanges(allocator, "{ \"f|oo\": true, \"bar\": \"bit\" }", &.{
        .{ 3, "foo" },
        .{ 2, "\"foo\"" },
        .{ 2, "\"foo\": true" },
        .{ 2, "\"foo\": true," },
        .{ 1, " \"foo\": true, \"bar\": \"bit\" " },
        .{ 0, "{ \"foo\": true, \"bar\": \"bit\" }" },
    });
    try assertRanges(allocator, "{ \"foo\": true,| \"bar\": \"bit\" }", &.{
        .{ 1, " \"foo\": true, \"bar\": \"bit\" " },
        .{ 0, "{ \"foo\": true, \"bar\": \"bit\" }" },
    });
    try assertRanges(allocator, "{|}", &.{.{ 0, "{}" }});
    try assertRanges(allocator, "{|  }", &.{ .{ 1, "  " }, .{ 0, "{  }" } });
    try assertRanges(allocator, "[[| ], []]", &.{
        .{ 2, " " },
        .{ 1, "[ ]" },
        .{ 1, "[ ]," },
        .{ 1, "[ ], []" },
        .{ 0, "[[ ], []]" },
    });
}
