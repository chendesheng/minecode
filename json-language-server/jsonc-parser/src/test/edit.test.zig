// Port of `node-jsonc-parser/src/test/edit.test.ts`.

const std = @import("std");
const jsonc = @import("../main.zig");

const default_fmt: jsonc.FormattingOptions = .{
    .insert_spaces = true,
    .tab_size = 2,
    .eol = "\n",
    .keep_lines = false,
};

const default_opts: jsonc.ModificationOptions = .{
    .formatting_options = default_fmt,
};

fn assertEdit(content: []const u8, edits: []const jsonc.Edit, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var current = try allocator.dupe(u8, content);
    defer allocator.free(current);
    var last_edit_offset = current.len;
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        try std.testing.expect(e.offset + e.length <= current.len);
        try std.testing.expect(last_edit_offset >= e.offset + e.length);
        last_edit_offset = e.offset;
        const next = try jsonc.edit.applyEdit(allocator, current, e);
        allocator.free(current);
        current = next;
    }
    try std.testing.expectEqualStrings(expected, current);
}

fn checkModify(content: []const u8, path: []const jsonc.Segment, value: ?jsonc.JsonValue, opts: jsonc.ModificationOptions, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const edits = try jsonc.modify(allocator, content, path, value, opts);
    defer jsonc.freeEdits(allocator, edits);
    try assertEdit(content, edits, expected);
}

fn checkModifyJson(content: []const u8, path: []const jsonc.Segment, value_json: []const u8, opts: jsonc.ModificationOptions, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var val = (try jsonc.parse(allocator, value_json, null, .{})).?;
    defer val.deinit(allocator);
    try checkModify(content, path, val, opts, expected);
}

test "jsonc-parser edits: set property" {
    try checkModify("{\n  \"x\": \"y\"\n}", &.{.{ .property = "x" }}, .{ .string = "bar" }, default_opts, "{\n  \"x\": \"bar\"\n}");
    try checkModify("true", &.{}, .{ .string = "bar" }, default_opts, "\"bar\"");
    try checkModifyJson("{\n  \"x\": \"y\"\n}", &.{.{ .property = "x" }}, "{\"key\": true}", default_opts, "{\n  \"x\": {\n    \"key\": true\n  }\n}");
    try checkModify("{\n  \"a\": \"b\",  \"x\": \"y\"\n}", &.{.{ .property = "a" }}, .null, default_opts, "{\n  \"a\": null,  \"x\": \"y\"\n}");
}

