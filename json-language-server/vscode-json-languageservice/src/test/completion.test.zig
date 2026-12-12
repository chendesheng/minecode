// Port of `vscode-json-languageservice/src/test/completion.test.ts`.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const Position = ls_mod.Position;
const CompletionList = ls_mod.CompletionList;
const CompletionItemKind = ls_mod.types.CompletionItemKind;
const ClientCapabilities = ls_mod.ClientCapabilities;

const ExpectedItem = struct {
    label: []const u8,
    result_text: ?[]const u8 = null,
    documentation: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    label_details_desc: ?[]const u8 = null,
    sort_text: ?[]const u8 = null,
    kind: ?CompletionItemKind = null,
    not_available: bool = false,
};

fn testCompletionsFor(
    allocator: std.mem.Allocator,
    value_with_cursor: []const u8,
    schema_json: ?[]const u8,
    expected_count: ?usize,
    expected_items: []const ExpectedItem,
    caps: ClientCapabilities,
) !void {
    const offset = std.mem.indexOfScalar(u8, value_with_cursor, '|').?;
    const value = try std.mem.concat(allocator, u8, &.{
        value_with_cursor[0..offset],
        value_with_cursor[offset + 1 ..],
    });
    defer allocator.free(value);

    var ls = try ls_mod.getLanguageService(allocator, .{ .client_capabilities = caps });
    defer ls.deinit();

    var parsed_schema: ?jsonc.JsonValue = null;
    defer if (parsed_schema) |*ps| ps.deinit(allocator);
    if (schema_json) |sj| {
        parsed_schema = (try jsonc.parse(allocator, sj, null, .{})).?;
        const patterns = [_][]const u8{"*.json"};
        const schemas = [_]ls_mod.types.SchemaConfiguration{.{
            .uri = "http://myschemastore/test1",
            .file_match = &patterns,
            .schema = parsed_schema.?,
        }};
        try ls.configure(.{ .schemas = &schemas });
    }

    var doc = try TextDocument.create(allocator, "test://test/test.json", "json", 0, value);
    defer doc.deinit();
    const pos = doc.positionAt(offset);
    var json_doc = try ls.parseJSONDocument(&doc);
    defer json_doc.deinit();

    var list = try ls.doComplete(allocator, &doc, pos, &json_doc);
    defer list.deinit(allocator);

    if (expected_count) |cnt| {
        try std.testing.expectEqual(cnt, list.items.len);
    }

    for (expected_items) |exp| {
        var found: ?*const ls_mod.CompletionItem = null;
        var matches: usize = 0;
        for (list.items) |*item| {
            if (std.mem.eql(u8, item.label, exp.label)) {
                found = item;
                matches += 1;
            }
        }
        if (exp.not_available) {
            try std.testing.expectEqual(@as(usize, 0), matches);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), matches);
        const m = found.?;
        if (exp.detail) |d| try std.testing.expectEqualStrings(d, m.detail.?);
        if (exp.label_details_desc) |ld| try std.testing.expectEqualStrings(ld, m.label_details.?.description.?);
        if (exp.documentation) |doc_str| {
            if (doc_str.len == 0) {
                try std.testing.expect(m.documentation == null or m.documentation.?.value.len == 0);
            } else {
                try std.testing.expectEqualStrings(doc_str, m.documentation.?.value);
            }
        }
        if (exp.sort_text) |st| try std.testing.expectEqualStrings(st, m.sort_text.?);
        if (exp.kind) |k| try std.testing.expectEqual(k, m.kind.?);
        if (exp.result_text) |rt| {
            const edits = [_]ls_mod.TextEdit{m.text_edit.?};
            const applied = try TextDocument.applyEdits(allocator, &doc, &edits);
            defer allocator.free(applied);
            try std.testing.expectEqualStrings(rt, applied);
        }
    }
}

