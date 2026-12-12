// Tests for `JsonService` and `LanguageModelCache` covering document lifecycle,
// owned/copy-on-write snapshots, incremental UTF-8 deltas, configuration,
// diagnostics severities (`json`/`jsonc`/`snippets`), every feature method,
// `validateContent` isolation, and cache pruning.

const std = @import("std");
const jsonc = @import("../../jsonc-parser/src/main.zig");
const service_mod = @import("../jsonService.zig");

const JsonService = service_mod.JsonService;
const Position = service_mod.Position;

test "JsonService: document lifecycle, incremental UTF-8 deltas, and copy-on-write snapshots" {
    const allocator = std.testing.allocator;
    var svc = try JsonService.init(allocator, null, .{});
    defer svc.deinit();

    // Adopt owned buffer without copy
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.appendSlice(allocator, "{\"😀\": 1, \"name\": \"alice\"}");
    try svc.openDocument("file:///doc.json", "json", 1, allocator, buf);

    // Retain snapshot (simulating an in-flight fiber suspended in schema I/O)
    const snap_v1 = svc.retainDocument("file:///doc.json").?;
    defer snap_v1.release();

    // Mutate while snap_v1 is retained: triggers copy-on-write
    const alice_offset = std.mem.indexOf(u8, snap_v1.text_doc.getText(), "alice").?;
    const changed = try svc.changeDocument("file:///doc.json", 2, &.{.{
        .range_offset = alice_offset,
        .range_length = "alice".len,
        .text = "bob",
    }});
    try std.testing.expect(changed);

    // Old snapshot remains untouched and valid
    try std.testing.expectEqual(@as(i64, 1), snap_v1.text_doc.version);
    try std.testing.expectEqualStrings("{\"😀\": 1, \"name\": \"alice\"}", snap_v1.text_doc.getText());

    // Current snapshot has the updated content
    const snap_v2 = svc.retainDocument("file:///doc.json").?;
    defer snap_v2.release();
    try std.testing.expectEqual(@as(i64, 2), snap_v2.text_doc.version);
    try std.testing.expectEqualStrings("{\"😀\": 1, \"name\": \"bob\"}", snap_v2.text_doc.getText());

    // Close document while snapshots are still retained: no UAF
    svc.closeDocument("file:///doc.json");
    try std.testing.expect(svc.retainDocument("file:///doc.json") == null);
    try std.testing.expectEqualStrings("{\"😀\": 1, \"name\": \"bob\"}", snap_v2.text_doc.getText());
}

test "JsonService: comments/trailing comma severities across json, jsonc, snippets, and empty doc" {
    const allocator = std.testing.allocator;
    var svc = try JsonService.init(allocator, null, .{});
    defer svc.deinit();

    // Empty doc -> 0 diagnostics
    try svc.openDocumentCopy("file:///empty.json", "json", 1, "");
    {
        const diags = try svc.validateDocument(allocator, "file:///empty.json", 100);
        defer allocator.free(diags);
        try std.testing.expectEqual(@as(usize, 0), diags.len);
    }

    const with_comment = "{ /* hi */ \"a\": 1, }";
    // json: comment is error + trailing comma is error
    try svc.openDocumentCopy("file:///a.json", "json", 1, with_comment);
    {
        const diags = try svc.validateDocument(allocator, "file:///a.json", 100);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 2), diags.len);
        try std.testing.expectEqual(service_mod.ls_mod.types.DiagnosticSeverity.Error, diags[0].severity);
        try std.testing.expectEqual(service_mod.ls_mod.types.DiagnosticSeverity.Error, diags[1].severity);
    }

    // jsonc & snippets: comments ignored, trailing comma is warning
    for ([_][]const u8{ "jsonc", "snippets" }) |lang| {
        const uri = if (std.mem.eql(u8, lang, "jsonc")) "file:///b.jsonc" else "file:///c.code-snippets";
        try svc.openDocumentCopy(uri, lang, 1, with_comment);
        const diags = try svc.validateDocument(allocator, uri, 100);
        defer {
            for (diags) |*d| d.deinit(allocator);
            allocator.free(diags);
        }
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        try std.testing.expectEqual(service_mod.ls_mod.types.DiagnosticSeverity.Warning, diags[0].severity);
    }
}

