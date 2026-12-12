// Benchmark suite for the native Zig Markdown language service and server
// (`parserAdapter`, `vscode-markdown-languageservice`, and `markdownLanguageServer`).
//
// Measures wall time (ns/op) and heap allocation activity (allocs/op, bytes/op,
// live_delta) across parsing, TOC/definitions, document links, symbols, folding,
// hover, definition, highlights, selection ranges, path completions, diagnostics,
// workspace intelligence (symbols/references/rename/fileRename), incremental edits,
// and code actions.
//
// Run with:
//   zig build bench-markdown -Doptimize=ReleaseFast
//   zig build bench-markdown -Doptimize=ReleaseFast -Dmarkdown-bench-filter="diagnostics"
const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const server_mod = @import("../markdownLanguageServer.zig");
const Server = server_mod.Server;
const parser_adapter = @import("../../parserAdapter.zig");
const text_document = @import("../../vscode-markdown-languageservice/src/types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const toc_mod = @import("../../vscode-markdown-languageservice/src/tableOfContents.zig");
const link_definitions = @import("../../vscode-markdown-languageservice/src/linkDefinitions.zig");
const document_links = @import("../../vscode-markdown-languageservice/src/languageFeatures/documentLinks.zig");
const document_symbol = @import("../../vscode-markdown-languageservice/src/types/documentSymbol.zig");
const workspace_symbols = @import("../../vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig");
const diagnostics_mod = @import("../../vscode-markdown-languageservice/src/languageFeatures/diagnostics.zig");
const code_action_types = @import("../../vscode-markdown-languageservice/src/languageFeatures/codeActions/codeActionTypes.zig");
const workspace_mod = @import("../../vscode-markdown-languageservice/src/workspace.zig");
const uri_mod = @import("../../vscode-markdown-languageservice/src/util/uri.zig");
const URI = uri_mod.URI;
const Position = @import("../../vscode-markdown-languageservice/src/types/position.zig").Position;
const Range = @import("../../vscode-markdown-languageservice/src/types/range.zig").Range;
const in_memory_ws = @import("../../vscode-markdown-languageservice/src/test/inMemoryWorkspace.zig");
const InMemoryWorkspace = in_memory_ws.InMemoryWorkspace;
const InMemoryDocument = in_memory_ws.InMemoryDocument;

fn enabled() bool {
    return build_options.bench;
}

fn nowNs(io: Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    requested_bytes: usize = 0,
    live_bytes: usize = 0,

    const Snapshot = struct {
        allocs: usize,
        resizes: usize,
        remaps: usize,
        frees: usize,
        requested_bytes: usize,
        live_bytes: usize,
    };

    fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .allocs = self.allocs,
            .resizes = self.resizes,
            .remaps = self.remaps,
            .frees = self.frees,
            .requested_bytes = self.requested_bytes,
            .live_bytes = self.live_bytes,
        };
    }

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr);
        if (ptr != null) {
            self.allocs += 1;
            self.requested_bytes += len;
            self.live_bytes += len;
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.resizes += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (ptr != null) {
            self.remaps += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.requested_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes -|= (memory.len - new_len);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn reportMetric(
    name: []const u8,
    ops: usize,
    elapsed_ns: i64,
    before: CountingAllocator.Snapshot,
    after: CountingAllocator.Snapshot,
    sink: usize,
) void {
    const ops_f: f64 = @floatFromInt(@max(ops, 1));
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / ops_f;
    const allocs_delta = after.allocs - before.allocs;
    const allocs_per_op = @as(f64, @floatFromInt(allocs_delta)) / ops_f;
    const bytes_delta = after.requested_bytes - before.requested_bytes;
    const bytes_per_op = @as(f64, @floatFromInt(bytes_delta)) / ops_f;
    const live_delta: i64 = @as(i64, @intCast(after.live_bytes)) - @as(i64, @intCast(before.live_bytes));
    std.debug.print(
        "[md-bench] {s:<50} ops={d:<4} {d:>11.1} ns/op  allocs/op={d:>9.1}  bytes/op={d:>12.1}  live_delta={d}  (sink={d})\n",
        .{ name, ops, ns_per_op, allocs_per_op, bytes_per_op, live_delta, sink },
    );
}

const BenchEnv = struct {
    counter: CountingAllocator,
    fixture_arena: std.heap.ArenaAllocator,

    fn initInPlace(self: *BenchEnv) void {
        self.counter = .{ .child = std.heap.c_allocator };
        self.fixture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }

    fn deinit(self: *BenchEnv) void {
        self.fixture_arena.deinit();
        std.debug.assert(self.counter.live_bytes == 0);
    }

    fn allocator(self: *BenchEnv) Allocator {
        return self.counter.allocator();
    }

    fn fixtureAllocator(self: *BenchEnv) Allocator {
        return self.fixture_arena.allocator();
    }
};

/// Generate a realistic Markdown document with headings, inline/reference/angle/HTML/auto links,
/// inline code, fenced code blocks, GFM tables, and HTML id anchors.
fn generateMarkdownDocument(allocator: Allocator, sections: usize, doc_index: usize, total_docs: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "# Document {d} Overview\n\n", .{doc_index});
    try out.appendSlice(allocator, "Introductory paragraph with **bold**, *italic*, `inline_code()` and a <https://example.com/guide> autolink.\n\n");

    for (0..sections) |i| {
        const next_doc = (doc_index + 1) % @max(total_docs, 1);
        const prev_section = if (i > 0) i - 1 else 0;
        try out.print(allocator, "## Section {d} Topic Alpha\n\n", .{i});
        try out.print(
            allocator,
            "See [prev section](#section-{d}-topic-alpha), [sibling doc](./doc-{d}.md#section-{d}-topic-alpha), " ++
                "and [reference link][ref-{d}] plus ![diagram](./assets/img-{d}.png).\n\n",
            .{ prev_section, next_doc, i % 10, i, i % 8 },
        );
        try out.print(
            allocator,
            "Also check <a href=\"./doc-{d}.md#anchor-{d}\">HTML link</a> and <span id=\"anchor-{d}\">Anchor {d}</span> " ++
                "with `ignored [link](#fake)` inside code.\n\n",
            .{ next_doc, i % 10, i, i },
        );
        if (i % 4 == 0) {
            try out.appendSlice(
                allocator,
                "| Column A | Column B | Link |\n" ++
                    "| --- | --- | --- |\n" ++
                    "| `a \\| b` | value | [ext](https://example.org/docs) |\n\n",
            );
        }
        if (i % 5 == 0) {
            try out.appendSlice(
                allocator,
                "```zig\n" ++
                    "const x = \"[not a link](foo.md)\";\n" ++
                    "// # Not a heading\n" ++
                    "```\n\n",
            );
        }
    }

    // Emit definitions in reverse order so organizeLinkDefinitions has real work to do.
    var rev = sections;
    while (rev > 0) {
        rev -= 1;
        try out.print(allocator, "[ref-{d}]: <https://example.com/ref/{d}> \"Reference {d}\"\n", .{ rev, rev, rev });
    }
    try out.appendSlice(allocator, "[unused-def-1]: https://unused.example.com/one\n");
    return out.toOwnedSlice(allocator);
}

const BenchWorkspace = struct {
    workspace: InMemoryWorkspace,
    uris: [][]const u8,
    texts: [][]const u8,

    fn init(arena: Allocator, doc_count: usize, sections_per_doc: usize) !BenchWorkspace {
        const docs = try arena.alloc(InMemoryDocument, doc_count);
        const uris = try arena.alloc([]const u8, doc_count);
        const texts = try arena.alloc([]const u8, doc_count);
        for (0..doc_count) |i| {
            const uri = try std.fmt.allocPrint(arena, "file:///workspace/doc-{d}.md", .{i});
            const text = try generateMarkdownDocument(arena, sections_per_doc, i, doc_count);
            uris[i] = uri;
            texts[i] = text;
            docs[i] = .{ .uri = uri, .text = text };
        }
        const files = try arena.alloc([]const u8, 8);
        for (0..8) |i| {
            files[i] = try std.fmt.allocPrint(arena, "file:///workspace/assets/img-{d}.png", .{i});
        }
        const roots = try arena.alloc(URI, 1);
        roots[0] = try uri_mod.parse(arena, "file:///workspace");
        const ws = InMemoryWorkspace{
            .documents = docs,
            .additional_files = files,
            .roots = roots,
        };
        return .{ .workspace = ws, .uris = uris, .texts = texts };
    }
};

test "benchmark: Markdown parse + TOC + definitions (small/medium/large)" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const small_text = try generateMarkdownDocument(env.fixtureAllocator(), 12, 0, 1);
    const medium_text = try generateMarkdownDocument(env.fixtureAllocator(), 100, 0, 1);
    const large_text = try generateMarkdownDocument(env.fixtureAllocator(), 500, 0, 1);

    const cases = [_]struct { label: []const u8, text: []const u8, ops: usize }{
        .{ .label = "parse+toc+defs small (~6KB)", .text = small_text, .ops = 400 },
        .{ .label = "parse+toc+defs medium (~50KB)", .text = medium_text, .ops = 80 },
        .{ .label = "parse+toc+defs large (~250KB)", .text = large_text, .ops = 15 },
    };

    for (cases) |c| {
        const alloc = env.allocator();
        // Warmup
        {
            var doc = try TextDocument.init(alloc, "file:///workspace/doc-0.md", "markdown", 1, c.text);
            defer doc.deinit();
            var parsed = try parser_adapter.parse(alloc, &doc);
            defer parsed.deinit();
            var toc = try toc_mod.create(alloc, parsed.tokens, &doc);
            defer toc.deinit();
            var defs = try link_definitions.collect(alloc, &doc, &parsed.no_link_ranges);
            defer defs.deinit();
        }

        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..c.ops) |_| {
            var doc = try TextDocument.init(alloc, "file:///workspace/doc-0.md", "markdown", 1, c.text);
            defer doc.deinit();
            var parsed = try parser_adapter.parse(alloc, &doc);
            defer parsed.deinit();
            var toc = try toc_mod.create(alloc, parsed.tokens, &doc);
            defer toc.deinit();
            var defs = try link_definitions.collect(alloc, &doc, &parsed.no_link_ranges);
            defer defs.deinit();
            sink += toc.entries.len + defs.items.len;
        }
        const elapsed = nowNs(io) - start;
        const after = env.counter.snapshot();
        reportMetric(c.label, c.ops, elapsed, before, after, sink);
    }
}

