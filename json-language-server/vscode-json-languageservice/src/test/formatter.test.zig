// Port of `vscode-json-languageservice/src/test/formatter.test.ts`.

const std = @import("std");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const Range = ls_mod.Range;

fn assertFormat(allocator: std.mem.Allocator, raw_unformatted: []const u8, expected: []const u8, insert_spaces: bool) !void {
    var range: ?Range = null;
    var unformatted_owned: ?[]u8 = null;
    defer if (unformatted_owned) |u| allocator.free(u);

    var unformatted: []const u8 = raw_unformatted;
    if (std.mem.indexOfScalar(u8, raw_unformatted, '|')) |range_start| {
        if (std.mem.lastIndexOfScalar(u8, raw_unformatted, '|')) |range_end| {
            if (range_end > range_start) {
                unformatted_owned = try std.mem.concat(allocator, u8, &.{
                    raw_unformatted[0..range_start],
                    raw_unformatted[range_start + 1 .. range_end],
                    raw_unformatted[range_end + 1 ..],
                });
                unformatted = unformatted_owned.?;
                var tmp_doc = try TextDocument.create(allocator, "test://test.json", "json", 0, unformatted);
                defer tmp_doc.deinit();
                range = Range.create(tmp_doc.positionAt(range_start), tmp_doc.positionAt(@min(range_end, unformatted.len)));
            }
        }
    }

    var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, unformatted);
    defer doc.deinit();
    const edits = try ls_mod.LanguageService.format(allocator, &doc, range, .{
        .tab_size = 2,
        .insert_spaces = insert_spaces,
    });
    defer {
        for (edits) |*e| e.deinit(allocator);
        allocator.free(edits);
    }
    const formatted = try TextDocument.applyEdits(allocator, &doc, edits);
    defer allocator.free(formatted);
    try std.testing.expectEqualStrings(expected, formatted);
}

test "formatter: objects, arrays, comments, ranges" {
    const allocator = std.testing.allocator;
    try assertFormat(allocator, "{\"x\" : 1}", "{\n  \"x\": 1\n}", true);
    try assertFormat(allocator, "{\"x\" : 1,  \"y\" : \"foo\", \"z\"  : true}", "{\n  \"x\": 1,\n  \"y\": \"foo\",\n  \"z\": true\n}", true);
    try assertFormat(allocator, "{\"x\" : {    },  \"y\" : {}}", "{\n  \"x\": {},\n  \"y\": {}\n}", true);
    try assertFormat(allocator, "[\"[]\"]", "[\n  \"[]\"\n]", true);
    try assertFormat(allocator, "[true,null,1.2]", "[\n  true,\n  null,\n  1.2\n]", true);
    try assertFormat(allocator, "[      ]", "[]", true);
    try assertFormat(allocator, "{\n\"a\": true,\n\n\"b\": true\n}", "{\n\t\"a\": true,\n\t\"b\": true\n}", false);
    try assertFormat(allocator, "[ \n//comment\n\"foo\", \"bar\"\n] ", "[\n  //comment\n  \"foo\",\n  \"bar\"\n]", true);
    try assertFormat(allocator, "{ \"a\": {},\n|\"b\": [null, null]|\n} ", "{ \"a\": {},\n\"b\": [\n  null,\n  null\n]\n} ", true);
    try assertFormat(allocator, "{ \"a\": {},\n   |\"b\": [null],\n\"c\": {}\n}|", "{ \"a\": {},\n   \"b\": [\n    null\n  ],\n  \"c\": {}\n}", true);
    try assertFormat(allocator, "{ |\"a\" :| 1,\n  \"b\": 1\n}", "{ \"a\": 1,\n  \"b\": 1\n}", false);
    try assertFormat(allocator, "a 1 b 1 3 true", "a 1 b 1 3 true", true);
}
