// Port of `vscode-json-languageservice/src/test/parser.test.ts` plus explicit
// UTF-8/Unicode and ECMAScript regex compatibility tests.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const ErrorCode = ls_mod.types.ErrorCode;
const SchemaDraft = ls_mod.types.SchemaDraft;

fn expectValidSyntax(allocator: std.mem.Allocator, text: []const u8) !void {
    var ls = try ls_mod.getLanguageService(allocator, .{});
    defer ls.deinit();
    var doc = try TextDocument.create(allocator, "foo://bar/file.json", "json", 0, text);
    defer doc.deinit();
    var jd = try ls.parseJSONDocument(&doc);
    defer jd.deinit();
    try std.testing.expectEqual(@as(usize, 0), jd.syntax_errors.len);
}

fn expectInvalidSyntax(allocator: std.mem.Allocator, text: []const u8, expected_codes: []const ErrorCode) !void {
    var ls = try ls_mod.getLanguageService(allocator, .{});
    defer ls.deinit();
    var doc = try TextDocument.create(allocator, "foo://bar/file.json", "json", 0, text);
    defer doc.deinit();
    var jd = try ls.parseJSONDocument(&doc);
    defer jd.deinit();
    if (expected_codes.len == 0) {
        try std.testing.expect(jd.syntax_errors.len > 0);
    } else {
        try std.testing.expectEqual(expected_codes.len, jd.syntax_errors.len);
        for (expected_codes, jd.syntax_errors) |exp, act| {
            try std.testing.expectEqual(@backingInt(exp), act.code.?);
        }
    }
    try std.testing.expect(!std.mem.eql(u8, jd.syntax_errors[0].message, "Invalid JSON"));
}

fn validateWithSchema(allocator: std.mem.Allocator, text: []const u8, schema_json: []const u8) ![]ls_mod.Diagnostic {
    var ls = try ls_mod.getLanguageService(allocator, .{});
    defer ls.deinit();
    var doc = try TextDocument.create(allocator, "foo://bar/file.json", "json", 0, text);
    defer doc.deinit();
    var jd = try ls.parseJSONDocument(&doc);
    defer jd.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var parsed = (try jsonc.parse(arena.allocator(), schema_json, null, .{})).?;
    const sv = try ls_mod.schema.SchemaValue.fromJsonValue(arena.allocator(), parsed);
    parsed.deinit(arena.allocator());
    const obj = (try ls_mod.schema.asSchema(arena.allocator(), sv)).?;

    return (try jd.validate(allocator, &doc, obj, .Warning, .v7, null)) orelse try allocator.alloc(ls_mod.Diagnostic, 0);
}

test "parser: syntax validation for objects, arrays, strings, numbers, comments" {
    const allocator = std.testing.allocator;
    try expectValidSyntax(allocator, "");
    try expectValidSyntax(allocator, "   \n\n/*hello*/  ");
    try expectValidSyntax(allocator, "{}");
    try expectValidSyntax(allocator, "{\"key1\": true, \"key2\": 3, \"key3\": [null], \"key4\": { \"nested\": {}}}");
    try expectValidSyntax(allocator, "[0, -1, 186.1, 0.123, -1.583e+4, 1.583E-4, 5e8]");
    try expectValidSyntax(allocator, "{ \"//\": \"comment1\", \"//\": \"comment2\" }");

    try expectInvalidSyntax(allocator, "*", &.{});
    try expectInvalidSyntax(allocator, "{}[]", &.{});
    try expectInvalidSyntax(allocator, "{\"key\" 3}", &.{.ColonExpected});
    try expectInvalidSyntax(allocator, "{\"key\":3 \"key2\": 4}", &.{.CommaExpected});
    try expectInvalidSyntax(allocator, "{\"key\":42, }", &.{.TrailingComma});
    try expectInvalidSyntax(allocator, "{\"key:42", &.{ .UnexpectedEndOfString, .ColonExpected });
    try expectInvalidSyntax(allocator, "[,]", &.{.ValueExpected});
    try expectInvalidSyntax(allocator, "[1, ]", &.{.TrailingComma});
    try expectInvalidSyntax(allocator, "[[]", &.{.CommaOrCloseBacketExpected});
    try expectInvalidSyntax(allocator, "\"\tabc\"", &.{.InvalidCharacter});
    try expectInvalidSyntax(allocator, "{ \"regularKey\": \"value1\", \"regularKey\": \"value2\" }", &.{ .DuplicateKey, .DuplicateKey });
}

