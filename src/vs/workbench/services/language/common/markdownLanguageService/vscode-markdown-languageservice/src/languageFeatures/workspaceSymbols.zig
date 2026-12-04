// Port of `vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.ts`.
//
// The native workspace adapter is synchronous and backed by open documents
// plus local disk reads, so the lazy `MdWorkspaceInfoCache` is currently a
// request-local walk. Results are filtered with the same fuzzyContains helper.

const std = @import("std");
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
pub fn computeForDocument(allocator: Allocator, document: *const text_document.TextDocument) !Symbols {
    var parsed = try parser_adapter.parse(allocator, document);
    defer parsed.deinit();
    var toc = try toc_mod.create(allocator, parsed.tokens, document);
    defer toc.deinit();
    const document_symbol_list = try document_symbols.provide(allocator, &toc, &.{}, .{});
    defer document_symbol_mod.deinitSymbols(allocator, document_symbol_list);

    var result = std.array_list.Managed(Symbol).init(allocator);
    errdefer deinitSymbols(allocator, result.items);
    try appendDocumentSymbols(allocator, document.uri, document_symbol_list, &result);
    return .{ .allocator = allocator, .items = try result.toOwnedSlice() };
}

fn appendDocumentSymbols(
    allocator: Allocator,
    uri: []const u8,
    symbols: []const DocumentSymbol,
    result: *std.array_list.Managed(Symbol),
) !void {
    for (symbols) |symbol| {
        const name = try allocator.dupe(u8, symbol.name);
        errdefer allocator.free(name);
        const resource = try allocator.dupe(u8, uri);
        errdefer allocator.free(resource);
        try result.append(.{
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
    var result = std.array_list.Managed(Symbol).init(allocator);
    errdefer deinitSymbols(allocator, result.items);
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const normalized_query = try lowerAlloc(scratch, query);
    for (values) |symbols| {
        for (symbols.items) |symbol| {
            const lower_name = try lowerAlloc(scratch, symbol.name);
            if (!fuzzyContains(lower_name, normalized_query)) continue;
            const name = try allocator.dupe(u8, symbol.name);
            errdefer allocator.free(name);
            const uri = try allocator.dupe(u8, symbol.uri);
            errdefer allocator.free(uri);
            try result.append(.{ .name = name, .uri = uri, .range = symbol.range });
        }
    }
    return result.toOwnedSlice();
}

/// Persistent workspace symbol cache owned by the language server.
pub const WorkspaceSymbolCache = struct {
    cache: workspace_cache.WorkspaceInfoCache(Symbols),

    pub fn init(allocator: Allocator, workspace: IWorkspace) WorkspaceSymbolCache {
        return .{ .cache = .init(allocator, workspace, computeValue, deinitValue) };
    }

    fn computeValue(allocator: Allocator, document: *const text_document.TextDocument, _: IWorkspace) !Symbols {
        return computeForDocument(allocator, document);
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
    var result = std.array_list.Managed(Symbol).init(allocator);
    errdefer deinitSymbols(allocator, result.items);
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    for (workspace.workspace_folders) |folder| {
        try walk(allocator, scratch, workspace, config, query, folder, 0, &result);
    }
    return result.toOwnedSlice();
}

fn walk(
    allocator: Allocator,
    scratch: Allocator,
    workspace: IWorkspace,
    config: *const LsConfiguration,
    query: []const u8,
    directory: URI,
    depth: usize,
    result: *std.array_list.Managed(Symbol),
) !void {
    if (depth > 32) return;
    const entries = try workspace.readDirectory(scratch, directory);
    for (entries) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const child = try uri_mod.joinPath(scratch, directory, entry.name);
        if (config_mod.isExcludedPathIn(scratch, config, child)) continue;
        if (entry.stat.is_directory) {
            try walk(allocator, scratch, workspace, config, query, child, depth + 1, result);
            continue;
        }
        if (!path_util.looksLikeMarkdownFilePath(config, entry.name)) continue;
        try addDocumentSymbols(allocator, scratch, workspace, query, child, result);
    }
}

fn addDocumentSymbols(
    allocator: Allocator,
    scratch: Allocator,
    workspace: IWorkspace,
    query: []const u8,
    uri: URI,
    result: *std.array_list.Managed(Symbol),
) !void {
    var document = (try workspace.open(scratch, uri)) orelse return;
    defer document.deinit();
    var parsed = parser_adapter.parse(scratch, &document.document) catch return;
    defer parsed.deinit();
    const toc = toc_mod.create(scratch, parsed.tokens, &document.document) catch return;
    defer {
        var owned = toc;
        owned.deinit();
    }
    const symbols = document_symbols.provide(scratch, &toc, &.{}, .{}) catch return;
    defer document_symbol_mod.deinitSymbols(scratch, symbols);
    const uri_string = try uri.toString(scratch);
    const normalized_query = try lowerAlloc(scratch, query);
    try appendSymbols(allocator, uri_string, symbols, normalized_query, result);
}

fn appendSymbols(
    allocator: Allocator,
    uri: []const u8,
    symbols: []const DocumentSymbol,
    query: []const u8,
    result: *std.array_list.Managed(Symbol),
) !void {
    for (symbols) |symbol| {
        const lower_name = try lowerAlloc(allocator, symbol.name);
        defer allocator.free(lower_name);
        if (fuzzyContains(lower_name, query)) {
            try result.append(.{
                .name = try allocator.dupe(u8, symbol.name),
                .uri = try allocator.dupe(u8, uri),
                .range = symbol.selection_range,
            });
        }
        try appendSymbols(allocator, uri, symbol.children, query, result);
    }
}

fn lowerAlloc(allocator: Allocator, value: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, value.len);
    for (value, 0..) |byte, index| out[index] = std.ascii.toLower(byte);
    return out;
}

/// Port of `util/string.ts` `fuzzyContains`.
pub fn fuzzyContains(target: []const u8, query: []const u8) bool {
    if (target.len < query.len) return false;
    var last_index: ?usize = null;
    for (query) |query_char| {
        const start = if (last_index) |index| index + 1 else 0;
        if (start >= target.len) return false;
        const found = std.mem.indexOfScalarPos(u8, target, start, query_char) orelse return false;
        last_index = found;
    }
    return true;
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
