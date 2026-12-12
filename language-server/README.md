# In-process language servers

[JSON](../json-language-server/) and [Markdown](../markdown-language-server/)
export `Server`, `TextDocumentService` and the same [`lsp` types](lsp.zig).
Each package can build without the editor. Keep this shared package as a sibling
when using either package outside the checkout.

Construct the language-specific server and keep its address stable.

```zig
const json = try @import("json_language_server").Server.init(allocator, null, .{});
defer json.deinit();
var markdown = @import("markdown_language_server").Server.init(allocator, io);
defer markdown.deinit();
```

Both servers provide the same text document operations. This example uses
Markdown. The JSON equivalent takes a JSON URI, language ID and source text.

```zig
const endpoint = markdown.textDocument();
const uri = "file:///guide.md";
try endpoint.didOpen(.{ .text_document = .{
    .uri = uri, .language_id = "markdown", .version = 1, .text = "# Guide",
} });
defer endpoint.didClose(.{ .text_document = .{ .uri = uri } });
const symbols = try endpoint.documentSymbol(allocator, .{
    .text_document = .{ .uri = uri }, .version = 1,
});
defer {
    for (symbols) |*symbol| symbol.deinit(allocator);
    allocator.free(symbols);
}
```

| Operation | Parameters |
| --- | --- |
| `didOpen`, `didChange`, `didClose` | Corresponding LSP text document notification |
| `documentSymbol`, `foldingRange`, `documentLink`, `diagnostic` | Allocator and `lsp.DocumentParams` |
| `completion`, `hover` | Allocator and `lsp.TextDocumentPositionParams` |

Parameters follow the [LSP text document methods](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/).
Inputs are borrowed for each call. Positions use zero-based lines and UTF-8
byte columns. `didChange` requires a newer version and applies changes in
order. Each change can replace a range or the full text. The native editor
also sends byte offsets and lengths. A request can specify the expected
version to reject stale results before computation.

The endpoint borrows its server. JSON accepts a cache timestamp in `now_ms`.
Markdown accepts provider options such as `include_link_definitions`.
Results keep each package's native types and cleanup methods. Language-specific
operations such as JSON schema configuration and Markdown workspace edits
remain on the server. Workers handle transport and cancellation. There is no
JSON-RPC framing, capability exchange or separate server process.

From the checkout root, run `zig build json-language-server-test` or
`zig build markdown-language-server-test` for independent test binaries.
`zig build test-markdown-language-service` also exercises both packages with
[the same lifecycle test](../src/markdown_language_tests.zig).
