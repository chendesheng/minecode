// Port of `vscode-json-languageservice/src/test/sort.test.ts`.

const std = @import("std");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;

fn assertSort(allocator: std.mem.Allocator, unsorted: []const u8, expected: []const u8) !void {
    var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, unsorted);
    defer doc.deinit();
    const edits = try ls_mod.LanguageService.sort(allocator, &doc, .{
        .tab_size = 2,
        .insert_spaces = true,
        .insert_final_newline = false,
    });
    defer {
        for (edits) |*e| e.deinit(allocator);
        allocator.free(edits);
    }
    const sorted = try TextDocument.applyEdits(allocator, &doc, edits);
    defer allocator.free(sorted);
    try std.testing.expectEqualStrings(expected, sorted);
}

test "sort: simple objects, nested objects, arrays, and comments" {
    const allocator = std.testing.allocator;
    try assertSort(allocator, "{\"b\" : 1, \"a\" : 2}", "{\n  \"a\": 2,\n  \"b\": 1\n}");

    try assertSort(
        allocator,
        "{\"name\": \"Brigitte\",\"age\" : 30,\n\"hobbies\" : [\"volleyball\",\"drawing\",\"hiking\"],\n\"friends\" : {\n\"Marc\" : {\"hobbies\" : [\"kayaking\", \"mountaineering\"],\n\"age\" : 35,},\n\"Leila\" : {\"hobbies\" : [\"watching movies\",\n\"reading books\"], \"age\" : 32}}}",
        "{\n  \"age\": 30,\n  \"friends\": {\n    \"Leila\": {\n      \"age\": 32,\n      \"hobbies\": [\n        \"watching movies\",\n        \"reading books\"\n      ]\n    },\n    \"Marc\": {\n      \"age\": 35,\n      \"hobbies\": [\n        \"kayaking\",\n        \"mountaineering\"\n      ]\n    }\n  },\n  \"hobbies\": [\n    \"volleyball\",\n    \"drawing\",\n    \"hiking\"\n  ],\n  \"name\": \"Brigitte\"\n}",
    );

    try assertSort(
        allocator,
        "{ // this is a comment\n\"boolean\" : true,\n\"array\" : [\n// this is a second comment\n \"element1\", \"element2\"]\n}",
        "{ // this is a comment\n  \"array\": [\n    // this is a second comment\n    \"element1\",\n    \"element2\"\n  ],\n  \"boolean\": true\n}",
    );

    try assertSort(
        allocator,
        "{\n\"boolean\" : true, /* this is block comment starting on\nthe line where the comma is but ending on another line */\n\"array\" : []\n}",
        "{\n  \"array\": [],\n  \"boolean\": true /* this is block comment starting on\nthe line where the comma is but ending on another line */\n}",
    );

    try assertSort(
        allocator,
        "// comment appearing before\n\n{\n // some comment\n\"boolean\" : true,\n // some other comment\n\"numeric\" : 2,\n /* a third comment\n which is a block comment */\n\"array\": []\n}",
        "// comment appearing before\n{\n  /* a third comment\n which is a block comment */\n  \"array\": [],\n  // some comment\n  \"boolean\": true,\n  // some other comment\n  \"numeric\": 2\n}",
    );

    try assertSort(
        allocator,
        "[\n    {\n        \"hi\": 1\n    },\n\n    // some comment\n\n    {\n        \"b\" : 2,\n        \"a\" : 1\n    }\n]",
        "[\n  {\n    \"hi\": 1\n  },\n  // some comment\n  {\n    \"a\": 1,\n    \"b\": 2\n  }\n]",
    );
}
