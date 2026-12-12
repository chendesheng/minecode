// Native integration tests for the persistent Markdown workspace cache and the
// filesystem watcher invalidation path in `markdownLanguageServer.zig`.
//
// The fixture uses a real temporary directory so discovery, disk reads and
// write/delete events exercise the same server workspace adapter as the TUI.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const server_mod = @import("markdownLanguageServer.zig");
const Server = server_mod.Server;
const workspace_symbols = @import("../vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig");
const diagnostics_mod = @import("../vscode-markdown-languageservice/src/languageFeatures/diagnostics.zig");
const std_uri = @import("language_support").stdUri;

const Fixture = struct {
    allocator: Allocator,
    tmp: std.testing.TmpDir,
    root_uri: []u8,
    server: Server,

    fn init(allocator: Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(testing.io, &path_buffer);
        const root_path = try allocator.dupe(u8, path_buffer[0..root_len]);
        defer allocator.free(root_path);
        return .{
            .allocator = allocator,
            .tmp = tmp,
            .root_uri = try std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = root_path } }),
            .server = Server.init(allocator, testing.io),
        };
    }

    fn deinit(self: *Fixture) void {
        self.server.deinit();
        self.allocator.free(self.root_uri);
        self.tmp.cleanup();
    }

    /// Must be called after the fixture has reached its final address: the
    /// server workspace adapter stores `self` as its context.
    fn install(self: *Fixture) void {
        self.server.installWorkspaceUri(self.root_uri);
    }

    fn write(self: *Fixture, name: []const u8, text: []const u8) !void {
        var file = try self.tmp.dir.createFile(testing.io, name, .{ .truncate = true });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, text);
    }

    fn remove(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.deleteFile(testing.io, name);
    }

    fn fileUri(self: *Fixture, allocator: Allocator, name: []const u8) ![]u8 {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try self.tmp.dir.realPath(testing.io, &path_buffer);
        const path = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], name });
        defer allocator.free(path);
        return std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = path } });
    }
};

fn deinitRevalidated(allocator: Allocator, documents: []server_mod.RevalidatedDocument) void {
    for (documents) |*document| document.deinit(allocator);
    allocator.free(documents);
}

fn deinitReferences(allocator: Allocator, locations: []Server.ReferenceLocation) void {
    for (locations) |*location| location.deinit(allocator);
    allocator.free(locations);
}

fn expectSymbol(
    symbols: []const workspace_symbols.Symbol,
    name: []const u8,
    uri: []const u8,
) !void {
    for (symbols) |symbol| {
        if (std.mem.eql(u8, symbol.name, name)) {
            try testing.expectEqualStrings(uri, symbol.uri);
            return;
        }
    }
    return error.TestExpectedSymbol;
}

test "markdown server cache: workspace symbols update on watched create, change and delete" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const a_uri = try fixture.fileUri(allocator, "a.md");
    defer allocator.free(a_uri);
    const b_uri = try fixture.fileUri(allocator, "b.md");
    defer allocator.free(b_uri);
    const c_uri = try fixture.fileUri(allocator, "c.md");
    defer allocator.free(c_uri);

    try fixture.write("a.md", "# Alpha\n");
    try fixture.write("b.md", "# Beta\n");

    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "alpha");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 1), symbols.len);
        try expectSymbol(symbols, "# Alpha", a_uri);
    }
    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "beta");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 1), symbols.len);
        try expectSymbol(symbols, "# Beta", b_uri);
    }

    // Watched create: the new document joins the persistent entry list without
    // a full workspace rescan.
    try fixture.write("c.md", "# Gamma\n");
    const created = try fixture.server.applyFileChange(allocator, c_uri, .created);
    defer deinitRevalidated(allocator, created);
    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "gamma");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 1), symbols.len);
        try expectSymbol(symbols, "# Gamma", c_uri);
    }

    // Watched change: only a.md's cached value is dropped.
    try fixture.write("a.md", "# Alpha Renamed\n");
    const changed = try fixture.server.applyFileChange(allocator, a_uri, .changed);
    defer deinitRevalidated(allocator, changed);
    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "renamed");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 1), symbols.len);
        try expectSymbol(symbols, "# Alpha Renamed", a_uri);
    }
    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "beta");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 1), symbols.len);
    }

    // Watched delete: the entry is evicted.
    try fixture.remove("b.md");
    const deleted = try fixture.server.applyFileChange(allocator, b_uri, .deleted);
    defer deinitRevalidated(allocator, deleted);
    {
        const symbols = try fixture.server.workspaceSymbols(allocator, "beta");
        defer workspace_symbols.deinitSymbols(allocator, symbols);
        try testing.expectEqual(@as(usize, 0), symbols.len);
    }
}

