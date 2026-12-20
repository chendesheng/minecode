// Port of `vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.ts`.
//
// The native workspace adapter is synchronous and backed by open documents
// plus local disk reads, so the lazy `MdWorkspaceInfoCache` is currently a
// request-local walk. Results are filtered with the same fuzzyContains helper.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const workspace_cache = @import("../workspaceCache.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const path_util = @import("../util/path.zig");
const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const toc_mod = @import("../tableOfContents.zig");
const document_symbols = @import("documentSymbols.zig");
const document_symbol_mod = @import("../types/documentSymbol.zig");
const DocumentSymbol = document_symbol_mod.DocumentSymbol;
const Range = @import("../types/range.zig").Range;
const slugify_mod = @import("language_support").slugify;

pub const Symbol = struct {
    name: []u8,
    uri: []u8,
    range: Range,

    pub fn deinit(self: *Symbol, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.uri);
    }
};

pub fn deinitSymbols(allocator: Allocator, symbols: []Symbol) void {
    for (symbols) |*symbol| symbol.deinit(allocator);
    allocator.free(symbols);
}

/// Unfiltered symbols for one document. This is the native shape of the
/// upstream `MdWorkspaceInfoCache<readonly lsp.SymbolInformation[]>` value:
/// `provideWorkspaceSymbols` filters the cached lists by query instead of
/// walking the workspace per request.
pub const Symbols = struct {
    allocator: Allocator,
    items: []Symbol,

    pub fn deinit(self: *Symbols, allocator: Allocator) void {
        _ = allocator;
        deinitSymbols(self.allocator, self.items);
        self.* = undefined;
    }
};

/// Port of `MdWorkspaceSymbolProvider.provideDocumentSymbolInformation`.
/// Uses a temporary scratch arena for the AST/TOC/DocumentSymbol intermediates
/// so persistent caches (`WorkspaceSymbolCache`) only retain the compact
/// `Symbol` list rather than the full AST.
pub fn computeForDocument(allocator: Allocator, document: *const text_document.TextDocument) !Symbols {
    return computeForDocumentWithScratch(allocator, allocator, document);
}

pub fn computeForDocumentWithScratch(
    allocator: Allocator,
    scratch_allocator: Allocator,
    document: *const text_document.TextDocument,
) !Symbols {
    var scratch_state = std.heap.ArenaAllocator.init(scratch_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var parsed = try parser_adapter.parse(scratch, document);
    defer parsed.deinit();
    var toc = try toc_mod.create(scratch, parsed.tokens, document);
    defer toc.deinit();
    const document_symbol_list = try document_symbols.provide(scratch, &toc, &.{}, .{});
    defer document_symbol_mod.deinitSymbols(scratch, document_symbol_list);

    var result: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (result.items) |*symbol| symbol.deinit(allocator);
        result.deinit(allocator);
    }
    try appendDocumentSymbols(allocator, document.uri, document_symbol_list, &result);
    return .{ .allocator = allocator, .items = try result.toOwnedSlice(allocator) };
}

fn appendDocumentSymbols(
    allocator: Allocator,
    uri: []const u8,
    symbols: []const DocumentSymbol,
    result: *std.ArrayList(Symbol),
) !void {
    for (symbols) |symbol| {
        const name = try allocator.dupe(u8, symbol.name);
        errdefer allocator.free(name);
        const resource = try allocator.dupe(u8, uri);
        errdefer allocator.free(resource);
        try result.append(allocator, .{
            .name = name,
            .uri = resource,
            .range = symbol.selection_range,
        });
        try appendDocumentSymbols(allocator, uri, symbol.children, result);
    }
}

/// Port of `MdWorkspaceSymbolProvider.provideWorkspaceSymbols` over cached
/// document symbol lists in workspace order.
pub fn collectMatching(
    allocator: Allocator,
    values: []const *Symbols,
    query: []const u8,
) ![]Symbol {
    var result: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (result.items) |*symbol| symbol.deinit(allocator);
        result.deinit(allocator);
    }
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const normalized_query = try lowerAlloc(scratch, query);
    const query_is_ascii = isAscii(normalized_query);
    for (values) |symbols| {
        for (symbols.items) |symbol| {
            const matched = if (query_is_ascii and isAscii(symbol.name))
                fuzzyContainsAsciiIgnoreCase(symbol.name, normalized_query)
            else blk: {
                const lower_name = try lowerAlloc(scratch, symbol.name);
                break :blk fuzzyContains(lower_name, normalized_query);
            };
            if (!matched) continue;
            const name = try allocator.dupe(u8, symbol.name);
            errdefer allocator.free(name);
            const uri = try allocator.dupe(u8, symbol.uri);
            errdefer allocator.free(uri);
            try result.append(allocator, .{ .name = name, .uri = uri, .range = symbol.range });
        }
    }
    return result.toOwnedSlice(allocator);
}

