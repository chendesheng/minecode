// Port of `node-jsonc-parser/src/test/json.test.ts`.
//
// Includes explicit UTF-8, surrogate pair, unpaired surrogate (U+FFFD), and
// invalid raw UTF-8 coverage.

const std = @import("std");
const jsonc = @import("../main.zig");
const SyntaxKind = jsonc.SyntaxKind;
const ScanError = jsonc.ScanError;
const ParseError = jsonc.ParseError;
const ParseErrorCode = jsonc.ParseErrorCode;
const ParseOptions = jsonc.ParseOptions;
const Segment = jsonc.Segment;
const NodeType = jsonc.NodeType;

fn assertKinds(text: []const u8, kinds: []const SyntaxKind) !void {
    var sc = jsonc.createScanner(std.testing.allocator, text, false);
    defer sc.deinit();
    var idx: usize = 0;
    while (true) {
        const kind = sc.scan();
        if (kind == .EOF) break;
        try std.testing.expect(idx < kinds.len);
        try std.testing.expectEqual(kinds[idx], kind);
        try std.testing.expectEqual(ScanError.None, sc.getTokenError());
        idx += 1;
    }
    try std.testing.expectEqual(kinds.len, idx);
}

fn assertScanError(text: []const u8, scan_error: ScanError, kinds: []const SyntaxKind) !void {
    var sc = jsonc.createScanner(std.testing.allocator, text, false);
    defer sc.deinit();
    _ = sc.scan();
    try std.testing.expectEqual(kinds[0], sc.getToken());
    try std.testing.expectEqual(scan_error, sc.getTokenError());
    var idx: usize = 1;
    while (true) {
        const kind = sc.scan();
        if (kind == .EOF) break;
        try std.testing.expect(idx < kinds.len);
        try std.testing.expectEqual(kinds[idx], kind);
        idx += 1;
    }
    try std.testing.expectEqual(kinds.len, idx);
}

fn assertValidParse(input: []const u8, expected_json: []const u8, options: ParseOptions) !void {
    const allocator = std.testing.allocator;
    var errors: std.ArrayListUnmanaged(ParseError) = .empty;
    defer errors.deinit(allocator);
    var actual = try jsonc.parse(allocator, input, &errors, options);
    defer if (actual) |*v| v.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), errors.items.len);

    var expected = (try jsonc.parse(allocator, expected_json, null, .{})).?;
    defer expected.deinit(allocator);
    try std.testing.expect(actual != null);
    try std.testing.expect(actual.?.eql(expected));
}

fn assertInvalidParse(input: []const u8, expected_json: ?[]const u8, options: ParseOptions) !void {
    const allocator = std.testing.allocator;
    var errors: std.ArrayListUnmanaged(ParseError) = .empty;
    defer errors.deinit(allocator);
    var actual = try jsonc.parse(allocator, input, &errors, options);
    defer if (actual) |*v| v.deinit(allocator);
    try std.testing.expect(errors.items.len > 0);
    if (expected_json) |ej| {
        var expected = (try jsonc.parse(allocator, ej, null, .{})).?;
        defer expected.deinit(allocator);
        try std.testing.expect(actual != null);
        try std.testing.expect(actual.?.eql(expected));
    } else {
        try std.testing.expect(actual == null);
    }
}

fn assertLocation(input_with_cursor: []const u8, expected_segments: []const Segment, expected_node_type: ?NodeType, expected_is_at_key: bool) !void {
    const allocator = std.testing.allocator;
    const offset = std.mem.indexOfScalar(u8, input_with_cursor, '|').?;
    const input = try std.mem.concat(allocator, u8, &.{ input_with_cursor[0..offset], input_with_cursor[offset + 1 ..] });
    defer allocator.free(input);

    var loc = try jsonc.getLocation(allocator, input, offset);
    defer loc.deinit(allocator);
    try std.testing.expectEqual(expected_segments.len, loc.path.len);
    for (expected_segments, loc.path) |e, a| {
        try std.testing.expect(e.eql(a));
    }
    const actual_type: ?NodeType = if (loc.previous_node) |n| n.type else null;
    try std.testing.expectEqual(expected_node_type, actual_type);
    try std.testing.expectEqual(expected_is_at_key, loc.is_at_property_key);
}