test "markdown server cache: references reflect watched creates and changes" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const a_uri = try fixture.fileUri(allocator, "a.md");
    defer allocator.free(a_uri);
    const c_uri = try fixture.fileUri(allocator, "c.md");
    defer allocator.free(c_uri);

    try fixture.write("a.md", "[link](./b.md)\n");
    try fixture.write("b.md", "# Beta\n");
    try fixture.server.openDocument(a_uri, "markdown", 1, try allocator.dupe(u8, "[link](./b.md)\n"));

    {
        const references = try fixture.server.references(allocator, a_uri, 1, .{ .line = 0, .character = 9 }, true);
        defer deinitReferences(allocator, references);
        try testing.expectEqual(@as(usize, 1), references.len);
        try testing.expectEqualStrings(a_uri, references[0].uri);
    }

    // A watched create adds a second file linking to b.md. References are
    // served from the invalidated workspace link cache rather than a rescan.
    try fixture.write("c.md", "[other](./b.md)\n");
    const created = try fixture.server.applyFileChange(allocator, c_uri, .created);
    defer deinitRevalidated(allocator, created);
    {
        const references = try fixture.server.references(allocator, a_uri, 1, .{ .line = 0, .character = 9 }, true);
        defer deinitReferences(allocator, references);
        try testing.expectEqual(@as(usize, 2), references.len);
    }

    // A watched change retargets c.md's link, so only a.md still references
    // b.md.
    try fixture.write("c.md", "[other](./other.md)\n");
    const changed = try fixture.server.applyFileChange(allocator, c_uri, .changed);
    defer deinitRevalidated(allocator, changed);
    {
        const references = try fixture.server.references(allocator, a_uri, 1, .{ .line = 0, .character = 9 }, true);
        defer deinitReferences(allocator, references);
        try testing.expectEqual(@as(usize, 1), references.len);
        try testing.expectEqualStrings(a_uri, references[0].uri);
    }
}

test "markdown server: file references return workspace links to a target file" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const a_uri = try fixture.fileUri(allocator, "a.md");
    defer allocator.free(a_uri);
    const b_uri = try fixture.fileUri(allocator, "b.md");
    defer allocator.free(b_uri);
    const c_uri = try fixture.fileUri(allocator, "c.md");
    defer allocator.free(c_uri);

    try fixture.write("a.md", "[one](./target.md)\n");
    try fixture.write("b.md", "[two](./target.md#section)\n");
    try fixture.write("c.md", "[elsewhere](./other.md)\n");
    try fixture.write("target.md", "# Target\n\n## Section\n");

    const target_uri = try fixture.fileUri(allocator, "target.md");
    defer allocator.free(target_uri);

    const references = try fixture.server.fileReferences(allocator, target_uri);
    defer deinitReferences(allocator, references);
    try testing.expectEqual(@as(usize, 2), references.len);
    var found_a = false;
    var found_b = false;
    for (references) |reference| {
        if (std.mem.eql(u8, reference.uri, a_uri)) found_a = true;
        if (std.mem.eql(u8, reference.uri, b_uri)) found_b = true;
    }
    try testing.expect(found_a);
    try testing.expect(found_b);

    // A resource nothing links to returns an empty owned slice.
    const empty = try fixture.server.fileReferences(allocator, c_uri);
    defer deinitReferences(allocator, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "markdown server cache: watched target change revalidates open document diagnostics" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const a_uri = try fixture.fileUri(allocator, "a.md");
    defer allocator.free(a_uri);
    const b_uri = try fixture.fileUri(allocator, "b.md");
    defer allocator.free(b_uri);
    const unrelated_uri = try fixture.fileUri(allocator, "unrelated.md");
    defer allocator.free(unrelated_uri);

    try fixture.write("a.md", "[link](./b.md#beta)\n");
    try fixture.write("b.md", "# Beta\n");
    try fixture.write("unrelated.md", "# Unrelated\n");
    try fixture.server.openDocument(a_uri, "markdown", 1, try allocator.dupe(u8, "[link](./b.md#beta)\n"));

    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }

    // A heading change in the target invalidates the cached TOC and schedules
    // the open document that links to it, but not unrelated changes.
    {
        const unaffected = try fixture.server.applyFileChange(allocator, unrelated_uri, .changed);
        defer deinitRevalidated(allocator, unaffected);
        try testing.expectEqual(@as(usize, 0), unaffected.len);
    }

    try fixture.write("b.md", "# Gamma\n");
    {
        const affected = try fixture.server.applyFileChange(allocator, b_uri, .changed);
        defer deinitRevalidated(allocator, affected);
        try testing.expectEqual(@as(usize, 1), affected.len);
        try testing.expectEqualStrings(a_uri, affected[0].uri);
    }
    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(diagnostics_mod.DiagnosticCode.link_no_such_header_in_file, result.diagnostics[0].code);
    }

    // Deleting the target revalidates the same document as a missing file.
    try fixture.remove("b.md");
    {
        const affected = try fixture.server.applyFileChange(allocator, b_uri, .deleted);
        defer deinitRevalidated(allocator, affected);
        try testing.expectEqual(@as(usize, 1), affected.len);
    }
    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expect(result.diagnostics.len >= 1);
        try testing.expectEqual(diagnostics_mod.DiagnosticCode.link_no_such_file, result.diagnostics[0].code);
    }
}