test "jsonc-parser edits: insert property" {
    try checkModify("{}", &.{.{ .property = "foo" }}, .{ .string = "bar" }, default_opts, "{\n  \"foo\": \"bar\"\n}");
    try checkModify("{}", &.{ .{ .property = "foo" }, .{ .property = "foo2" } }, .{ .string = "bar" }, default_opts, "{\n  \"foo\": {\n    \"foo2\": \"bar\"\n  }\n}");
    try checkModify("{\n}", &.{.{ .property = "foo" }}, .{ .string = "bar" }, default_opts, "{\n  \"foo\": \"bar\"\n}");
    try checkModify("  {\n  }", &.{.{ .property = "foo" }}, .{ .string = "bar" }, default_opts, "  {\n    \"foo\": \"bar\"\n  }");
    try checkModify("{\n  \"x\": \"y\"\n}", &.{.{ .property = "foo" }}, .{ .string = "bar" }, default_opts, "{\n  \"x\": \"y\",\n  \"foo\": \"bar\"\n}");
    try checkModify("{\n  \"x\": \"y\"\n}", &.{.{ .property = "e" }}, .{ .string = "null" }, default_opts, "{\n  \"x\": \"y\",\n  \"e\": \"null\"\n}");
    try checkModify("{\n  \"x\": \"y\"\n}", &.{.{ .property = "x" }}, .{ .string = "bar" }, default_opts, "{\n  \"x\": \"bar\"\n}");

    const nested = "{\n  \"x\": {\n    \"a\": 1,\n    \"b\": true\n  }\n}\n";
    try checkModify(nested, &.{.{ .property = "x" }}, .{ .string = "bar" }, default_opts, "{\n  \"x\": \"bar\"\n}\n");
    try checkModify(nested, &.{ .{ .property = "x" }, .{ .property = "b" } }, .{ .string = "bar" }, default_opts, "{\n  \"x\": {\n    \"a\": 1,\n    \"b\": \"bar\"\n  }\n}\n");

    const Idx = struct {
        fn zero(_: ?*anyopaque, _: []const []const u8) usize {
            return 0;
        }
        fn one(_: ?*anyopaque, _: []const []const u8) usize {
            return 1;
        }
        fn two(_: ?*anyopaque, _: []const []const u8) usize {
            return 2;
        }
    };
    try checkModify(nested, &.{ .{ .property = "x" }, .{ .property = "c" } }, .{ .string = "bar" }, .{ .formatting_options = default_fmt, .get_insertion_index = Idx.zero }, "{\n  \"x\": {\n    \"c\": \"bar\",\n    \"a\": 1,\n    \"b\": true\n  }\n}\n");
    try checkModify(nested, &.{ .{ .property = "x" }, .{ .property = "c" } }, .{ .string = "bar" }, .{ .formatting_options = default_fmt, .get_insertion_index = Idx.one }, "{\n  \"x\": {\n    \"a\": 1,\n    \"c\": \"bar\",\n    \"b\": true\n  }\n}\n");
    try checkModify(nested, &.{ .{ .property = "x" }, .{ .property = "c" } }, .{ .string = "bar" }, .{ .formatting_options = default_fmt, .get_insertion_index = Idx.two }, "{\n  \"x\": {\n    \"a\": 1,\n    \"b\": true,\n    \"c\": \"bar\"\n  }\n}\n");
    try checkModify(nested, &.{.{ .property = "c" }}, .{ .string = "bar" }, default_opts, "{\n  \"x\": {\n    \"a\": 1,\n    \"b\": true\n  },\n  \"c\": \"bar\"\n}\n");

    try checkModify("{\n  \"a\": [\n    {\n    } \n  ]  \n}", &.{.{ .property = "foo" }}, .{ .string = "bar" }, default_opts, "{\n  \"a\": [\n    {\n    } \n  ],\n  \"foo\": \"bar\"\n}");
    try checkModify("", &.{ .{ .property = "foo" }, .{ .index = 0 } }, .{ .string = "bar" }, default_opts, "{\n  \"foo\": [\n    \"bar\"\n  ]\n}");
    try checkModify("//comment", &.{ .{ .property = "foo" }, .{ .index = 0 } }, .{ .string = "bar" }, default_opts, "{\n  \"foo\": [\n    \"bar\"\n  ]\n} //comment");
}

test "jsonc-parser edits: remove property" {
    try checkModify("{\n  \"x\": \"y\"\n}", &.{.{ .property = "x" }}, null, default_opts, "{\n}");
    try checkModify("{\n  \"x\": \"y\", \"a\": []\n}", &.{.{ .property = "x" }}, null, default_opts, "{\n  \"a\": []\n}");
    try checkModify("{\n  \"x\": \"y\", \"a\": []\n}", &.{.{ .property = "a" }}, null, default_opts, "{\n  \"x\": \"y\"\n}");
}