fn assertMatchesLocation(input_with_cursor: []const u8, pattern: []const Segment, expected: bool) !void {
    const allocator = std.testing.allocator;
    const offset = std.mem.indexOfScalar(u8, input_with_cursor, '|').?;
    const input = try std.mem.concat(allocator, u8, &.{ input_with_cursor[0..offset], input_with_cursor[offset + 1 ..] });
    defer allocator.free(input);

    var loc = try jsonc.getLocation(allocator, input, offset);
    defer loc.deinit(allocator);
    try std.testing.expectEqual(expected, loc.matches(pattern));
}

test "jsonc-parser scanner: tokens" {
    try assertKinds("{", &.{.OpenBraceToken});
    try assertKinds("}", &.{.CloseBraceToken});
    try assertKinds("[", &.{.OpenBracketToken});
    try assertKinds("]", &.{.CloseBracketToken});
    try assertKinds(":", &.{.ColonToken});
    try assertKinds(",", &.{.CommaToken});
}

test "jsonc-parser scanner: comments" {
    try assertKinds("// this is a comment", &.{.LineCommentTrivia});
    try assertKinds("// this is a comment\n", &.{ .LineCommentTrivia, .LineBreakTrivia });
    try assertKinds("/* this is a comment*/", &.{.BlockCommentTrivia});
    try assertKinds("/* this is a \r\ncomment*/", &.{.BlockCommentTrivia});
    try assertKinds("/* this is a \ncomment*/", &.{.BlockCommentTrivia});

    try assertScanError("/* this is a", .UnexpectedEndOfComment, &.{.BlockCommentTrivia});
    try assertScanError("/* this is a \ncomment", .UnexpectedEndOfComment, &.{.BlockCommentTrivia});
    try assertScanError("/*", .UnexpectedEndOfComment, &.{.BlockCommentTrivia});
    try assertKinds("/ ttt", &.{ .Unknown, .Trivia, .Unknown });
}

test "jsonc-parser scanner: strings and UTF-8/surrogates" {
    try assertKinds("\"test\"", &.{.StringLiteral});
    try assertKinds("\"\\\"\"", &.{.StringLiteral});
    try assertKinds("\"\\/\"", &.{.StringLiteral});
    try assertKinds("\"\\b\"", &.{.StringLiteral});
    try assertKinds("\"\\f\"", &.{.StringLiteral});
    try assertKinds("\"\\n\"", &.{.StringLiteral});
    try assertKinds("\"\\r\"", &.{.StringLiteral});
    try assertKinds("\"\\t\"", &.{.StringLiteral});
    try assertKinds("\"\u{88ff}\"", &.{.StringLiteral});
    try assertKinds("\"\u{200b}\u{2028}\"", &.{.StringLiteral});
    try assertScanError("\"\\v\"", .InvalidEscapeCharacter, &.{.StringLiteral});
    try assertScanError("\"test", .UnexpectedEndOfString, &.{.StringLiteral});
    try assertScanError("\"test\n\"", .UnexpectedEndOfString, &.{ .StringLiteral, .LineBreakTrivia, .StringLiteral });
    try assertScanError("\"\t\"", .InvalidCharacter, &.{.StringLiteral});
    try assertScanError("\"\t \"", .InvalidCharacter, &.{.StringLiteral});
    try assertScanError("\"\x00 \"", .InvalidCharacter, &.{.StringLiteral});

    // Valid surrogate pair decodes to astral UTF-8 scalar (U+1F600 = 😀)
    {
        var sc = jsonc.createScanner(std.testing.allocator, "\"\\uD83D\\uDE00\"", false);
        defer sc.deinit();
        try std.testing.expectEqual(SyntaxKind.StringLiteral, sc.scan());
        try std.testing.expectEqual(ScanError.None, sc.getTokenError());
        try std.testing.expectEqualStrings("😀", sc.getTokenValue());
    }
    // Unpaired high and low surrogate escapes decode to U+FFFD
    {
        var sc = jsonc.createScanner(std.testing.allocator, "\"\\uD83Dx\\uDE00\"", false);
        defer sc.deinit();
        try std.testing.expectEqual(SyntaxKind.StringLiteral, sc.scan());
        try std.testing.expectEqual(ScanError.None, sc.getTokenError());
        try std.testing.expectEqualStrings("\xEF\xBF\xBDx\xEF\xBF\xBD", sc.getTokenValue());
    }
    // Invalid raw UTF-8 inside string produces InvalidCharacter and replaces with U+FFFD
    {
        var sc = jsonc.createScanner(std.testing.allocator, "\"a\xFFb\"", false);
        defer sc.deinit();
        try std.testing.expectEqual(SyntaxKind.StringLiteral, sc.scan());
        try std.testing.expectEqual(ScanError.InvalidCharacter, sc.getTokenError());
        try std.testing.expectEqualStrings("a\xEF\xBF\xBDb", sc.getTokenValue());
    }
    // Invalid raw UTF-8 inside comment produces InvalidCharacter without panicking
    {
        var sc = jsonc.createScanner(std.testing.allocator, "// bad \xFE byte\n", false);
        defer sc.deinit();
        try std.testing.expectEqual(SyntaxKind.LineCommentTrivia, sc.scan());
        try std.testing.expectEqual(ScanError.InvalidCharacter, sc.getTokenError());
    }
}