test "markdown server cache: diagnostics reuse the manager's linked-file existence state" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const a_uri = try fixture.fileUri(allocator, "a.md");
    defer allocator.free(a_uri);
    const b_uri = try fixture.fileUri(allocator, "b.md");
    defer allocator.free(b_uri);

    try fixture.write("a.md", "[link](./b.md#beta)\n");
    try fixture.write("b.md", "# Beta\n");
    try fixture.server.openDocument(a_uri, "markdown", 1, try allocator.dupe(u8, "[link](./b.md#beta)\n"));

    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }

    // Remove the target without delivering a watcher event. The manager's
    // persisted existence state answers the next link stat, like upstream's
    // `FileLinkState`, so the diagnostics request does not observe the disk.
    try fixture.remove("b.md");
    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }

    // The watcher event flows through `DiagnosticsManager.handleFileChanged`,
    // so the following request sees the file as missing.
    {
        const affected = try fixture.server.applyFileChange(allocator, b_uri, .deleted);
        defer deinitRevalidated(allocator, affected);
        try testing.expectEqual(@as(usize, 1), affected.len);
    }
    {
        var result = try fixture.server.diagnostics(allocator, a_uri, 1, diagnostics_mod.default_diagnostics_options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(diagnostics_mod.DiagnosticCode.link_no_such_file, result.diagnostics[0].code);
    }
}

test "markdown server cache: open document overrides the disk version" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    fixture.install();

    const doc_uri = try fixture.fileUri(allocator, "doc.md");
    defer allocator.free(doc_uri);

    try fixture.write("doc.md", "# Disk\n");
    try fixture.server.openDocument(doc_uri, "markdown", 1, try allocator.dupe(u8, "# Buffer\n"));

    const symbols = try fixture.server.workspaceSymbols(allocator, "buffer");
    defer workspace_symbols.deinitSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 1), symbols.len);
    try expectSymbol(symbols, "# Buffer", doc_uri);

    const disk_symbols = try fixture.server.workspaceSymbols(allocator, "disk");
    defer workspace_symbols.deinitSymbols(allocator, disk_symbols);
    try testing.expectEqual(@as(usize, 0), disk_symbols.len);

    // Deleting the file on disk does not discard the open unsaved buffer.
    try fixture.remove("doc.md");
    {
        const affected = try fixture.server.applyFileChange(allocator, doc_uri, .deleted);
        defer deinitRevalidated(allocator, affected);
    }
    const after_delete = try fixture.server.workspaceSymbols(allocator, "buffer");
    defer workspace_symbols.deinitSymbols(allocator, after_delete);
    try testing.expectEqual(@as(usize, 1), after_delete.len);
}

test "textDocument: sequential Markdown edits invalidate cached headings" {
    const allocator = testing.allocator;
    var server = Server.init(allocator, testing.io);
    defer server.deinit();
    const endpoint = server.textDocument();
    const uri = "file:///test.md";
    try endpoint.didOpen(.{ .text_document = .{ .uri = uri, .version = 1, .language_id = "markdown", .text = "# One" } });
    defer endpoint.didClose(.{ .text_document = .{ .uri = uri } });
    const before = try endpoint.documentSymbol(allocator, .{ .text_document = .{ .uri = uri } });
    defer @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").deinitSymbols(allocator, before);
    try endpoint.didChange(.{
        .text_document = .{ .uri = uri, .version = 2 },
        .content_changes = &.{
            .{ .range_offset = 0, .range_length = 0, .text = "intro\n" },
            .{ .range = @import("lsp").Range.createCoords(1, 2, 1, 5), .text = "Two" },
        },
    });
    const after = try endpoint.documentSymbol(allocator, .{ .text_document = .{ .uri = uri }, .version = 2 });
    defer @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").deinitSymbols(allocator, after);
    try testing.expectEqualStrings("# One", before[0].name);
    try testing.expectEqualStrings("# Two", after[0].name);
}