test "completion: schema-less properties and values" {
    const allocator = std.testing.allocator;
    try testCompletionsFor(allocator, "[ { \"name\": \"John\", \"age\": 44 }, { | }", null, 2, &.{
        .{ .label = "name", .result_text = "[ { \"name\": \"John\", \"age\": 44 }, { \"name\" }" },
        .{ .label = "age", .result_text = "[ { \"name\": \"John\", \"age\": 44 }, { \"age\" }" },
    }, ClientCapabilities.LATEST);

    try testCompletionsFor(allocator, "[ { \"name\": \"John\", \"age\": 44 }, { \"n| }", null, 2, &.{
        .{ .label = "name", .result_text = "[ { \"name\": \"John\", \"age\": 44 }, { \"name\"" },
        .{ .label = "age", .result_text = "[ { \"name\": \"John\", \"age\": 44 }, { \"age\"" },
    }, ClientCapabilities.LATEST);

    try testCompletionsFor(allocator, "[ { \"name\": \"John\", \"age\": 44 }, { \"name\": |", null, 1, &.{
        .{ .label = "\"John\"", .result_text = "[ { \"name\": \"John\", \"age\": 44 }, { \"name\": \"John\"" },
    }, ClientCapabilities.LATEST);

    try testCompletionsFor(allocator, "[ { \"data\": \"foo\" }, { \"data\": \"bar\" }, { \"data\": \"xoo\"  | } ]", null, 0, &.{}, ClientCapabilities.LATEST);
}