test "jsonc-parser scanner: numbers, keywords, trivia" {
    try assertKinds("0", &.{.NumericLiteral});
    try assertKinds("0.1", &.{.NumericLiteral});
    try assertKinds("-0.1", &.{.NumericLiteral});
    try assertKinds("-1", &.{.NumericLiteral});
    try assertKinds("1", &.{.NumericLiteral});
    try assertKinds("123456789", &.{.NumericLiteral});
    try assertKinds("10", &.{.NumericLiteral});
    try assertKinds("90", &.{.NumericLiteral});
    try assertKinds("90E+123", &.{.NumericLiteral});
    try assertKinds("90e+123", &.{.NumericLiteral});
    try assertKinds("90e-123", &.{.NumericLiteral});
    try assertKinds("90E-123", &.{.NumericLiteral});
    try assertKinds("90E123", &.{.NumericLiteral});
    try assertKinds("90e123", &.{.NumericLiteral});
    try assertKinds("01", &.{ .NumericLiteral, .NumericLiteral });
    try assertKinds("-01", &.{ .NumericLiteral, .NumericLiteral });
    try assertKinds("-", &.{.Unknown});
    try assertKinds(".0", &.{.Unknown});

    try assertKinds("true", &.{.TrueKeyword});
    try assertKinds("false", &.{.FalseKeyword});
    try assertKinds("null", &.{.NullKeyword});
    try assertKinds("true false null", &.{ .TrueKeyword, .Trivia, .FalseKeyword, .Trivia, .NullKeyword });
    try assertKinds("nulllll", &.{.Unknown});
    try assertKinds("True", &.{.Unknown});
    try assertKinds("foo-bar", &.{.Unknown});
    try assertKinds("foo bar", &.{ .Unknown, .Trivia, .Unknown });
    try assertKinds("false//hello", &.{ .FalseKeyword, .LineCommentTrivia });

    try assertKinds(" ", &.{.Trivia});
    try assertKinds("  \t  ", &.{.Trivia});
    try assertKinds("  \t  \n  \t  ", &.{ .Trivia, .LineBreakTrivia, .Trivia });
    try assertKinds("\r\n", &.{.LineBreakTrivia});
    try assertKinds("\r", &.{.LineBreakTrivia});
    try assertKinds("\n", &.{.LineBreakTrivia});
    try assertKinds("\n\r", &.{ .LineBreakTrivia, .LineBreakTrivia });
    try assertKinds("\n   \n", &.{ .LineBreakTrivia, .Trivia, .LineBreakTrivia });
}