test "parser: AST node lookup and paths" {
    const allocator = std.testing.allocator;
    var ls = try ls_mod.getLanguageService(allocator, .{});
    defer ls.deinit();

    var doc = try TextDocument.create(allocator, "foo://bar/file.json", "json", 0, "{\"key\":[{\"key2\":42}]}");
    defer doc.deinit();
    var jd = try ls.parseJSONDocument(&doc);
    defer jd.deinit();

    const node = jd.getNodeFromOffset(17, false).?;
    const path = try ls_mod.parser.getNodePath(allocator, node);
    defer {
        for (path) |seg| {
            if (seg == .property) allocator.free(seg.property);
        }
        allocator.free(path);
    }
    try std.testing.expectEqual(@as(usize, 3), path.len);
    try std.testing.expectEqualStrings("key", path[0].property);
    try std.testing.expectEqual(@as(i64, 0), path[1].index);
    try std.testing.expectEqualStrings("key2", path[2].property);
}

test "parser: format validators and regex patterns" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { doc: []const u8, schema: []const u8, errs: usize }{
        .{ .doc = "{\"one\":\"http://foo/bar\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"uri\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"//foo/bar\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"uri\"}}}", .errs = 1 },
        .{ .doc = "{\"one\":\"//foo/bar\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"uri-reference\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"code.visualstudio.com\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"hostname\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"127.0.0.1\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"ipv4\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"1916:0:0:0:0:F00:1:81AE\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"ipv6\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"foo@bar.com\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"email\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"#FF00FF\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"color-hex\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"1985-04-12T23:20:50.52Z\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"format\":\"date-time\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"test\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"pattern\":\"(?i)^TEST$\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"test\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"pattern\":\"^[\\\\p{Letter}]+$\"}}}", .errs = 0 },
        .{ .doc = "{\"one\":\"test\"}", .schema = "{\"properties\":{\"one\":{\"type\":\"string\",\"pattern\":\"*+ (invalid pattern)\"}}}", .errs = 0 },
    };
    for (cases) |c| {
        const diags = try validateWithSchema(allocator, c.doc, c.schema);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(c.errs, diags.len);
    }
}

