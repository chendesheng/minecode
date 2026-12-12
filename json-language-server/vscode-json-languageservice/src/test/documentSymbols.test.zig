// Port of `vscode-json-languageservice/src/test/documentSymbols.test.ts`.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const ls_mod = @import("../jsonLanguageService.zig");

const TextDocument = ls_mod.TextDocument;
const SymbolKind = ls_mod.types.SymbolKind;
const Position = ls_mod.Position;
const Range = ls_mod.Range;
const colorFrom256RGB = ls_mod.colors_util.colorFrom256RGB;

test "documentSymbols: flat outline base types, arrays, objects, syntax error, empty/newline keys" {
    const allocator = std.testing.allocator;
    var ls = try ls_mod.getLanguageService(allocator, .{ .client_capabilities = ls_mod.ClientCapabilities.LATEST });
    defer ls.deinit();

    // Base types
    {
        var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, "{ \"key1\": 1, \"key2\": \"foo\", \"key3\" : true }");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        const syms = try ls.findDocumentSymbols(allocator, &doc, &jd, .{});
        defer {
            for (syms) |*s| s.deinit(allocator);
            allocator.free(syms);
        }
        try std.testing.expectEqual(@as(usize, 3), syms.len);
        try std.testing.expectEqualStrings("key1", syms[0].name);
        try std.testing.expectEqual(SymbolKind.Number, syms[0].kind);
        try std.testing.expectEqualStrings("key2", syms[1].name);
        try std.testing.expectEqual(SymbolKind.String, syms[1].kind);
        try std.testing.expectEqualStrings("key3", syms[2].name);
        try std.testing.expectEqual(SymbolKind.Boolean, syms[2].kind);
    }

    // Syntax error resilience & empty/newline keys
    {
        var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, "{ \"\": 1, \" \": 2, \"1\\n2\": 3 }");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        const syms = try ls.findDocumentSymbols2(allocator, &doc, &jd, .{});
        defer {
            for (syms) |*s| s.deinit(allocator);
            allocator.free(syms);
        }
        try std.testing.expectEqual(@as(usize, 3), syms.len);
        try std.testing.expectEqualStrings("\"\"", syms[0].name);
        try std.testing.expectEqualStrings("1", syms[0].detail.?);
        try std.testing.expectEqualStrings("\" \"", syms[1].name);
        try std.testing.expectEqualStrings("1↵2", syms[2].name);
    }
}

test "documentSymbols: hierarchical outline and resultLimit callback" {
    const allocator = std.testing.allocator;
    var ls = try ls_mod.getLanguageService(allocator, .{ .client_capabilities = ls_mod.ClientCapabilities.LATEST });
    defer ls.deinit();

    {
        var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, "{ \"key1\": [ { \"key2\": true }, { \"k1\": [] } ]}");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();
        const syms = try ls.findDocumentSymbols2(allocator, &doc, &jd, .{});
        defer {
            for (syms) |*s| s.deinit(allocator);
            allocator.free(syms);
        }
        try std.testing.expectEqual(@as(usize, 1), syms.len);
        try std.testing.expectEqualStrings("key1", syms[0].name);
        try std.testing.expectEqual(SymbolKind.Array, syms[0].kind);
        try std.testing.expectEqual(@as(usize, 2), syms[0].children.len);
        try std.testing.expectEqualStrings("0", syms[0].children[0].name);
        try std.testing.expectEqualStrings("key2", syms[0].children[0].children[0].name);
        try std.testing.expectEqualStrings("true", syms[0].children[0].children[0].detail.?);
        try std.testing.expectEqualStrings("[]", syms[0].children[1].children[0].detail.?);
    }

    // Result limit
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(allocator);
    try content.append(allocator, '{');
    for (0..100) |i| {
        const s = try std.fmt.allocPrint(allocator, "\"prop{d}\": {d},", .{ i, i });
        defer allocator.free(s);
        try content.appendSlice(allocator, s);
    }
    try content.append(allocator, '}');

    var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, content.items);
    defer doc.deinit();
    var jd = try ls.parseJSONDocument(&doc);
    defer jd.deinit();

    var exceeded_count: usize = 0;
    const on_exceeded = struct {
        fn f(ctx: *anyopaque, _: []const u8) void {
            const c: *usize = @ptrCast(@alignCast(ctx));
            c.* += 1;
        }
    }.f;

    const flat = try ls.findDocumentSymbols(allocator, &doc, &jd, .{
        .result_limit = 10,
        .on_result_limit_exceeded = .{ .context = &exceeded_count, .onExceeded = on_exceeded },
    });
    defer {
        for (flat) |*s| s.deinit(allocator);
        allocator.free(flat);
    }
    try std.testing.expectEqual(@as(usize, 10), flat.len);
    try std.testing.expectEqual(@as(usize, 1), exceeded_count);
}