test "jsonc-parser parse: literals, objects, arrays, options" {
    try assertValidParse("true", "true", .{});
    try assertValidParse("false", "false", .{});
    try assertValidParse("null", "null", .{});
    try assertValidParse("\"foo\"", "\"foo\"", .{});
    {
        var v = (try jsonc.parse(std.testing.allocator, "\"\\\"-\\\\-\\/-\\b-\\f-\\n-\\r-\\t\"", null, .{})).?;
        defer v.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("\"-\\-/-\x08-\x0C-\n-\r-\t", v.string);
    }
    {
        var v = (try jsonc.parse(std.testing.allocator, "\"\\u00DC\"", null, .{})).?;
        defer v.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("Ü", v.string);
    }
    try assertValidParse("9", "9", .{});
    try assertValidParse("-9", "-9", .{});
    try assertValidParse("0.129", "0.129", .{});
    try assertValidParse("23e3", "23000", .{});
    try assertValidParse("1.2E+3", "1200", .{});
    try assertValidParse("1.2E-3 // comment", "0.0012", .{});

    try assertValidParse("{}", "{}", .{});
    try assertValidParse("{ \"foo\": true }", "{\"foo\":true}", .{});
    try assertValidParse("{ \"bar\": 8, \"xoo\": \"foo\" }", "{\"bar\":8,\"xoo\":\"foo\"}", .{});
    try assertValidParse("{ \"hello\": [], \"world\": {} }", "{\"hello\":[],\"world\":{}}", .{});
    try assertValidParse("{ \"foo\": /*hello*/true }", "{\"foo\":true}", .{});
    try assertValidParse("{ \"\": true }", "{\"\":true}", .{});
    try assertValidParse("[ [],  [ [] ]]", "[[],[[]]]", .{});

    try assertInvalidParse("{,}", "{}", .{});
    try assertInvalidParse("{ \"foo\": true, }", "{\"foo\":true}", .{});
    try assertInvalidParse("{ \"bar\": 8 \"xoo\": \"foo\" }", "{\"bar\":8,\"xoo\":\"foo\"}", .{});
    try assertInvalidParse("{ ,\"bar\": 8 }", "{\"bar\":8}", .{});
    try assertInvalidParse("{ ,\"bar\": 8, \"foo\" }", "{\"bar\":8}", .{});
    try assertInvalidParse("{ \"bar\": 8, \"foo\": }", "{\"bar\":8}", .{});
    try assertInvalidParse("{ 8, \"foo\": 9 }", "{\"foo\":9}", .{});
    try assertInvalidParse("[,]", "[]", .{});
    try assertInvalidParse("[ 1 2, 3 ]", "[1,2,3]", .{});
    try assertInvalidParse("[ ,1, 2, 3 ]", "[1,2,3]", .{});
    try assertInvalidParse("[ ,1, 2, 3, ]", "[1,2,3]", .{});
    try assertInvalidParse("", null, .{});
    try assertInvalidParse("1,1", "1", .{});

    const disallow: ParseOptions = .{ .disallow_comments = true };
    try assertValidParse("[ 1, 2, null, \"foo\" ]", "[1,2,null,\"foo\"]", disallow);
    try assertInvalidParse("{ \"foo\": /*comment*/ true }", "{\"foo\":true}", disallow);

    const trailing: ParseOptions = .{ .allow_trailing_comma = true };
    try assertValidParse("{ \"hello\": [], }", "{\"hello\":[]}", trailing);
    try assertValidParse("[ 1, 2, ]", "[1,2]", trailing);
    try assertInvalidParse("{ \"hello\": [], }", "{\"hello\":[]}", .{});
    try assertInvalidParse("[ 1, 2, ]", "[1,2]", .{});
}