test "jsonc-parser edits: arrays" {
    const content = "{\n  \"x\": [1, 2, 3],\n  \"y\": 0\n}";
    try checkModify(content, &.{ .{ .property = "x" }, .{ .index = 0 } }, .{ .number = 6 }, default_opts, "{\n  \"x\": [6, 2, 3],\n  \"y\": 0\n}");
    try checkModify(content, &.{ .{ .property = "x" }, .{ .index = 1 } }, .{ .number = 5 }, default_opts, "{\n  \"x\": [1, 5, 3],\n  \"y\": 0\n}");
    try checkModify(content, &.{ .{ .property = "x" }, .{ .index = 2 } }, .{ .number = 4 }, default_opts, "{\n  \"x\": [1, 2, 4],\n  \"y\": 0\n}");
    try checkModify(content, &.{ .{ .property = "x" }, .{ .index = 3 } }, .{ .number = 3 }, default_opts, "{\n  \"x\": [\n    1,\n    2,\n    3,\n    3\n  ],\n  \"y\": 0\n}");

    try checkModify("[\n  2,\n  3\n]", &.{.{ .index = 0 }}, .{ .number = 1 }, .{ .formatting_options = default_fmt, .is_array_insertion = true }, "[\n  1,\n  2,\n  3\n]");
    try checkModify("[\n]", &.{.{ .index = 0 }}, .{ .number = 1 }, default_opts, "[\n  1\n]");
    try checkModify("[\n  1,\n  3\n]", &.{.{ .index = 1 }}, .{ .number = 2 }, .{ .formatting_options = default_fmt, .is_array_insertion = true }, "[\n  1,\n  2,\n  3\n]");
    try checkModify("[\n]", &.{.{ .index = 1 }}, .{ .number = 1 }, default_opts, "[\n  1\n]");
    try checkModify("[\n  1,\n  2\n]", &.{.{ .index = 2 }}, .{ .number = 3 }, default_opts, "[\n  1,\n  2,\n  3\n]");
    try checkModify("[\n]", &.{.{ .index = -1 }}, .{ .string = "bar" }, default_opts, "[\n  \"bar\"\n]");
    try checkModify("[\n  1,\n  2\n]", &.{.{ .index = -1 }}, .{ .string = "bar" }, default_opts, "[\n  1,\n  2,\n  \"bar\"\n]");
    try checkModify("[\n  1\n]", &.{.{ .index = 0 }}, null, default_opts, "[]");
    try checkModify("[\n  1,\n  2,\n  3\n]", &.{.{ .index = 1 }}, null, default_opts, "[\n  1,\n  3\n]");
    try checkModify("[\n  1,\n  2,\n  \"bar\"\n]", &.{.{ .index = 2 }}, null, default_opts, "[\n  1,\n  2\n]");
    try checkModify("[\n  1,\n  \"foo\",\n  \"bar\",\n]", &.{.{ .index = 2 }}, null, default_opts, "[\n  1,\n  \"foo\"\n]");
    try checkModify("// This is a comment\n[\n  1,\n  \"foo\",\n  \"bar\"\n]", &.{.{ .index = 2 }}, null, default_opts, "// This is a comment\n[\n  1,\n  \"foo\"\n]");
}

test "jsonc-parser edits: without formatting and keepLines" {
    const content = "{\n  \"x\": [1, 2, 3],\n  \"y\": 0\n}";
    try checkModifyJson(content, &.{ .{ .property = "x" }, .{ .index = 0 } }, "{\"a\": 1, \"b\": 2}", default_opts, "{\n  \"x\": [{\n      \"a\": 1,\n      \"b\": 2\n    }, 2, 3],\n  \"y\": 0\n}");
    try checkModifyJson(content, &.{ .{ .property = "x" }, .{ .index = 0 } }, "{\"a\": 1, \"b\": 2}", .{ .formatting_options = null }, "{\n  \"x\": [{\"a\":1,\"b\":2}, 2, 3],\n  \"y\": 0\n}");
    var keep_fmt = default_fmt;
    keep_fmt.keep_lines = true;
    try checkModify("{}", &.{ .{ .property = "foo" }, .{ .property = "foo2" } }, .{ .string = "bar" }, .{ .formatting_options = keep_fmt }, "{\n  \"foo\": {\n    \"foo2\": \"bar\"\n  }\n}");
}

test "jsonc-parser applyEdits: ordering and overlap" {
    const allocator = std.testing.allocator;
    const result = try jsonc.applyEdits(allocator, "abcdef", &.{
        .{ .offset = 4, .length = 1, .content = "E" },
        .{ .offset = 1, .length = 2, .content = "BC" },
    });
    defer allocator.free(result);
    try std.testing.expectEqualStrings("aBCdEf", result);

    try std.testing.expectError(error.OverlappingEdit, jsonc.applyEdits(allocator, "abcdef", &.{
        .{ .offset = 1, .length = 3, .content = "x" },
        .{ .offset = 2, .length = 1, .content = "y" },
    }));
}