test "benchmark: Markdown documentLinks compute and Server.documentLinks" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const small_text = try generateMarkdownDocument(env.fixtureAllocator(), 12, 0, 1);
    const medium_text = try generateMarkdownDocument(env.fixtureAllocator(), 100, 0, 1);
    const large_text = try generateMarkdownDocument(env.fixtureAllocator(), 500, 0, 1);

    const cases = [_]struct { label: []const u8, text: []const u8, ops: usize }{
        .{ .label = "documentLinks.compute small (~6KB)", .text = small_text, .ops = 300 },
        .{ .label = "documentLinks.compute medium (~50KB)", .text = medium_text, .ops = 60 },
        .{ .label = "documentLinks.compute large (~250KB)", .text = large_text, .ops = 10 },
    };

    for (cases) |c| {
        const alloc = env.allocator();
        var doc = try TextDocument.init(env.fixtureAllocator(), "file:///workspace/doc-0.md", "markdown", 1, c.text);
        var parsed = try parser_adapter.parse(env.fixtureAllocator(), &doc);

        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..c.ops) |_| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var links = try document_links.compute(arena.allocator(), &doc, &parsed.no_link_ranges, workspace_mod.empty_workspace);
            defer links.deinit();
            sink += links.links.len;
        }
        const elapsed = nowNs(io) - start;
        const after = env.counter.snapshot();
        reportMetric(c.label, c.ops, elapsed, before, after, sink);
    }

    // Server.documentLinks (resolving target URIs & TOC fragments) on medium doc
    {
        const alloc = env.allocator();
        var server = Server.init(alloc, io);
        defer server.deinit();
        try server.openDocument("file:///workspace/doc-0.md", "markdown", 1, try alloc.dupe(u8, medium_text));
        defer server.closeDocument("file:///workspace/doc-0.md");

        // Warm links cache once
        {
            const links = try server.documentLinks(alloc, "file:///workspace/doc-0.md", 1);
            for (links) |*l| l.deinit(alloc);
            alloc.free(links);
        }

        const ops: usize = 80;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const links = try server.documentLinks(alloc, "file:///workspace/doc-0.md", 1);
            sink += links.len;
            for (links) |*l| l.deinit(alloc);
            alloc.free(links);
        }
        const elapsed = nowNs(io) - start;
        const after = env.counter.snapshot();
        reportMetric("Server.documentLinks warm medium (~50KB)", ops, elapsed, before, after, sink);
    }
}