test "jsonc-parser location: properties, arrays, matches" {
    try assertLocation("|{ \"foo\": \"bar\" }", &.{}, null, false);
    try assertLocation("{| \"foo\": \"bar\" }", &.{.{ .property = "" }}, null, true);
    try assertLocation("{ |\"foo\": \"bar\" }", &.{.{ .property = "foo" }}, .property, true);
    try assertLocation("{ \"foo|\": \"bar\" }", &.{.{ .property = "foo" }}, .property, true);
    try assertLocation("{ \"foo\"|: \"bar\" }", &.{.{ .property = "foo" }}, .property, true);
    try assertLocation("{ \"foo\": \"bar\"| }", &.{.{ .property = "foo" }}, .string, false);
    try assertLocation("{ \"foo\":| \"bar\" }", &.{.{ .property = "foo" }}, null, false);
    try assertLocation("{ \"foo\": {\"bar|\": 1, \"car\": 2 } }", &.{ .{ .property = "foo" }, .{ .property = "bar" } }, .property, true);
    try assertLocation("{ \"foo\": {\"bar\": 1|, \"car\": 3 } }", &.{ .{ .property = "foo" }, .{ .property = "bar" } }, .number, false);
    try assertLocation("{ \"foo\": {\"bar\": 1,| \"car\": 4 } }", &.{ .{ .property = "foo" }, .{ .property = "" } }, null, true);
    try assertLocation("{ \"foo\": {\"bar\": 1, \"ca|r\": 5 } }", &.{ .{ .property = "foo" }, .{ .property = "car" } }, .property, true);
    try assertLocation("{ \"foo\": {\"bar\": 1, \"car\": 6| } }", &.{ .{ .property = "foo" }, .{ .property = "car" } }, .number, false);
    try assertLocation("{ \"foo\": {\"bar\": 1, \"car\": 7 }| }", &.{.{ .property = "foo" }}, null, false);
    try assertLocation("{ \"foo\": {\"bar\": 1, \"car\": 8 },| \"goo\": {} }", &.{.{ .property = "" }}, null, true);
    try assertLocation("{ \"foo\": {\"bar\": 1, \"car\": 9 }, \"go|o\": {} }", &.{.{ .property = "goo" }}, .property, true);
    try assertLocation("{ \"dep\": {\"bar\": 1, \"car\": |", &.{ .{ .property = "dep" }, .{ .property = "car" } }, null, false);
    try assertLocation("{ \"dep\": {\"bar\": 1,, \"car\": |", &.{ .{ .property = "dep" }, .{ .property = "car" } }, null, false);

    try assertLocation("|[\"foo\", null ]", &.{}, null, false);
    try assertLocation("[|\"foo\", null ]", &.{.{ .index = 0 }}, .string, false);
    try assertLocation("[\"foo\"|, null ]", &.{.{ .index = 0 }}, .string, false);
    try assertLocation("[\"foo\",| null ]", &.{.{ .index = 1 }}, null, false);
    try assertLocation("[\"foo\", |null ]", &.{.{ .index = 1 }}, .null, false);
    try assertLocation("[\"foo\", null,| ]", &.{.{ .index = 2 }}, null, false);
    try assertLocation("[\"foo\", null,,| ]", &.{.{ .index = 3 }}, null, false);
    try assertLocation("[[\"foo\", null,, ],|", &.{.{ .index = 1 }}, null, false);

    try assertMatchesLocation("{ \"dependencies\": { | } }", &.{.{ .property = "dependencies" }}, true);
    try assertMatchesLocation("{ \"dependencies\": { \"fo| } }", &.{.{ .property = "dependencies" }}, true);
    try assertMatchesLocation("{ \"dependencies\": { \"fo|\" } }", &.{.{ .property = "dependencies" }}, true);
    try assertMatchesLocation("{ \"dependencies\": { \"fo|\": 1 } }", &.{.{ .property = "dependencies" }}, true);
    try assertMatchesLocation("{ \"dependencies\": { \"fo\": | } }", &.{ .{ .property = "dependencies" }, .{ .property = "*" } }, true);
}

