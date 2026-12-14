comptime {
    _ = @import("./vs/workbench/services/language/common/markdownLanguageClient.zig");
    _ = @import("./vs/workbench/services/language/common/markdownLanguageClient.test.zig");
    _ = @import("./vs/workbench/services/language/common/markdownLanguageFeatures.zig");
    _ = @import("extensions/markdown-language-features/src/markdownConfiguration.zig");
    _ = @import("./vs/workbench/services/language/common/markdownLanguageFeatures.test.zig");
}

// Exercise both package boundaries using exactly the same typed LSP requests.
test "language servers: UTF-8 textDocument lifecycle and versioned requests" {
    const std = @import("std");
    const json = @import("json_language_server");
    const markdown = @import("markdown_language_server");
    const lsp = json.lsp;
    const allocator = std.testing.allocator;
    const json_server = try json.Server.init(allocator, null, .{});
    defer json_server.deinit();
    var markdown_server = markdown.Server.init(allocator, std.testing.io);
    defer markdown_server.deinit();

    inline for (.{ json_server.textDocument(), markdown_server.textDocument() }, .{ "json", "markdown" }, .{ "{\r\n\"😀x\": 1}", "\r\n# 😀x" }, .{ 1, 2 }, .{ "😀new", "# 😀new" }) |endpoint, language, text, start, expected| {
        const uri = "file:///example." ++ language;
        const id: lsp.TextDocumentIdentifier = .{ .uri = uri };
        try endpoint.didOpen(lsp.DidOpenTextDocumentParams{ .text_document = .{ .uri = uri, .language_id = language, .version = 1, .text = "" } });
        const changes: lsp.DidChangeTextDocumentParams = .{
            .text_document = .{ .uri = uri, .version = 3 },
            .content_changes = &.{
                .{ .text = text },
                .{ .range = lsp.Range.createCoords(1, start + 4, 1, start + 5), .text = "new" },
            },
        };
        try endpoint.didChange(changes);
        try std.testing.expectError(error.StaleVersion, endpoint.didChange(changes));
        try std.testing.expectError(error.StaleVersion, endpoint.documentSymbol(allocator, .{ .text_document = id, .version = 1 }));
        const request: lsp.DocumentParams = .{ .text_document = id };
        const symbols = try endpoint.documentSymbol(allocator, request);
        defer {
            for (symbols) |*symbol| symbol.deinit(allocator);
            allocator.free(symbols);
        }
        endpoint.didClose(lsp.DidCloseTextDocumentParams{ .text_document = id });
        try std.testing.expectError(error.UnknownDocument, endpoint.didChange(changes));
        try std.testing.expectEqual(1, symbols.len);
        try std.testing.expectEqualStrings(expected, symbols[0].name);
    }
}
