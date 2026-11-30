// Port of `vscode-json-languageservice/src/test/links.test.ts`.

const std = @import("std");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const Range = ls_mod.Range;

const ExpectedLink = struct {
    offset: usize,
    length: usize,
    target: usize,
};

fn testFindLinksFor(allocator: std.mem.Allocator, value: []const u8, expected: ?ExpectedLink) !void {
    var ls = try ls_mod.getLanguageService(allocator, .{ .client_capabilities = ls_mod.ClientCapabilities.LATEST });
    defer ls.deinit();

    var doc = try TextDocument.create(allocator, "test://test/test.json", "json", 0, value);
    defer doc.deinit();
    var json_doc = try ls.parseJSONDocument(&doc);
    defer json_doc.deinit();

    const list = try ls_mod.LanguageService.findLinks(allocator, &doc, &json_doc);
    defer {
        for (list) |*l| l.deinit(allocator);
        allocator.free(list);
    }

    if (expected) |exp| {
        try std.testing.expect(list.len > 0);
        const target_pos = doc.positionAt(exp.target);
        const exp_target = try std.fmt.allocPrint(allocator, "{s}#{d},{d}", .{ doc.uri, target_pos.line + 1, target_pos.character + 1 });
        defer allocator.free(exp_target);
        try std.testing.expectEqualStrings(exp_target, list[0].target.?);
        const exp_range = Range.create(doc.positionAt(exp.offset), doc.positionAt(exp.offset + exp.length));
        try std.testing.expect(exp_range.eql(list[0].range));
    } else {
        try std.testing.expectEqual(@as(usize, 0), list.len);
    }
}

test "links: invalid refs" {
    const allocator = std.testing.allocator;
    try testFindLinksFor(allocator, "{}", null);
    try testFindLinksFor(allocator, "{\"name\": \"John\"}", null);
    try testFindLinksFor(allocator, "{\"name\": \"John\", \"$ref\": \"#/john/name\"}", null);
    try testFindLinksFor(allocator, "{\"name\": \"John\", \"$ref\": \"#/\"}", null);
}

test "links: valid JSON pointers" {
    const allocator = std.testing.allocator;
    try testFindLinksFor(allocator, "{\"name\": \"John\", \"$ref\": \"#/name\"}", .{ .target = 9, .offset = 26, .length = 6 });
    try testFindLinksFor(allocator, "{\"name\": \"John\", \"$ref\": \"#\"}", .{ .target = 0, .offset = 26, .length = 1 });

    const prefix = "{\"foo\": [\"bar\", \"baz\"],\"\": 0,\"a/b\": 1,\"c%d\": 2,\"e^f\": 3,\"i\\\\j\": 5,\"k\\\"l\": 6,\" \": 7,\"m~n\": 8, \"$ref\": \"";
    const cases = [_]struct { ref: []const u8, exp: ?ExpectedLink }{
        .{ .ref = "#", .exp = .{ .target = 0, .offset = 102, .length = 1 } },
        .{ .ref = "#/foo", .exp = .{ .target = 8, .offset = 102, .length = 5 } },
        .{ .ref = "#/foo/0", .exp = .{ .target = 9, .offset = 102, .length = 7 } },
        .{ .ref = "#/foo/1", .exp = .{ .target = 16, .offset = 102, .length = 7 } },
        .{ .ref = "#/foo/01", .exp = null },
        .{ .ref = "#/", .exp = .{ .target = 27, .offset = 102, .length = 2 } },
        .{ .ref = "#/a~1b", .exp = .{ .target = 36, .offset = 102, .length = 6 } },
        .{ .ref = "#/c%d", .exp = .{ .target = 45, .offset = 102, .length = 5 } },
        .{ .ref = "#/e^f", .exp = .{ .target = 54, .offset = 102, .length = 5 } },
        .{ .ref = "#/i\\\\j", .exp = .{ .target = 64, .offset = 102, .length = 6 } },
        .{ .ref = "#/k\\\"l", .exp = .{ .target = 74, .offset = 102, .length = 6 } },
        .{ .ref = "#/ ", .exp = .{ .target = 81, .offset = 102, .length = 3 } },
        .{ .ref = "#/m~0n", .exp = .{ .target = 90, .offset = 102, .length = 6 } },
    };

    for (cases) |c| {
        const s = try std.mem.concat(allocator, u8, &.{ prefix, c.ref, "\"}" });
        defer allocator.free(s);
        try testFindLinksFor(allocator, s, c.exp);
    }
}

test "links: anchors and embedded schemas" {
    const allocator = std.testing.allocator;
    try testFindLinksFor(
        allocator,
        "{\"$defs\": {\"foo\": {\"$anchor\": \"myAnchor\", \"type\": \"string\"}}, \"properties\": {\"x\": {\"$ref\": \"#myAnchor\"}}}",
        .{ .target = 18, .offset = 92, .length = 9 },
    );
    try testFindLinksFor(
        allocator,
        "{\"$defs\": {\"a\": {\"$id\": \"#legacyAnchor\", \"type\": \"number\"}}, \"properties\": {\"x\": {\"$ref\": \"#legacyAnchor\"}}}",
        .{ .target = 16, .offset = 91, .length = 13 },
    );
    try testFindLinksFor(
        allocator,
        "{\"$defs\": {\"e\": {\"$id\": \"https://example.com/embedded\", \"type\": \"string\"}}, \"properties\": {\"x\": {\"$ref\": \"https://example.com/embedded\"}}}",
        .{ .target = 16, .offset = 106, .length = 28 },
    );
    try testFindLinksFor(
        allocator,
        "{\"$id\": \"https://example.com/root\", \"$defs\": {\"e\": {\"type\": \"string\"}}, \"properties\": {\"x\": {\"$ref\": \"https://example.com/root\"}}}",
        null,
    );
    try testFindLinksFor(
        allocator,
        "{\"$defs\": {\"foo\": {\"$anchor\": \"other\"}}, \"properties\": {\"x\": {\"$ref\": \"#missing\"}}}",
        null,
    );
}