test "jsonc-parser tree: literals, arrays, objects, findNodeAtLocation, getNodePath, getNodeValue" {
    const allocator = std.testing.allocator;
    {
        var errs: std.ArrayListUnmanaged(ParseError) = .empty;
        defer errs.deinit(allocator);
        const root = (try jsonc.parseTree(allocator, "{  \"id\": { \"foo\": { } } , }", &errs, .{})).?;
        defer root.deinit(allocator);
        try std.testing.expectEqual(NodeType.object, root.type);
        try std.testing.expectEqual(@as(usize, 0), root.offset);
        try std.testing.expectEqual(@as(usize, 27), root.length);
        try std.testing.expectEqual(@as(usize, 2), errs.items.len);
        try std.testing.expectEqual(ParseErrorCode.PropertyNameExpected, errs.items[0].@"error");
        try std.testing.expectEqual(@as(usize, 26), errs.items[0].offset);
        try std.testing.expectEqual(ParseErrorCode.ValueExpected, errs.items[1].@"error");
    }

    {
        const root = (try jsonc.parseTree(allocator, "{ \"key1\": { \"key11\": [ \"val111\", \"val112\" ] }, \"key2\": [ { \"key21\": false, \"key22\": 221 }, null, [{}] ], \"key3\": { \"key31\":, \"key32\": 32 } }", null, .{})).?;
        defer root.deinit(allocator);

        const segs = [_]Segment{ .{ .property = "key1" }, .{ .property = "key11" }, .{ .index = 1 } };
        const found = jsonc.findNodeAtLocation(root, &segs).?;
        var val = (try jsonc.getNodeValue(allocator, found)).?;
        defer val.deinit(allocator);
        try std.testing.expectEqualStrings("val112", val.string);

        const p = try jsonc.getNodePath(allocator, found);
        defer jsonc.freePath(allocator, p);
        try std.testing.expectEqual(segs.len, p.len);
        for (segs, p) |e, a| try std.testing.expect(e.eql(a));

        try std.testing.expect(jsonc.findNodeAtLocation(root, &.{ .{ .property = "key1" }, .{ .property = "key11" }, .{ .index = 2 } }) == null);
        try std.testing.expect(jsonc.findNodeAtLocation(root, &.{ .{ .property = "key3" }, .{ .property = "key31" }, .{ .property = "key311" } }) == null);

        const found32 = jsonc.findNodeAtLocation(root, &.{ .{ .property = "key3" }, .{ .property = "key32" } }).?;
        var val32 = (try jsonc.getNodeValue(allocator, found32)).?;
        defer val32.deinit(allocator);
        try std.testing.expectEqual(@as(f64, 32), val32.number);

        const at_off = jsonc.findNodeAtOffset(root, found32.offset, false).?;
        try std.testing.expectEqual(found32, at_off);
    }
}