fn isAscii(value: []const u8) bool {
    for (value) |b| if (b >= 0x80) return false;
    return true;
}

fn fuzzyContainsAsciiIgnoreCase(haystack: []const u8, lower_needle: []const u8) bool {
    if (lower_needle.len == 0) return true;
    var n_idx: usize = 0;
    for (haystack) |byte| {
        if (std.ascii.toLower(byte) == lower_needle[n_idx]) {
            n_idx += 1;
            if (n_idx == lower_needle.len) return true;
        }
    }
    return false;
}

/// Persistent workspace symbol cache owned by the language server.
pub const WorkspaceSymbolCache = struct {
    cache: workspace_cache.WorkspaceInfoCache(Symbols),

    pub fn init(allocator: Allocator, workspace: IWorkspace) WorkspaceSymbolCache {
        return .{ .cache = .init(allocator, workspace, computeValue, deinitValue) };
    }

    fn computeValue(
        allocator: Allocator,
        scratch_allocator: Allocator,
        document: *const text_document.TextDocument,
        _: IWorkspace,
    ) !Symbols {
        return computeForDocumentWithScratch(allocator, scratch_allocator, document);
    }

    fn deinitValue(allocator: Allocator, value: *Symbols) void {
        value.deinit(allocator);
    }

    pub fn deinit(self: *WorkspaceSymbolCache) void {
        self.cache.deinit();
        self.* = undefined;
    }

    pub fn values(self: *WorkspaceSymbolCache, allocator: Allocator) ![]*Symbols {
        return self.cache.values(allocator);
    }

    pub fn onDocumentChanged(self: *WorkspaceSymbolCache, document: workspace_cache.DocumentInfo) !void {
        try self.cache.onDocumentChanged(document);
    }

    pub fn onDocumentCreated(self: *WorkspaceSymbolCache, document: workspace_cache.DocumentInfo) !void {
        try self.cache.onDocumentCreated(document);
    }

    pub fn onDocumentDeleted(self: *WorkspaceSymbolCache, resource: URI) void {
        self.cache.onDocumentDeleted(resource);
    }

    pub fn onResourceCreated(self: *WorkspaceSymbolCache, resource: URI) !void {
        try self.cache.onResourceCreated(resource);
    }

    pub fn onResourceChanged(self: *WorkspaceSymbolCache, resource: URI) !void {
        try self.cache.onResourceChanged(resource);
    }
};

pub fn compute(
    allocator: Allocator,
    workspace: IWorkspace,
    config: *const LsConfiguration,
    query: []const u8,
) ![]Symbol {
    var result: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (result.items) |*symbol| symbol.deinit(allocator);
        result.deinit(allocator);
    }
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const exclude_matcher = config_mod.ExcludeMatcher.init(scratch, config);
    const normalized_query = try lowerAlloc(scratch, query);

    for (workspace.workspace_folders) |folder| {
        try walk(allocator, scratch, workspace, config, &exclude_matcher, normalized_query, folder, 0, &result);
    }
    return result.toOwnedSlice(allocator);
}

fn walk(
    allocator: Allocator,
    scratch: Allocator,
    workspace: IWorkspace,
    config: *const LsConfiguration,
    exclude_matcher: *const config_mod.ExcludeMatcher,
    normalized_query: []const u8,
    directory: URI,
    depth: usize,
    result: *std.ArrayList(Symbol),
) !void {
    if (depth > 32) return;
    const entries = try workspace.readDirectory(scratch, directory);
    support_sort.stable(workspace_mod.DirectoryEntry, entries, {}, directoryEntryLessThan);
    for (entries) |entry| {
        if (entry.name.len == 0) continue;
        const child = try uri_mod.joinPath(scratch, directory, entry.name);
        if (exclude_matcher.isExcluded(child)) continue;
        if (entry.stat.is_directory) {
            try walk(allocator, scratch, workspace, config, exclude_matcher, normalized_query, child, depth + 1, result);
            continue;
        }
        if (!path_util.looksLikeMarkdownFilePath(config, entry.name)) continue;
        try addDocumentSymbols(allocator, workspace, normalized_query, child, result);
    }
}