test "documentSymbols: colors, presentations, and vocabulary gating" {
    const allocator = std.testing.allocator;
    {
        var ls = try ls_mod.getLanguageService(allocator, .{ .client_capabilities = ls_mod.ClientCapabilities.LATEST });
        defer ls.deinit();

        const schema_json =
            \\{
            \\  "type": "object",
            \\  "properties": {
            \\    "a": { "type": "number", "format": "color" },
            \\    "b": { "type": "string", "format": "color" }
            \\  }
            \\}
        ;
        var parsed = (try jsonc.parse(allocator, schema_json, null, .{})).?;
        defer parsed.deinit(allocator);
        const patterns = [_][]const u8{"*.json"};
        const schemas = [_]ls_mod.types.SchemaConfiguration{.{
            .uri = "http://myschemastore/test1",
            .file_match = &patterns,
            .schema = parsed,
        }};
        try ls.configure(.{ .schemas = &schemas });

        var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, "{ \"a\": \"#FF00FF\", \"b\": \"#FF0000\" }");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();

        const infos = try ls.findDocumentColors(allocator, &doc, &jd, .{});
        defer allocator.free(infos);
        try std.testing.expectEqual(@as(usize, 2), infos.len);
        try std.testing.expectEqual(@as(usize, 7), doc.offsetAt(infos[0].range.start));
        try std.testing.expectEqual(@as(usize, 23), doc.offsetAt(infos[1].range.start));
        try std.testing.expectEqual(colorFrom256RGB(255, 0, 255, 1.0), infos[0].color);
        try std.testing.expectEqual(colorFrom256RGB(255, 0, 0, 1.0), infos[1].color);

        const range = Range.create(Position.create(0, 0), Position.create(0, 1));
        const pres1 = try ls_mod.LanguageService.getColorPresentations(allocator, colorFrom256RGB(255, 0, 0, 1.0), range);
        defer {
            for (pres1) |*p| p.deinit(allocator);
            allocator.free(pres1);
        }
        try std.testing.expectEqualStrings("#ff0000", pres1[0].label);
        try std.testing.expectEqualStrings("\"#ff0000\"", pres1[0].text_edit.?.new_text);

        const pres2 = try ls_mod.LanguageService.getColorPresentations(allocator, colorFrom256RGB(77, 33, 111, 0.5), range);
        defer {
            for (pres2) |*p| p.deinit(allocator);
            allocator.free(pres2);
        }
        try std.testing.expectEqualStrings("#4d216f80", pres2[0].label);
    }

    // Vocabulary gating
    {
        var dummy: u8 = 0;
        const req_fn = struct {
            fn get(_: *anyopaque, alloc: std.mem.Allocator, uri: []const u8) ls_mod.types.SchemaRequestResult {
                if (std.mem.eql(u8, uri, "http://myschemastore/custom-vocab-meta")) {
                    return .{ .ok = alloc.dupe(u8, "{\"$vocabulary\":{\"https://json-schema.org/draft/2019-09/vocab/core\":true}}") catch unreachable };
                }
                return .{ .err = .{ .message = alloc.dupe(u8, "Resource not found") catch unreachable } };
            }
        }.get;

        var ls = try ls_mod.getLanguageService(allocator, .{
            .schema_request_service = .{ .context = &dummy, .getContentFn = req_fn },
            .client_capabilities = ls_mod.ClientCapabilities.LATEST,
        });
        defer ls.deinit();

        const schema_json =
            \\{
            \\  "$schema": "http://myschemastore/custom-vocab-meta",
            \\  "type": "object",
            \\  "properties": { "a": { "type": "string", "format": "color" } }
            \\}
        ;
        var parsed = (try jsonc.parse(allocator, schema_json, null, .{})).?;
        defer parsed.deinit(allocator);
        const patterns = [_][]const u8{"*.json"};
        const schemas = [_]ls_mod.types.SchemaConfiguration{.{
            .uri = "http://myschemastore/vocab-gate-test",
            .file_match = &patterns,
            .schema = parsed,
        }};
        try ls.configure(.{ .schemas = &schemas });

        var doc = try TextDocument.create(allocator, "test://test.json", "json", 0, "{ \"a\": \"#FF00FF\" }");
        defer doc.deinit();
        var jd = try ls.parseJSONDocument(&doc);
        defer jd.deinit();

        const infos = try ls.findDocumentColors(allocator, &doc, &jd, .{});
        defer allocator.free(infos);
        try std.testing.expectEqual(@as(usize, 0), infos.len);
    }
}
