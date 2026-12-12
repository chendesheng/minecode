// Port of `vscode-json-languageservice/src/test/hover.test.ts`.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const Position = ls_mod.Position;
const Hover = ls_mod.Hover;
const MarkupContent = ls_mod.MarkupContent;
const JSONPath = ls_mod.types.JSONPath;

fn testComputeInfo(
    allocator: std.mem.Allocator,
    value: []const u8,
    schema_json: []const u8,
    position: Position,
    params: ls_mod.LanguageServiceParams,
) !Hover {
    var service = try ls_mod.getLanguageService(allocator, params);
    defer service.deinit();

    var parsed_schema = (try jsonc.parse(allocator, schema_json, null, .{})).?;
    defer parsed_schema.deinit(allocator);

    const patterns = [_][]const u8{"*.json"};
    const schemas = [_]ls_mod.types.SchemaConfiguration{.{
        .uri = "http://myschemastore/test1",
        .file_match = &patterns,
        .schema = parsed_schema,
    }};
    try service.configure(.{ .schemas = &schemas });

    var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, value);
    defer doc.deinit();
    var json_doc = try service.parseJSONDocument(&doc);
    defer json_doc.deinit();

    return (try service.doHover(allocator, &doc, position, &json_doc)) orelse return error.ExpectedHover;
}

test "hover: simple schema" {
    const allocator = std.testing.allocator;
    const content = "{\"a\": 42, \"b\": \"hello\", \"c\": false, \"complex-description\": false}";
    const schema_json =
        \\{
        \\  "type": "object",
        \\  "description": "a very special object",
        \\  "properties": {
        \\    "a": { "type": "number", "description": "A" },
        \\    "b": { "type": "string", "description": "B" },
        \\    "c": { "type": "boolean", "description": "C" },
        \\    "complex-description": {
        \\      "type": "boolean",
        \\      "description": "For example:\n\n<script>\n  alert(1)\n</script>\n\n    Test [1]"
        \\    }
        \\  }
        \\}
    ;

    {
        var h = try testComputeInfo(allocator, content, schema_json, Position.create(0, 0), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), h.contents.len);
        try std.testing.expectEqualStrings("a very special object", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, content, schema_json, Position.create(0, 1), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("A", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, content, schema_json, Position.create(0, 32), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("C", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, content, schema_json, Position.create(0, 37), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings(
            "For example:\\\n\\\n\\<script\\>\\\n&nbsp;&nbsp;alert\\(1\\)\\\n\\</script\\>\\\n\\\n&nbsp;&nbsp;&nbsp;&nbsp;Test \\[1\\]",
            h.contents[0].value,
        );
    }
    {
        var h = try testComputeInfo(allocator, content, schema_json, Position.create(0, 7), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("A", h.contents[0].value);
    }
}

test "hover: nested schema and $dynamicRef (2020-12)" {
    const allocator = std.testing.allocator;
    const nested_schema =
        \\{
        \\  "oneOf": [
        \\    {
        \\      "type": "object",
        \\      "description": "a very special object",
        \\      "properties": {
        \\        "a": { "type": "number", "description": "A" },
        \\        "b": { "type": "string", "title": "B", "description": "It's B" }
        \\      }
        \\    },
        \\    { "type": "array" }
        \\  ]
        \\}
    ;
    {
        var h = try testComputeInfo(allocator, "{\"a\": 42, \"b\": \"hello\"}", nested_schema, Position.create(0, 10), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("B\n\nIt's B", h.contents[0].value);
    }

    const dyn_schema =
        \\{
        \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
        \\  "type": "object",
        \\  "properties": { "node": { "$dynamicRef": "#node" } },
        \\  "$defs": {
        \\    "node": { "$dynamicAnchor": "node", "type": "string", "description": "Resolved through dynamicRef" }
        \\  }
        \\}
    ;
    {
        var h = try testComputeInfo(allocator, "{ \"node\": \"value\" }", dyn_schema, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("Resolved through dynamicRef", h.contents[0].value);
    }
}

test "hover: enum descriptions and multiline descriptions" {
    const allocator = std.testing.allocator;
    const schema_json =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "prop1": {
        \\      "description": "prop1",
        \\      "enum": ["e1", "e2", "e3"],
        \\      "enumDescriptions": ["E1", "E2", "E3"]
        \\    },
        \\    "prop2": {
        \\      "description": "prop2",
        \\      "enum": [null, 1, false],
        \\      "enumDescriptions": ["null", "one", "wrong"]
        \\    },
        \\    "prop3": {
        \\      "title": "title",
        \\      "markdownDescription": "*prop3*",
        \\      "description": "prop3",
        \\      "enum": [null, 1],
        \\      "markdownEnumDescriptions": ["Set to `null`", "Set to `1`"]
        \\    }
        \\  }
        \\}
    ;

    {
        var h = try testComputeInfo(allocator, "{ \"prop1\": \"e1", schema_json, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("prop1\n\n`e1`: E1", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop2\": null", schema_json, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("prop2\n\n`null`: null", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop2\": 1", schema_json, Position.create(0, 11), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("prop2\n\n`1`: one", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop2\": false", schema_json, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("prop2\n\n`false`: wrong", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop3\": null", schema_json, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("title\n\n*prop3*\n\n`null`: Set to `null`", h.contents[0].value);
    }

    const ml_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "prop1": { "description": "line1\nline2\n\nline3\n\n\nline4\n" },
        \\    "prop2": { "description": "line1\r\nline2\r\n\r\nline3" }
        \\  }
        \\}
    ;
    {
        var h = try testComputeInfo(allocator, "{ \"prop1\": \"e1", ml_schema, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("line1\\\nline2\\\n\\\nline3\\\n\\\n\\\nline4", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop2\": \"e1", ml_schema, Position.create(0, 12), .{});
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("line1\r\\\nline2\r\\\n\r\\\nline3", h.contents[0].value);
    }
}

test "hover: contribution descriptions" {
    const allocator = std.testing.allocator;
    var dummy: u8 = 0;
    const contrib_fn = struct {
        fn getInfo(_: *anyopaque, alloc: std.mem.Allocator, uri: []const u8, location: JSONPath) std.mem.Allocator.Error![]MarkupContent {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            errdefer buf.deinit(alloc);
            try buf.appendSlice(alloc, uri);
            try buf.appendSlice(alloc, ": ");
            for (location, 0..) |seg, i| {
                if (i > 0) try buf.append(alloc, '/');
                switch (seg) {
                    .property => |p| try buf.appendSlice(alloc, p),
                    .index => |idx| {
                        var num_buf: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch unreachable;
                        try buf.appendSlice(alloc, s);
                    },
                }
            }
            const out = try alloc.alloc(MarkupContent, 1);
            out[0] = .{ .kind = .markdown, .value = try buf.toOwnedSlice(alloc) };
            return out;
        }
    }.getInfo;

    const contribs = [_]ls_mod.JSONWorkerContribution{.{
        .context = &dummy,
        .getInfoContributionFn = contrib_fn,
    }};
    {
        var h = try testComputeInfo(allocator, "{ \"prop1\": [ 1, false ] }", "{}", Position.create(0, 3), .{ .contributions = &contribs });
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("test://test.json: prop1", h.contents[0].value);
    }
    {
        var h = try testComputeInfo(allocator, "{ \"prop1\": [ 1, false ] }", "{}", Position.create(0, 13), .{ .contributions = &contribs });
        defer h.deinit(allocator);
        try std.testing.expectEqualStrings("test://test.json: prop1/0", h.contents[0].value);
    }
}