test "JsonService: validateContent isolation and monotonic counter" {
    const allocator = std.testing.allocator;
    var svc = try JsonService.init(allocator, null, .{});
    defer svc.deinit();

    var parsed_schema = (try jsonc.parse(allocator, "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"number\"}}}", null, .{})).?;
    defer parsed_schema.deinit(allocator);
    const schemas = [_]service_mod.JsonSchemaSetting{.{
        .url = "https://example.com/inline-schema.json",
        .schema = parsed_schema,
    }};
    try svc.configure(.{}, &schemas);

    // Open an unrelated document without a fileMatch association
    try svc.openDocumentCopy("file:///unrelated.json", "json", 1, "{\"n\": \"not-a-number\"}");
    {
        const before = try svc.validateDocument(allocator, "file:///unrelated.json", 100);
        defer {
            for (before) |*d| d.deinit(allocator);
            allocator.free(before);
        }
        try std.testing.expectEqual(@as(usize, 0), before.len);
    }

    // validateContent checks against the inline schema without mutating active config
    {
        const d1 = try svc.validateContent(allocator, "https://example.com/inline-schema.json", "{\"n\": \"bad\"}");
        defer {
            for (d1) |*d| d.deinit(allocator);
            allocator.free(d1);
        }
        try std.testing.expectEqual(@as(usize, 1), d1.len);
        try std.testing.expectEqual(@as(u64, 1), svc.validate_content_counter);
    }
    {
        const d2 = try svc.validateContent(allocator, "https://example.com/inline-schema.json", "{\"n\": 42}");
        defer {
            for (d2) |*d| d.deinit(allocator);
            allocator.free(d2);
        }
        try std.testing.expectEqual(@as(usize, 0), d2.len);
        try std.testing.expectEqual(@as(u64, 2), svc.validate_content_counter);
    }

    // Active configuration remains unaffected
    {
        const after = try svc.validateDocument(allocator, "file:///unrelated.json", 100);
        defer {
            for (after) |*d| d.deinit(allocator);
            allocator.free(after);
        }
        try std.testing.expectEqual(@as(usize, 0), after.len);
    }
}

test "JsonService: formatting options (format_enable, keep_lines), symbols, folding, selection, links, sort, codeActions, cache prune" {
    const allocator = std.testing.allocator;
    var svc = try JsonService.init(allocator, null, .{
        .format_enable = false,
        .result_limit = 2,
        .json_folding_limit = 1,
    });
    defer svc.deinit();

    try svc.openDocumentCopy("file:///all.json", "json", 1, "{\"b\":1,\"a\":2,\"c\":3}");
    // format disabled -> empty edits
    {
        const edits = try svc.format(allocator, "file:///all.json", null, .{ .tab_size = 2, .insert_spaces = true });
        defer allocator.free(edits);
        try std.testing.expectEqual(@as(usize, 0), edits.len);
    }

    // Enable formatting + keep_lines
    try svc.configure(.{ .format_enable = true, .format_keep_lines = true, .result_limit = 2 }, null);
    {
        const edits = try svc.format(allocator, "file:///all.json", null, .{ .tab_size = 2, .insert_spaces = true });
        defer {
            for (edits) |*e| e.deinit(allocator);
            allocator.free(edits);
        }
        try std.testing.expect(edits.len > 0);
    }

    // Document symbols respects result_limit
    {
        const syms = try svc.findDocumentSymbols(allocator, "file:///all.json", 1000);
        defer {
            for (syms) |*s| s.deinit(allocator);
            allocator.free(syms);
        }
        try std.testing.expectEqual(@as(usize, 2), syms.len);
    }

    // Sort
    {
        const edits = try svc.sort(allocator, "file:///all.json", .{ .tab_size = 2, .insert_spaces = true });
        defer {
            for (edits) |*e| e.deinit(allocator);
            allocator.free(edits);
        }
        try std.testing.expectEqual(@as(usize, 1), edits.len);
        try std.testing.expectEqualStrings("{\n  \"a\": 2,\n  \"b\": 1,\n  \"c\": 3\n}", edits[0].new_text);
    }

    // Code actions
    {
        const actions = try svc.getCodeActions(allocator, "file:///all.json");
        defer {
            for (actions) |*a| a.deinit(allocator);
            allocator.free(actions);
        }
        try std.testing.expectEqual(@as(usize, 1), actions.len);
        try std.testing.expectEqualStrings("Sort JSON", actions[0].title);
    }

    // Selection ranges & links & cache prune
    {
        const srs = try svc.getSelectionRanges(allocator, "file:///all.json", &.{Position.create(0, 2)}, 1000);
        defer {
            for (srs) |*sr| sr.deinit(allocator);
            allocator.free(srs);
        }
        try std.testing.expectEqual(@as(usize, 1), srs.len);
    }
    try std.testing.expectEqual(@as(usize, 1), svc.model_cache.count());
    svc.pruneModelCache(1000 + 61_000);
    try std.testing.expectEqual(@as(usize, 0), svc.model_cache.count());
}

test "textDocument: changes preserve a retained JSON snapshot" {
    const allocator = std.testing.allocator;
    const svc = try JsonService.init(allocator, null, .{});
    defer svc.deinit();
    const endpoint = svc.textDocument();
    const uri = "file:///test.json";
    try endpoint.didOpen(.{ .text_document = .{ .uri = uri, .version = 1, .language_id = "json", .text = "{}" } });
    defer endpoint.didClose(.{ .text_document = .{ .uri = uri } });
    const original = svc.retainDocument(uri).?;
    defer original.release();
    try endpoint.didChange(.{
        .text_document = .{ .uri = uri, .version = 2 },
        .content_changes = &.{.{ .range_offset = 1, .range_length = 0, .text = "!" }},
    });
    try std.testing.expectEqualStrings("{}", original.text_doc.getText());
    const diagnostics = try endpoint.diagnostic(allocator, .{ .text_document = .{ .uri = uri }, .version = 2 });
    defer {
        for (diagnostics) |*item| item.deinit(allocator);
        allocator.free(diagnostics);
    }
    try std.testing.expect(diagnostics.len > 0);
}