test "jsonc-parser visit: suppression and malformed recovery" {
    const allocator = std.testing.allocator;
    const Event = struct {
        id: []const u8,
        offset: usize,
        length: usize,
        line: usize,
        col: usize,
    };
    const Recorder = struct {
        allocator: std.mem.Allocator,
        events: std.ArrayListUnmanaged(Event) = .empty,
        errors: std.ArrayListUnmanaged(ParseError) = .empty,
        stop_offset: ?usize = null,

        fn onObjBegin(ctx: *anyopaque, off: usize, len: usize, line: usize, col: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onObjectBegin", .offset = off, .length = len, .line = line, .col = col });
            return self.stop_offset == null or self.stop_offset.? != off;
        }
        fn onObjEnd(ctx: *anyopaque, off: usize, len: usize, line: usize, col: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onObjectEnd", .offset = off, .length = len, .line = line, .col = col });
        }
        fn onArrBegin(ctx: *anyopaque, off: usize, len: usize, line: usize, col: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onArrayBegin", .offset = off, .length = len, .line = line, .col = col });
            return self.stop_offset == null or self.stop_offset.? != off;
        }
        fn onArrEnd(ctx: *anyopaque, off: usize, len: usize, line: usize, col: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onArrayEnd", .offset = off, .length = len, .line = line, .col = col });
        }
        fn onProp(ctx: *anyopaque, _: []const u8, off: usize, len: usize, line: usize, col: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onObjectProperty", .offset = off, .length = len, .line = line, .col = col });
        }
        fn onLit(ctx: *anyopaque, _: jsonc.JsonValue, off: usize, len: usize, line: usize, col: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onLiteralValue", .offset = off, .length = len, .line = line, .col = col });
        }
        fn onSep(ctx: *anyopaque, _: u8, off: usize, len: usize, line: usize, col: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.events.append(self.allocator, .{ .id = "onSeparator", .offset = off, .length = len, .line = line, .col = col });
        }
        fn onErr(ctx: *anyopaque, code: ParseErrorCode, off: usize, len: usize, line: usize, col: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.errors.append(self.allocator, .{ .@"error" = code, .offset = off, .length = len, .start_line = line, .start_character = col });
        }
    };

    // Suppression at offset 7 skips inner object callbacks
    var rec = Recorder{ .allocator = allocator, .stop_offset = 7 };
    defer rec.events.deinit(allocator);
    defer rec.errors.deinit(allocator);
    _ = try jsonc.visit(allocator, "{ \"a\": { \"b\": \"c\", \"d\": { \"e\": \"f\" } } }", .{
        .context = &rec,
        .onObjectBegin = Recorder.onObjBegin,
        .onObjectProperty = Recorder.onProp,
        .onObjectEnd = Recorder.onObjEnd,
        .onArrayBegin = Recorder.onArrBegin,
        .onArrayEnd = Recorder.onArrEnd,
        .onLiteralValue = Recorder.onLit,
        .onSeparator = Recorder.onSep,
        .onError = Recorder.onErr,
    }, .{ .disallow_comments = true });
    try std.testing.expectEqual(@as(usize, 0), rec.errors.items.len);
    try std.testing.expectEqual(@as(usize, 6), rec.events.items.len);
    try std.testing.expectEqualStrings("onObjectEnd", rec.events.items[4].id);
    try std.testing.expectEqual(@as(usize, 37), rec.events.items[4].offset);

    // Malformed recovery produces exact upstream error list
    var rec2 = Recorder{ .allocator = allocator };
    defer rec2.events.deinit(allocator);
    defer rec2.errors.deinit(allocator);
    _ = try jsonc.visit(allocator, "[ { \"a\", \"b\": [] 1, \"c\" [ 1 2 ], true: \"d\":, \"e\": }, 2, 3 4 ]", .{
        .context = &rec2,
        .onObjectBegin = Recorder.onObjBegin,
        .onObjectProperty = Recorder.onProp,
        .onObjectEnd = Recorder.onObjEnd,
        .onArrayBegin = Recorder.onArrBegin,
        .onArrayEnd = Recorder.onArrEnd,
        .onLiteralValue = Recorder.onLit,
        .onSeparator = Recorder.onSep,
        .onError = Recorder.onErr,
    }, .{});
    try std.testing.expectEqual(@as(usize, 9), rec2.errors.items.len);
    try std.testing.expectEqual(ParseErrorCode.ColonExpected, rec2.errors.items[0].@"error");
    try std.testing.expectEqual(@as(usize, 7), rec2.errors.items[0].offset);
    try std.testing.expectEqual(ParseErrorCode.CommaExpected, rec2.errors.items[8].@"error");
    try std.testing.expectEqual(@as(usize, 58), rec2.errors.items[8].offset);
}

test "jsonc-parser stripComments" {
    const allocator = std.testing.allocator;
    const stripped = try jsonc.stripComments(allocator, "{\"a\": /* c */ 1} // end\n", null);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings("{\"a\":  1} \n", stripped);

    const replaced = try jsonc.stripComments(allocator, "{\"a\": /* c\nd */ 1}", " ");
    defer allocator.free(replaced);
    try std.testing.expectEqualStrings("{\"a\":     \n     1}", replaced);
}