test "completion: properties, propertyNames, and $dynamicRef with schema" {
    const allocator = std.testing.allocator;
    const schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "a": { "type": "number", "description": "A" },
        \\    "b": { "type": "string", "description": "B" },
        \\    "cool": { "type": "boolean", "description": "C" }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{|}", schema, 3, &.{
        .{ .label = "a", .documentation = "A", .result_text = "{\"a\": ${1:0}}" },
        .{ .label = "b", .documentation = "B", .result_text = "{\"b\": \"$1\"}" },
        .{ .label = "cool", .documentation = "C", .result_text = "{\"cool\": $1}" },
    }, ClientCapabilities.LATEST);

    try testCompletionsFor(allocator, "{ \"a\": 1,|}", schema, 2, &.{
        .{ .label = "b", .documentation = "B", .result_text = "{ \"a\": 1,\"b\": \"$1\"}" },
        .{ .label = "cool", .documentation = "C", .result_text = "{ \"a\": 1,\"cool\": $1}" },
    }, ClientCapabilities.LATEST);

    try testCompletionsFor(allocator, "{ \"c|\"\n\"b\": \"v\"}", schema, null, &.{
        .{ .label = "a", .result_text = "{ \"a\": ${1:0},\n\"b\": \"v\"}" },
        .{ .label = "cool", .result_text = "{ \"cool\": $1,\n\"b\": \"v\"}" },
        .{ .label = "b", .not_available = true },
    }, ClientCapabilities.LATEST);

    const prop_names_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "descriptions": {
        \\      "type": "object",
        \\      "propertyNames": {
        \\        "enum": ["a", "b", "c"],
        \\        "markdownEnumDescriptions": ["*A*"],
        \\        "enumDescriptions": ["A", "B"],
        \\        "markdownDescription": "*Markdown*",
        \\        "description": "Nope",
        \\        "enumSortTexts": ["2", "1"]
        \\      }
        \\    }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{\"descriptions\":{|}}", prop_names_schema, 3, &.{
        .{ .label = "a", .documentation = "*A*", .sort_text = "2", .result_text = "{\"descriptions\":{\"a\": $1}}" },
        .{ .label = "b", .documentation = "B", .sort_text = "1", .result_text = "{\"descriptions\":{\"b\": $1}}" },
        .{ .label = "c", .documentation = "*Markdown*", .result_text = "{\"descriptions\":{\"c\": $1}}" },
    }, ClientCapabilities.LATEST);

    const dyn_schema =
        \\{
        \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
        \\  "type": "object",
        \\  "properties": { "node": { "$dynamicRef": "#node" } },
        \\  "$defs": {
        \\    "node": {
        \\      "$dynamicAnchor": "node",
        \\      "type": "object",
        \\      "properties": {
        \\        "foo": { "type": "string" },
        \\        "bar": { "type": "number" }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{ \"node\": { | } }", dyn_schema, 2, &.{
        .{ .label = "foo" },
        .{ .label = "bar" },
    }, ClientCapabilities.LATEST);
}

test "completion: values, uniqueItems, tuple items, defaults, snippets, and $schema" {
    const allocator = std.testing.allocator;
    const unique_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "c": {
        \\      "type": "array",
        \\      "uniqueItems": true,
        \\      "items": { "type": "number", "enum": [1, 2, "hello", "world"] }
        \\    }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{ \"c\": [ 1, \"hello\", | ] }", unique_schema, 2, &.{
        .{ .label = "2", .result_text = "{ \"c\": [ 1, \"hello\", 2 ] }" },
        .{ .label = "\"world\"", .result_text = "{ \"c\": [ 1, \"hello\", \"world\" ] }" },
        .{ .label = "1", .not_available = true },
        .{ .label = "\"hello\"", .not_available = true },
    }, ClientCapabilities.LATEST);

    const tuple_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "c": {
        \\      "type": "array",
        \\      "items": [{ "enum": [1, 2] }, { "enum": [3, 4] }, { "enum": [5, 6] }]
        \\    }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{ \"c\": [ 1, | ] }", tuple_schema, 2, &.{
        .{ .label = "3", .result_text = "{ \"c\": [ 1, 3 ] }" },
        .{ .label = "4", .result_text = "{ \"c\": [ 1, 4 ] }" },
    }, ClientCapabilities.LATEST);

    const default_snippet_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "d": { "type": "string", "default": "abc" },
        \\    "s": {
        \\      "type": "object",
        \\      "defaultSnippets": [{ "label": "My Snippet", "body": { "x": "^${1:val}" } }]
        \\    }
        \\  }
        \\}
    ;
    try testCompletionsFor(allocator, "{ \"d\": | }", default_snippet_schema, 1, &.{
        .{ .label = "\"abc\"", .label_details_desc = "Default value", .result_text = "{ \"d\": \"abc\" }" },
    }, ClientCapabilities.LATEST);
    try testCompletionsFor(allocator, "{ \"d\": | }", default_snippet_schema, 1, &.{
        .{ .label = "\"abc\"", .detail = "Default value", .result_text = "{ \"d\": \"abc\" }" },
    }, ClientCapabilities.EMPTY);
    try testCompletionsFor(allocator, "{ \"s\": | }", default_snippet_schema, 1, &.{
        .{ .label = "My Snippet", .result_text = "{ \"s\": {\n\t\"x\": ${1:val}\n} }" },
    }, ClientCapabilities.LATEST);

    // $schema completion suggests built-in draft schemas
    try testCompletionsFor(allocator, "{ \"$schema\": \"|\" }", null, null, &.{
        .{ .label = "\"https://json-schema.org/draft-07/schema#\"", .kind = .Module },
        .{ .label = "\"https://json-schema.org/draft/2020-12/schema\"", .kind = .Module },
    }, ClientCapabilities.LATEST);
}

test "completion: comments suppress suggestions and UTF-8 positions work accurately" {
    const allocator = std.testing.allocator;
    const schema = "{\"type\": \"object\", \"properties\": {\"héllo😀\": {\"type\": \"string\"}}}";
    try testCompletionsFor(allocator, "{ /* | */ }", schema, 0, &.{}, ClientCapabilities.LATEST);
    try testCompletionsFor(allocator, "{ \"😀\": 1, | }", schema, 1, &.{
        .{ .label = "héllo😀", .result_text = "{ \"😀\": 1, \"héllo😀\": \"$1\" }" },
    }, ClientCapabilities.LATEST);
}