test "parser: Unicode UTF-8 byte ranges, BOM, CRLF, astral chars, combining marks, lone surrogates" {
    const allocator = std.testing.allocator;

    // 1. UTF-8 byte offsets for accented chars, combining marks, and 4-byte emoji
    {
        const text = "{\"a\": \"café😀e\u{0301}\", \"bad\": 123}";
        const diags = try validateWithSchema(allocator, text, "{\"properties\":{\"bad\":{\"type\":\"string\"}}}");
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        const expected_byte_col = std.mem.indexOf(u8, text, "123").?;
        try std.testing.expectEqual(@as(u32, 0), diags[0].range.start.line);
        try std.testing.expectEqual(@as(u32, @intCast(expected_byte_col)), diags[0].range.start.character);
        try std.testing.expectEqual(@as(u32, @intCast(expected_byte_col + 3)), diags[0].range.end.character);
    }

    // 2. UTF-8 BOM produces a syntax diagnostic (never panics); CRLF tracks line/column accurately
    {
        const bom_text = "\xEF\xBB\xBF{\r\n  \"😀\": 1,\r\n  \"x\": true\r\n}";
        var ls_bom = try ls_mod.getLanguageService(allocator, .{});
        defer ls_bom.deinit();
        var doc_bom = try TextDocument.create(allocator, "test://bom.json", "json", 0, bom_text);
        defer doc_bom.deinit();
        var jd_bom = try ls_bom.parseJSONDocument(&doc_bom);
        defer jd_bom.deinit();
        try std.testing.expect(jd_bom.syntax_errors.len > 0);
    }
    {
        const text = "{\r\n  \"😀\": 1,\r\n  \"x\": true\r\n}";
        const diags = try validateWithSchema(allocator, text, "{\"properties\":{\"x\":{\"type\":\"string\"}}}");
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        try std.testing.expectEqual(@as(u32, 2), diags[0].range.start.line);
        try std.testing.expectEqual(@as(u32, 7), diags[0].range.start.character);
    }

    // 3. Astral character minLength/maxLength counts Unicode code points (1, not 2 UTF-16 units or 4 UTF-8 bytes)
    {
        const diags = try validateWithSchema(allocator, "\"😀\"", "{\"type\":\"string\",\"minLength\":1,\"maxLength\":1}");
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 0), diags.len);
    }

    // 4. Surrogate pairs and lone surrogates in JSON string escapes do not crash or leak
    {
        var ls = try ls_mod.getLanguageService(allocator, .{});
        defer ls.deinit();
        var doc = try TextDocument.create(allocator, "test://u.json", "json", 0, "{\"pair\":\"\\uD83D\\uDE00\",\"lone\":\"\\uD800\"}");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        try std.testing.expectEqual(@as(usize, 0), jd.syntax_errors.len);
        const props = jd.root.?.properties();
        try std.testing.expectEqualStrings("😀", props[0].valueNode().?.stringValue());
    }

    // 5. Invalid UTF-8 bytes in input never panic
    {
        var ls = try ls_mod.getLanguageService(allocator, .{});
        defer ls.deinit();
        var doc = try TextDocument.create(allocator, "test://badutf8.json", "json", 0, "{\"k\": \"\xFF\xFE\"}");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        try std.testing.expect(jd.root != null);
    }
}

test "regex: ECMAScript compatibility (^/$ no multiline, ASCII \\d/\\w, \\uXXXX, [], [^], [ inside [...])" {
    const allocator = std.testing.allocator;
    const strings = ls_mod.strings_util;

    // ^ and $ match string boundaries only, not interior newlines
    {
        const re = strings.extendedRegExp(allocator, "^abc$").?;
        defer re.deinit();
        try std.testing.expect(re.testMatch("abc"));
        try std.testing.expect(!re.testMatch("abc\n"));
        try std.testing.expect(!re.testMatch("\nabc"));
    }
    // ASCII \d rejects Arabic-Indic digits
    {
        const re = strings.extendedRegExp(allocator, "^\\d+$").?;
        defer re.deinit();
        try std.testing.expect(re.testMatch("12345"));
        try std.testing.expect(!re.testMatch("١٢٣"));
    }
    // \uXXXX and \u{...}
    {
        const re = strings.extendedRegExp(allocator, "^\\u0041\\u{1F600}$").?;
        defer re.deinit();
        try std.testing.expect(re.testMatch("A😀"));
        try std.testing.expect(!re.testMatch("B😀"));
    }
    // Empty class [] never matches, [^] matches anything including newline
    {
        const re_empty = strings.extendedRegExp(allocator, "[]").?;
        defer re_empty.deinit();
        try std.testing.expect(!re_empty.testMatch("a"));

        const re_any = strings.extendedRegExp(allocator, "^[^]$").?;
        defer re_any.deinit();
        try std.testing.expect(re_any.testMatch("\n"));
    }
    // Literal [ inside [...]
    {
        const re = strings.extendedRegExp(allocator, "^[a[b]$").?;
        defer re.deinit();
        try std.testing.expect(re.testMatch("["));
        try std.testing.expect(re.testMatch("a"));
    }
}