fn directoryEntryLessThan(_: void, left: workspace_mod.DirectoryEntry, right: workspace_mod.DirectoryEntry) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn addDocumentSymbols(
    allocator: Allocator,
    workspace: IWorkspace,
    normalized_query: []const u8,
    uri: URI,
    result: *std.ArrayList(Symbol),
) !void {
    var doc_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer doc_arena_state.deinit();
    const doc_arena = doc_arena_state.allocator();
    var document = (try workspace.open(doc_arena, uri)) orelse return;
    defer document.deinit();
    var parsed = parser_adapter.parse(doc_arena, &document.document) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    var toc = toc_mod.create(doc_arena, parsed.tokens, &document.document) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer toc.deinit();
    const symbols = try document_symbols.provide(doc_arena, &toc, &.{}, .{});
    defer document_symbol_mod.deinitSymbols(doc_arena, symbols);
    const uri_string = try uri.toString(doc_arena);
    try appendSymbols(allocator, doc_arena, uri_string, symbols, normalized_query, result);
}

fn appendSymbols(
    allocator: Allocator,
    scratch: Allocator,
    uri: []const u8,
    symbols: []const DocumentSymbol,
    query: []const u8,
    result: *std.ArrayList(Symbol),
) !void {
    for (symbols) |symbol| {
        const lower_name = try lowerAlloc(scratch, symbol.name);
        if (fuzzyContains(lower_name, query)) {
            const name = try allocator.dupe(u8, symbol.name);
            errdefer allocator.free(name);
            const uri_copy = try allocator.dupe(u8, uri);
            errdefer allocator.free(uri_copy);
            try result.append(allocator, .{
                .name = name,
                .uri = uri_copy,
                .range = symbol.selection_range,
            });
        }
        try appendSymbols(allocator, scratch, uri, symbol.children, query, result);
    }
}

fn lowerAlloc(allocator: Allocator, value: []const u8) ![]const u8 {
    return slugify_mod.lowercase(allocator, value);
}

/// Port of `util/string.ts` `fuzzyContains` over Unicode scalar values so
/// multi-byte UTF-8 lead/continuation bytes never produce false matches across
/// unrelated characters.
pub fn fuzzyContains(target: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (target.len < query.len) return false;
    // Fast path for pure-ASCII query and target.
    if (isAllAscii(query) and isAllAscii(target)) {
        var last_index: ?usize = null;
        for (query) |query_char| {
            const start = if (last_index) |index| index + 1 else 0;
            if (start >= target.len) return false;
            const found = std.mem.indexOfScalarPos(u8, target, start, query_char) orelse return false;
            last_index = found;
        }
        return true;
    }
    var target_pos: usize = 0;
    var query_pos: usize = 0;
    while (query_pos < query.len) {
        const q = decodeCodepoint(query, query_pos);
        query_pos += q.len;
        var matched = false;
        while (target_pos < target.len) {
            const t = decodeCodepoint(target, target_pos);
            target_pos += t.len;
            if (t.cp == q.cp) {
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    return true;
}

fn isAllAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

fn decodeCodepoint(text: []const u8, offset: usize) struct { cp: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (offset + len > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(text[offset .. offset + len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}

const testing = @import("std").testing;

const TestWorkspace = struct {
    const source = "# Hello\n\n## World\n";

    fn open(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        _ = context;
        if (!std.mem.endsWith(u8, uri.path, "guide.md")) return null;
        return try workspace_mod.OwnedTextDocument.init(allocator, "file:///root/guide.md", "markdown", 0, source);
    }

    fn stat(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        _ = context;
        _ = allocator;
        return .{ .is_directory = std.mem.eql(u8, uri.path, "/root") };
    }

    fn readDirectory(context: *anyopaque, allocator: Allocator, uri: URI) anyerror![]workspace_mod.DirectoryEntry {
        _ = context;
        if (!std.mem.eql(u8, uri.path, "/root")) return &.{};
        const entries = try allocator.alloc(workspace_mod.DirectoryEntry, 1);
        entries[0] = .{ .name = try allocator.dupe(u8, "guide.md"), .stat = .{ .is_directory = false } };
        return entries;
    }
};

test "workspace symbols: walks a workspace and filters headings" {
    const allocator = testing.allocator;
    var folder_arena = std.heap.ArenaAllocator.init(allocator);
    defer folder_arena.deinit();
    var folders = [_]URI{try uri_mod.parse(folder_arena.allocator(), "file:///root")};
    const workspace = IWorkspace{
        .workspace_folders = &folders,
        .open_markdown_document = TestWorkspace.open,
        .stat = TestWorkspace.stat,
        .read_directory = TestWorkspace.readDirectory,
    };
    const config = LsConfiguration{};
    const symbols = try compute(allocator, workspace, &config, "world");
    defer deinitSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 1), symbols.len);
    try testing.expectEqualStrings("## World", symbols[0].name);
}

test "workspace symbols: fuzzyContains follows upstream order" {
    try testing.expect(fuzzyContains("hello world", "hlo"));
    try testing.expect(fuzzyContains("hello world", ""));
    try testing.expect(!fuzzyContains("hello world", "olleh"));
    try testing.expect(!fuzzyContains("abc", "abcd"));
}
