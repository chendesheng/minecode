// Port of `node-jsonc-parser/src/test/format.test.ts`.

const std = @import("std");
const jsonc = @import("../main.zig");

fn assertFormat(input: []const u8, expected: []const u8, insert_spaces: bool, insert_final_newline: bool, keep_lines: bool) !void {
    const allocator = std.testing.allocator;
    var range: ?jsonc.Range = null;
    var owned_content: ?[]u8 = null;
    defer if (owned_content) |buf| allocator.free(buf);
    var content = input;

    if (std.mem.indexOfScalar(u8, input, '|')) |range_start| {
        if (std.mem.lastIndexOfScalar(u8, input, '|')) |range_end| {
            if (range_end > range_start) {
                owned_content = try std.mem.concat(allocator, u8, &.{
                    input[0..range_start],
                    input[range_start + 1 .. range_end],
                    input[range_end + 1 ..],
                });
                content = owned_content.?;
                range = .{ .offset = range_start, .length = @min(range_end - range_start, content.len - range_start) };
            }
        }
    }

    const edits = try jsonc.format(allocator, content, range, .{
        .tab_size = 2,
        .insert_spaces = insert_spaces,
        .insert_final_newline = insert_final_newline,
        .eol = "\n",
        .keep_lines = keep_lines,
    });
    defer jsonc.freeEdits(allocator, edits);

    var current = try allocator.dupe(u8, content);
    defer allocator.free(current);
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        const next = try jsonc.edit.applyEdit(allocator, current, e);
        allocator.free(current);
        current = next;
    }

    try std.testing.expectEqualStrings(expected, current);
}

test "jsonc-parser formatter: objects" {
    try assertFormat("{\"x\" : 1}", "{\n  \"x\": 1\n}", true, false, false);
    try assertFormat("{\"x\" : 1,  \"y\" : \"foo\", \"z\"  : true}", "{\n  \"x\": 1,\n  \"y\": \"foo\",\n  \"z\": true\n}", true, false, false);
    try assertFormat("{\"x\" : {    },  \"y\" : {}}", "{\n  \"x\": {},\n  \"y\": {}\n}", true, false, false);
    try assertFormat("{\"x\" : {  \"y\" : { \"z\"  : { }}, \"a\": true}}", "{\n  \"x\": {\n    \"y\": {\n      \"z\": {}\n    },\n    \"a\": true\n  }\n}", true, false, false);
}

test "jsonc-parser formatter: arrays" {
    try assertFormat("[\"[]\"]", "[\n  \"[]\"\n]", true, false, false);
    try assertFormat("[true,null,1.2]", "[\n  true,\n  null,\n  1.2\n]", true, false, false);
    try assertFormat("[      ]", "[]", true, false, false);
    try assertFormat("[ [], [ [ {} ], \"a\" ]  ]", "[\n  [],\n  [\n    [\n      {}\n    ],\n    \"a\"\n  ]\n]", true, false, false);
}

test "jsonc-parser formatter: syntax errors and empty lines" {
    try assertFormat("[ null  1.2 \"Hello\" ]", "[\n  null  1.2 \"Hello\"\n]", true, false, false);
    try assertFormat("{\"a\":\"b\"\"c\":\"d\" }", "{\n  \"a\": \"b\"\"c\": \"d\"\n}", true, false, false);
    try assertFormat("{\n\"a\": true,\n\n\"b\": true\n}", "{\n\t\"a\": true,\n\t\"b\": true\n}", false, false, false);
}

test "jsonc-parser formatter: comments" {
    try assertFormat("[ \n//comment\n\"foo\", \"bar\"\n] ", "[\n  //comment\n  \"foo\",\n  \"bar\"\n]", true, false, false);
    try assertFormat("[{\n        /*comment*/     \n\"foo\" : true\n}] ", "[\n  {\n    /*comment*/\n    \"foo\": true\n  }\n]", true, false, false);
    try assertFormat(" {  \n        \"a\": {}// comment    \n } ", "{\n  \"a\": {} // comment    \n}", true, false, false);
    try assertFormat("{ //comment\n}", "{ //comment\n}", true, false, false);
    try assertFormat(
        "{      \"a\": {}, /*comment*/    \n        /*comment*/ \"b\": {},    \n        \"c\": {/*comment*/}    } ",
        "{\n  \"a\": {}, /*comment*/\n  /*comment*/ \"b\": {},\n  \"c\": { /*comment*/}\n}",
        true,
        false,
        false,
    );
    try assertFormat(
        " {       \"d\": [\n             null\n        ] /*comment*/\n        ,\"e\": /*comment*/ [null] }",
        "{\n  \"d\": [\n    null\n  ] /*comment*/,\n  \"e\": /*comment*/ [\n    null\n  ]\n}",
        true,
        false,
        false,
    );
    try assertFormat(
        "{      \"a\": {} /*comment*/, /*comment*/   \n        /*comment*/ \"b\": {}  /*comment*/  } ",
        "{\n  \"a\": {} /*comment*/, /*comment*/\n  /*comment*/ \"b\": {} /*comment*/\n}",
        true,
        false,
        false,
    );
    try assertFormat("[ /*comment*/  /*comment*/   // comment \n]", "[ /*comment*/ /*comment*/ // comment \n]", true, false, false);
}