test "benchmark: Markdown symbols, folding, hover, definition, highlights, selectionRanges" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const medium_text = try generateMarkdownDocument(env.fixtureAllocator(), 100, 0, 1);
    const large_text = try generateMarkdownDocument(env.fixtureAllocator(), 500, 0, 1);
    const alloc = env.allocator();

    var server = Server.init(alloc, io);
    defer server.deinit();
    server.installWorkspace(&.{});
    try server.openDocument("file:///workspace/med.md", "markdown", 1, try alloc.dupe(u8, medium_text));
    defer server.closeDocument("file:///workspace/med.md");
    try server.openDocument("file:///workspace/large.md", "markdown", 1, try alloc.dupe(u8, large_text));
    defer server.closeDocument("file:///workspace/large.md");

    // Warm caches
    {
        const s = try server.documentSymbols(alloc, "file:///workspace/med.md", 1, true);
        document_symbol.deinitSymbols(alloc, s);
        const sl = try server.documentSymbols(alloc, "file:///workspace/large.md", 1, true);
        document_symbol.deinitSymbols(alloc, sl);
        const l = try server.documentLinks(alloc, "file:///workspace/med.md", 1);
        for (l) |*item| item.deinit(alloc);
        alloc.free(l);
    }

    // documentSymbols (medium & large)
    {
        const ops: usize = 300;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const syms = try server.documentSymbols(alloc, "file:///workspace/med.md", 1, true);
            sink += syms.len;
            document_symbol.deinitSymbols(alloc, syms);
        }
        reportMetric("Server.documentSymbols medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 80;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const syms = try server.documentSymbols(alloc, "file:///workspace/large.md", 1, true);
            sink += syms.len;
            document_symbol.deinitSymbols(alloc, syms);
        }
        reportMetric("Server.documentSymbols large (~250KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // foldingRanges (medium & large)
    {
        const ops: usize = 200;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const folds = try server.foldingRanges(alloc, "file:///workspace/med.md", 1);
            sink += folds.len;
            alloc.free(folds);
        }
        reportMetric("Server.foldingRanges medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 40;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const folds = try server.foldingRanges(alloc, "file:///workspace/large.md", 1);
            sink += folds.len;
            alloc.free(folds);
        }
        reportMetric("Server.foldingRanges large (~250KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // hover, definition, documentHighlights, selectionRanges on medium doc
    const link_pos = Position{ .line = 6, .character = 22 };
    const img_pos = Position{ .line = 6, .character = 142 };
    const header_pos = Position{ .line = 4, .character = 5 };
    {
        const ops: usize = 400;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            if (try server.hover(alloc, "file:///workspace/med.md", 1, img_pos)) |h| {
                var owned = h;
                sink += owned.contents.value.len;
                owned.deinit();
            }
        }
        reportMetric("Server.hover medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 400;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            if (try server.definition(alloc, "file:///workspace/med.md", 1, link_pos)) |loc| {
                var owned = loc;
                sink += owned.range.start.line + 1;
                owned.deinit(alloc);
            }
        }
        reportMetric("Server.definition medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 200;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const hl = try server.documentHighlights(alloc, "file:///workspace/med.md", 1, header_pos);
            sink += hl.len;
            alloc.free(hl);
        }
        reportMetric("Server.documentHighlights medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 100;
        const positions = [_]Position{ header_pos, link_pos };
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var ranges = try server.selectionRanges(alloc, "file:///workspace/med.md", 1, &positions);
            sink += if (ranges.at(0) != null) 1 else 0;
            ranges.deinit();
        }
        reportMetric("Server.selectionRanges medium (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: Markdown diagnostics (medium cold/warm + cross-file)" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const alloc = env.allocator();
    var ws = try BenchWorkspace.init(env.fixtureAllocator(), 20, 40);
    const diag_opts = diagnostics_mod.DiagnosticOptions{
        .validate_references = .warning,
        .validate_fragment_links = .warning,
        .validate_file_links = .warning,
        .validate_markdown_file_link_fragments = .warning,
        .validate_unused_link_definitions = .hint,
        .validate_duplicate_link_definitions = .warning,
    };

    // Cold diagnostics (fresh server per op)
    {
        const ops: usize = 15;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var server = Server.init(alloc, io);
            defer server.deinit();
            server.setWorkspace(ws.workspace.interface());
            try server.openDocument(ws.uris[0], "markdown", 1, try alloc.dupe(u8, ws.texts[0]));
            var res = try server.diagnostics(alloc, ws.uris[0], 1, diag_opts);
            sink += res.diagnostics.len;
            res.deinit();
        }
        reportMetric("Server.diagnostics cold (20-file ws, 40 sec)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // Warm diagnostics (persistent DiagnosticsManager & TocCache)
    {
        var server = Server.init(alloc, io);
        defer server.deinit();
        server.setWorkspace(ws.workspace.interface());
        try server.openDocument(ws.uris[0], "markdown", 1, try alloc.dupe(u8, ws.texts[0]));
        defer server.closeDocument(ws.uris[0]);

        {
            var warm = try server.diagnostics(alloc, ws.uris[0], 1, diag_opts);
            warm.deinit();
        }

        const ops: usize = 60;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var res = try server.diagnostics(alloc, ws.uris[0], 1, diag_opts);
            sink += res.diagnostics.len;
            res.deinit();
        }
        reportMetric("Server.diagnostics warm (20-file ws, 40 sec)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: Markdown workspace intelligence (60 docs)" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const alloc = env.allocator();
    var ws = try BenchWorkspace.init(env.fixtureAllocator(), 60, 15);

    var server = Server.init(alloc, io);
    defer server.deinit();
    server.setWorkspace(ws.workspace.interface());
    try server.openDocument(ws.uris[0], "markdown", 1, try alloc.dupe(u8, ws.texts[0]));
    defer server.closeDocument(ws.uris[0]);

    // Cold workspaceSymbols (initializes WorkspaceSymbolCache across 60 docs)
    {
        const before = env.counter.snapshot();
        const start = nowNs(io);
        const syms = try server.workspaceSymbols(alloc, "Topic Alpha");
        const elapsed = nowNs(io) - start;
        const sink = syms.len;
        workspace_symbols.deinitSymbols(alloc, syms);
        reportMetric("Server.workspaceSymbols cold (60 docs)", 1, elapsed, before, env.counter.snapshot(), sink);
    }

    // Warm workspaceSymbols
    {
        const ops: usize = 200;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const syms = try server.workspaceSymbols(alloc, "Section 5 Topic");
            sink += syms.len;
            workspace_symbols.deinitSymbols(alloc, syms);
        }
        reportMetric("Server.workspaceSymbols warm (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // Cold + Warm references across 60 docs
    const header_pos = Position{ .line = 4, .character = 5 };
    {
        const before = env.counter.snapshot();
        const start = nowNs(io);
        const refs = try server.references(alloc, ws.uris[0], 1, header_pos, true);
        const elapsed = nowNs(io) - start;
        const sink = refs.len;
        for (refs) |*r| r.deinit(alloc);
        alloc.free(refs);
        reportMetric("Server.references cold (60 docs)", 1, elapsed, before, env.counter.snapshot(), sink);
    }
    {
        const ops: usize = 40;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const refs = try server.references(alloc, ws.uris[0], 1, header_pos, true);
            sink += refs.len;
            for (refs) |*r| r.deinit(alloc);
            alloc.free(refs);
        }
        reportMetric("Server.references warm (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // fileReferences across 60 docs
    {
        const ops: usize = 40;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const refs = try server.fileReferences(alloc, ws.uris[1]);
            sink += refs.len;
            for (refs) |*r| r.deinit(alloc);
            alloc.free(refs);
        }
        reportMetric("Server.fileReferences warm (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // prepareRename + provideRenameEdits across 60 docs
    {
        const ops: usize = 25;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var prepared = try server.prepareRename(alloc, ws.uris[0], 1, header_pos);
            prepared.deinit(alloc);
            if (try server.provideRenameEdits(alloc, ws.uris[0], 1, header_pos, "Renamed Section")) |edit| {
                var owned = edit;
                sink += owned.edit.document_edits.len;
                owned.deinit();
            }
        }
        reportMetric("Server.rename header warm (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // fileRenameEdits across 60 docs
    {
        const ops: usize = 25;
        const renames = [_]server_mod.FileRename{.{
            .old_uri = ws.uris[1],
            .new_uri = "file:///workspace/moved-doc-1.md",
        }};
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            if (try server.fileRenameEdits(alloc, &renames)) |move| {
                var owned = move;
                sink += owned.edit.document_edits.len;
                owned.deinit();
            }
        }
        reportMetric("Server.fileRenameEdits warm (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // pathCompletions (local # and workspace ##)
    {
        const comp_text = try std.fmt.allocPrint(env.fixtureAllocator(), "{s}\n[c](#", .{ws.texts[0]});
        const comp_uri = "file:///workspace/comp.md";
        try server.openDocument(comp_uri, "markdown", 1, try alloc.dupe(u8, comp_text));
        defer server.closeDocument(comp_uri);
        var lines_count: usize = 0;
        for (comp_text) |ch| if (ch == '\n') {
            lines_count += 1;
        };
        const pos = Position{ .line = lines_count, .character = 5 };

        const ops: usize = 100;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var list = try server.pathCompletions(alloc, comp_uri, 1, pos, true, .on_double_hash);
            sink += list.items.len;
            list.deinit();
        }
        reportMetric("Server.pathCompletions local # (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
    {
        const comp_text = try std.fmt.allocPrint(env.fixtureAllocator(), "{s}\n[c](##", .{ws.texts[0]});
        const comp_uri = "file:///workspace/comp2.md";
        try server.openDocument(comp_uri, "markdown", 1, try alloc.dupe(u8, comp_text));
        defer server.closeDocument(comp_uri);
        var lines_count: usize = 0;
        for (comp_text) |ch| if (ch == '\n') {
            lines_count += 1;
        };
        const pos = Position{ .line = lines_count, .character = 6 };

        const ops: usize = 15;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            var list = try server.pathCompletions(alloc, comp_uri, 1, pos, true, .on_double_hash);
            sink += list.items.len;
            list.deinit();
        }
        reportMetric("Server.pathCompletions workspace ## (60 docs)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
}

test "benchmark: Markdown incremental edit loop + codeActions (medium 50KB)" {
    if (!enabled()) return error.SkipZigTest;
    const io = std.testing.io;
    var env: BenchEnv = undefined;
    env.initInPlace();
    defer env.deinit();

    const alloc = env.allocator();
    const medium_text = try generateMarkdownDocument(env.fixtureAllocator(), 100, 0, 1);

    var server = Server.init(alloc, io);
    defer server.deinit();
    const uri = "file:///workspace/edit.md";
    try server.openDocument(uri, "markdown", 1, try alloc.dupe(u8, medium_text));
    defer server.closeDocument(uri);

    const diag_opts = diagnostics_mod.DiagnosticOptions{
        .validate_references = .warning,
        .validate_fragment_links = .warning,
        .validate_file_links = .ignore,
        .validate_unused_link_definitions = .hint,
        .validate_duplicate_link_definitions = .warning,
    };

    // Incremental edit loop: changeDocument + symbols + folding + links + diagnostics
    {
        const ops: usize = 30;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        var version: i64 = 1;
        for (0..ops) |i| {
            version += 1;
            const replacement: []const u8 = if (i % 2 == 0) "Overview!" else "Overview.";
            try server.changeDocument(uri, version, &.{.{
                .range_offset = 13,
                .range_length = 8,
                .text = replacement,
            }});
            const syms = try server.documentSymbols(alloc, uri, version, true);
            sink += syms.len;
            document_symbol.deinitSymbols(alloc, syms);

            const folds = try server.foldingRanges(alloc, uri, version);
            sink += folds.len;
            alloc.free(folds);

            const links = try server.documentLinks(alloc, uri, version);
            sink += links.len;
            for (links) |*l| l.deinit(alloc);
            alloc.free(links);

            var diags = try server.diagnostics(alloc, uri, version, diag_opts);
            sink += diags.diagnostics.len;
            diags.deinit();
        }
        reportMetric("Server.incremental edit loop (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }

    // codeActions: organizeLinkDefinitions on medium doc
    {
        const ops: usize = 40;
        const version: i64 = 31;
        const before = env.counter.snapshot();
        const start = nowNs(io);
        var sink: usize = 0;
        for (0..ops) |_| {
            const actions = try server.codeActions(alloc, uri, version, Range.create(0, 0, 10, 0), .{
                .only = &.{"source.organizeLinkDefinitions"},
            });
            sink += actions.len;
            code_action_types.deinitActions(actions);
        }
        reportMetric("Server.codeActions organize (~50KB)", ops, nowNs(io) - start, before, env.counter.snapshot(), sink);
    }
}