test "jsonc-parser formatter: ranges" {
    try assertFormat("{ \"a\": {},\n|\"b\": [null, null]|\n} ", "{ \"a\": {},\n\"b\": [\n  null,\n  null\n]\n} ", true, false, false);
    try assertFormat("{ \"a\": {},\n   |\"b\": [null],\n\"c\": {}\n}|", "{ \"a\": {},\n   \"b\": [\n    null\n  ],\n  \"c\": {}\n}", true, false, false);
    try assertFormat("{ \"a\": {},\n|  \"b\": [null],   \n\"c\": {}\n}|    ", "{ \"a\": {},\n\t\"b\": [\n\t\tnull\n\t],\n\t\"c\": {}\n}", false, false, false);
    try assertFormat("{ |\"a\" :| 1,\n  \"b\": 1\n}", "{ \"a\": 1,\n  \"b\": 1\n}", false, false, false);
}

test "jsonc-parser formatter: comments around non-line-breaking symbols and final newline" {
    try assertFormat(
        "{ \"a\": [ 1\n/* comment */\n, 2\n/* comment */\n]\n/* comment */\n,\n \"b\": true\n/* comment */\n}",
        "{\n  \"a\": [\n    1\n    /* comment */\n    ,\n    2\n    /* comment */\n  ]\n  /* comment */\n  ,\n  \"b\": true\n  /* comment */\n}",
        true,
        false,
        false,
    );
    try assertFormat(
        "{ \"a\":\n// comment\nnull,\n \"b\"\n// comment\n: null\n// comment\n}",
        "{\n  \"a\":\n  // comment\n  null,\n  \"b\"\n  // comment\n  : null\n  // comment\n}",
        true,
        false,
        false,
    );
    try assertFormat("{\"settings\": // This is some text\n{\n\"foo\": 1\n}\n}", "{\n  \"settings\": // This is some text\n  {\n    \"foo\": 1\n  }\n}", true, false, false);
    try assertFormat("a 1 b 1 3 true", "a 1 b 1 3 true", true, false, false);
    try assertFormat("{\n}", "{}\n", true, true, false);
}

test "jsonc-parser formatter: keepLines" {
    try assertFormat("{ \"array\": [1,2,3]\n}", "{ \"array\": [ 1, 2, 3 ]\n}", true, false, true);
    try assertFormat("{\"array\":\n [1,2,\n 3]\n}", "{ \"array\":\n  [ 1, 2,\n    3 ]\n}", true, false, true);
    try assertFormat("{\"settings\": // This is some text\n{\"foo\": 1}\n}", "{ \"settings\": // This is some text\n  { \"foo\": 1 }\n}", true, false, true);
    try assertFormat("{\"settings\":\n\n\n\n{\"foo\": 1}\n}", "{ \"settings\":\n\n\n\n  { \"foo\": 1 }\n}", true, false, true);
    try assertFormat(
        "{\"settings\":\n\n\n{\"foo\": 1} /* this is a multiline\ncomment */\n}",
        "{ \"settings\":\n\n\n  { \"foo\": 1 } /* this is a multiline\ncomment */\n}",
        true,
        false,
        true,
    );
    try assertFormat("{\"settings\"\n:\n{\"foo\"\n:\n1}\n}", "{ \"settings\"\n  :\n  { \"foo\"\n    :\n    1 }\n}", true, false, true);
    try assertFormat("{\n\n{\n\n\"array\"   : [1, 2\n3, 4]\n}\n}", "{\n\n  {\n\n    \"array\": [ 1, 2\n      3, 4 ]\n  }\n}", true, false, true);
    try assertFormat("{\n\n}\n\n{\n[\n]\n}", "{\n\n}\n\n{\n  [\n  ]\n}", true, false, true);
    try assertFormat("{\n}\n\n\n", "{\n}\n\n\n", true, false, true);
    try assertFormat("\n\n\n   // comment 1\n\n\n\n  /* comment 2 */\nconst", "\n\n\n// comment 1\n\n\n\n/* comment 2 */\nconst", true, false, true);
}

test "jsonc-parser formatter: UTF-8 multibyte text" {
    try assertFormat("{\"😀\" : \"日本語\",  \"é\" : 1}", "{\n  \"😀\": \"日本語\",\n  \"é\": 1\n}", true, false, false);
}
