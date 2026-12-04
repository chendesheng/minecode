// Port of `vscode-markdown-languageservice/src/test/diagnostic.test.ts`.
//
// Native adaptations:
// - the upstream fixture builds `MdLinkProvider`/`MdTableOfContentsProvider`
//   and calls `DiagnosticComputer.compute`. The native test parses the active
//   document with `parserAdapter` and passes its tokens/no-link ranges to
//   `diagnostics.DiagnosticComputer`; the cross-file resolver is backed by the
//   same in-memory workspace and includes HTML ids, mirroring upstream
//   `get(..., { includeHtmlIds: true })`.
// - `InMemoryWorkspace` is a synchronous `IWorkspace`: documents are addressed
//   by URI identity, `stat` reports files and directories, counts the calls
//   that reach the underlying workspace, and the resolver parses other
//   Markdown documents on demand.
// - the `Diagnostic Manager` cases exercise `DiagnosticsManager`/`FileLinkState`
//   over the same in-memory workspace. The native workspace has no watching
//   contract, so the upstream `watchFile`/`triggerFileDelete` injection is
//   replaced by `DiagnosticsManager.handleFileChanged`; `stat_call_count`
//   stands in for upstream `InMemoryWorkspace.statCallList`.
// - expected ranges are zero-based UTF-8 byte columns, like the rest of the
//   native service.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const diagnostics = @import("../languageFeatures/diagnostics.zig");
const DiagnosticComputer = diagnostics.DiagnosticComputer;
const DiagnosticOptions = diagnostics.DiagnosticOptions;
const DiagnosticLevel = diagnostics.DiagnosticLevel;
const DiagnosticCode = diagnostics.DiagnosticCode;
const DiagnosticSeverity = diagnostics.DiagnosticSeverity;
const toc_mod = @import("../tableOfContents.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const config_mod = @import("../config.zig");

const configuration = config_mod.LsConfiguration{};
const workspace_root = URI{ .scheme = "file", .path = "/workspace" };

const KnownDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// `InMemoryWorkspace` equivalent for the diagnostic tests.
const TestWorkspace = struct {
    documents: []const KnownDocument = &.{},
    files: []const []const u8 = &.{},
    roots: []const URI = &.{},
    /// Calls that reached the underlying workspace `stat`. The manager's
    /// stat-cached adapter must not increase this for already-known links.
    stat_call_count: usize = 0,

    fn interface(self: *TestWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.roots,
            .open_markdown_document = openDocument,
            .stat = statResource,
        };
    }

    fn findDocument(self: *TestWorkspace, allocator: Allocator, uri: URI) !?KnownDocument {
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (URI.equals(known, uri)) return document;
        }
        return null;
    }

    fn exists(self: *TestWorkspace, allocator: Allocator, uri: URI) !bool {
        if (try self.findDocument(allocator, uri) != null) return true;
        for (self.files) |file| {
            const known = try uri_mod.parse(allocator, file);
            if (URI.equals(known, uri)) return true;
        }
        return false;
    }

    fn hasChild(self: *TestWorkspace, allocator: Allocator, uri: URI) !bool {
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (isBelow(uri.path, known.path)) return true;
        }
        for (self.files) |file| {
            const known = try uri_mod.parse(allocator, file);
            if (isBelow(uri.path, known.path)) return true;
        }
        return false;
    }

    fn openDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        const found = (try self.findDocument(allocator, uri)) orelse return null;
        return try workspace_mod.OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
    }

    fn statResource(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        self.stat_call_count += 1;
        if (try self.exists(allocator, uri)) return .{ .is_directory = false };
        if (try self.hasChild(allocator, uri)) return .{ .is_directory = true };
        return null;
    }

    /// `MdTableOfContentsProvider.get(..., { includeHtmlIds: true })`.
    fn resolveToc(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?toc_mod.Resolved {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        var document = (try self.interface().open(allocator, uri)) orelse return null;
        defer document.deinit();
        var parsed = try parser_adapter.parse(allocator, &document.document);
        defer parsed.deinit();
        const toc = try toc_mod.createWithOptions(allocator, parsed.tokens, &document.document, .{
            .include_html_ids = true,
            .no_link_ranges = &parsed.no_link_ranges,
        });
        return .{ .toc = toc };
    }
};

fn isBelow(folder_path: []const u8, candidate_path: []const u8) bool {
    if (candidate_path.len <= folder_path.len) return false;
    if (!std.mem.startsWith(u8, candidate_path, folder_path)) return false;
    return candidate_path[folder_path.len] == '/';
}

/// One upstream document set with the active document parsed and ready.
const Case = struct {
    allocator: Allocator,
    documents: []const KnownDocument,
    files: []const []const u8,
    roots: []const URI,
    workspace: TestWorkspace,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,

    fn init(
        allocator: Allocator,
        documents: []const KnownDocument,
        files: []const []const u8,
        roots: []const URI,
        active: usize,
    ) !Case {
        const source = documents[active];
        var doc = try TextDocument.init(allocator, source.uri, "markdown", 1, source.text);
        errdefer doc.deinit();
        var parsed = try parser_adapter.parse(allocator, &doc);
        errdefer parsed.deinit();
        return .{
            .allocator = allocator,
            .documents = documents,
            .files = files,
            .roots = roots,
            .workspace = .{ .documents = documents, .files = files, .roots = roots },
            .doc = doc,
            .parsed = parsed,
        };
    }

    fn deinit(self: *Case) void {
        self.parsed.deinit();
        self.doc.deinit();
    }

    fn compute(self: *Case, options: DiagnosticOptions) !diagnostics.DiagnosticsResult {
        const resolver = toc_mod.Resolver{
            .context = &self.workspace,
            .get = TestWorkspace.resolveToc,
        };
        const computer = DiagnosticComputer{
            .configuration = &configuration,
            .workspace = self.workspace.interface(),
            .toc_resolver = resolver,
        };
        return computer.compute(
            self.allocator,
            &self.doc,
            self.parsed.tokens,
            &self.parsed.no_link_ranges,
            options,
        );
    }
};

/// Upstream `Diagnostic Manager` fixture: a stateful manager over the
/// in-memory workspace. `handleFileChanged` replaces the upstream
/// `InMemoryWorkspace.watchFile`/`triggerFileDelete` watcher injection.
const ManagerFixture = struct {
    allocator: Allocator,
    workspace: TestWorkspace,
    document: TextDocument,
    parsed: parser_adapter.Parsed,
    manager: diagnostics.DiagnosticsManager,

    /// The manager retains pointers into this struct, so callers must keep it
    /// at a stable address (a local `var`, like the server's heap allocation).
    fn init(
        self: *ManagerFixture,
        allocator: Allocator,
        documents: []const KnownDocument,
        files: []const []const u8,
        roots: []const URI,
        active: usize,
    ) !void {
        const source = documents[active];
        self.allocator = allocator;
        self.workspace = .{ .documents = documents, .files = files, .roots = roots };
        self.document = try TextDocument.init(allocator, source.uri, "markdown", 1, source.text);
        errdefer self.document.deinit();
        self.parsed = try parser_adapter.parse(allocator, &self.document);
        errdefer self.parsed.deinit();
        self.manager.init(allocator, &configuration, self.workspace.interface());
        self.manager.setTocResolver(.{ .context = &self.workspace, .get = TestWorkspace.resolveToc });
    }

    fn deinit(self: *ManagerFixture) void {
        self.manager.deinit();
        self.parsed.deinit();
        self.document.deinit();
    }

    /// `InMemoryDocument.replaceContents` + `workspace.updateDocument`: the
    /// fixture re-parses the new text and keeps the workspace's copy in sync.
    fn setText(self: *ManagerFixture, text: []const u8) !void {
        const uri = self.document.uri;
        var document = try TextDocument.init(self.allocator, uri, "markdown", self.document.version + 1, text);
        errdefer document.deinit();
        var parsed = try parser_adapter.parse(self.allocator, &document);
        errdefer parsed.deinit();
        self.parsed.deinit();
        self.document.deinit();
        self.document = document;
        self.parsed = parsed;
    }

    fn compute(self: *ManagerFixture, options: DiagnosticOptions) !diagnostics.DiagnosticsResult {
        return self.manager.computeDiagnostics(
            self.allocator,
            &self.document,
            self.parsed.tokens,
            &self.parsed.no_link_ranges,
            options,
        );
    }
};

/// Records the `DiagnosticsManager.onLinkedToFileChanged` callback.
const LinkedFileEventRecorder = struct {
    fired: usize = 0,
    changed_path: []const u8 = "",
    linking_count: usize = 0,

    fn onLinkedFileChanged(context: *anyopaque, change: diagnostics.LinkedToFileChanged) void {
        const self: *LinkedFileEventRecorder = @ptrCast(@alignCast(context));
        self.fired += 1;
        self.changed_path = change.changed_resource.path;
        self.linking_count = change.linking_resources.len;
    }
};

fn expectManagerDiagnostics(
    fixture: *ManagerFixture,
    options: DiagnosticOptions,
    expected: []const Range,
) !void {
    var result = try fixture.compute(options);
    defer result.deinit();

    try testing.expectEqual(expected.len, result.diagnostics.len);
    for (expected, 0..) |range, index| {
        try testing.expectEqual(range, result.diagnostics[index].range);
    }
}

fn expectDiagnostics(case: *Case, options: DiagnosticOptions, expected: []const Range) !void {
    var result = try case.compute(options);
    defer result.deinit();

    try testing.expectEqual(expected.len, result.diagnostics.len);
    for (expected, 0..) |range, index| {
        try testing.expectEqual(range, result.diagnostics[index].range);
    }
}

/// Upstream `orderDiagnosticsByRange`.
fn expectDiagnosticsOrderedByRange(case: *Case, options: DiagnosticOptions, expected: []const Range) !void {
    var result = try case.compute(options);
    defer result.deinit();

    std.mem.sort(diagnostics.Diagnostic, result.diagnostics, {}, diagnosticRangeLessThan);

    try testing.expectEqual(expected.len, result.diagnostics.len);
    for (expected, 0..) |range, index| {
        try testing.expectEqual(range, result.diagnostics[index].range);
    }
}

fn diagnosticRangeLessThan(_: void, a: diagnostics.Diagnostic, b: diagnostics.Diagnostic) bool {
    if (a.range.start.line != b.range.start.line) return a.range.start.line < b.range.start.line;
    return a.range.start.character < b.range.start.character;
}

fn defaultOptionsIgnoringUnusedDefinitions() DiagnosticOptions {
    var options = diagnostics.default_diagnostics_options;
    options.validate_unused_link_definitions = .ignore;
    return options;
}

// ─── Diagnostic Computer ────────────────────────────────────────────────────

test "Diagnostic Computer: Should not return any diagnostics for empty document" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "text",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should generate diagnostic for link to file that does not exist" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[bad](/no/such/file.md)
        \\[good](/doc.md)
        \\[good-ref]: /doc.md
        \\[bad-ref]: /no/such/file.md
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, defaultOptionsIgnoringUnusedDefinitions(), &.{
        Range.create(0, 6, 0, 22),
        Range.create(3, 11, 3, 27),
    });
}

test "Diagnostic Computer: Should generate diagnostics for links to header that does not exist in current file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[good](#good-header)
        \\# Good Header
        \\[bad](#no-such-header)
        \\[good](#good-header)
        \\[good-ref]: #good-header
        \\[bad-ref]: #no-such-header
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, defaultOptionsIgnoringUnusedDefinitions(), &.{
        Range.create(2, 6, 2, 21),
        Range.create(5, 11, 5, 26),
    });
}

test "Diagnostic Computer: Should generate diagnostics for links to non-existent headers in other files" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const doc1 =
        \\# My header
        \\[good](#my-header)
        \\[good](/doc1.md#my-header)
        \\[good](doc1.md#my-header)
        \\[good](/doc2.md#other-header)
        \\[bad](/doc2.md#no-such-other-header)
    ;
    const doc2 =
        \\# Other header
    ;
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = doc1 },
        .{ .uri = "file:///workspace/doc2.md", .text = doc2 },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(5, 14, 5, 35),
    });
}

test "Diagnostic Computer: Should support links both with and without .md file extension" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\# My header
        \\[good](#my-header)
        \\[good](/doc.md#my-header)
        \\[good](doc.md#my-header)
        \\[good](/doc#my-header)
        \\[good](doc#my-header)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should generate diagnostics for non-existent link reference" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[good link][good]
        \\[bad link][no-such]
        \\
        \\[good]: http://example.com
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(1, 11, 1, 18),
    });
}

test "Diagnostic Computer: Reference links should be case insensitive" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[good link][GoOd]
        \\
        \\[gOoD]: http://example.com
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should not generate diagnostics for email autolink" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc1.md",
        .text = "a <user@example.com> c",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should not generate diagnostics for html tag that looks like an autolink" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\a <tag>b</tag> c
        \\a <scope:tag>b</scope:tag> c
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should allow ignoring invalid file link using glob" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[text](/no-such-file)
        \\![img](/no-such-file)
        \\[text]: /no-such-file
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = defaultOptionsIgnoringUnusedDefinitions();
    options.ignore_links = &.{"/no-such-file"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: Should be able to disable fragment validation for external files" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "![i](/doc2.md#no-such)" },
        .{ .uri = "file:///workspace/doc2.md", .text = "" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.validate_markdown_file_link_fragments = .ignore;
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: Disabling own fragment validation should also disable path fragment validation by default" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[b](#no-head)
        \\![i](/doc2.md#no-such)
    ;
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = source },
        .{ .uri = "file:///workspace/doc2.md", .text = "" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.validate_fragment_links = .ignore;
    try expectDiagnostics(&case, options, &.{});

    // But we should be able to override the default.
    options.validate_markdown_file_link_fragments = .warning;
    try expectDiagnostics(&case, options, &.{
        Range.create(1, 13, 1, 21),
    });
}

test "Diagnostic Computer: ignoreLinks should allow skipping link to non-existent file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc1.md",
        .text = "[text](/no-such-file#header)",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/no-such-file"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: ignoreLinks should not consider link fragment" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc1.md",
        .text = "[text](/no-such-file#header)",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/no-such-file"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: ignoreLinks should support globs" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\![i](/images/aaa.png)
        \\![i](/images/sub/bbb.png)
        \\![i](/images/sub/sub2/ccc.png)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/images/**/*.png"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: ignoreLinks should support ignoring header" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "![i](#no-such)" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"#no-such"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: ignoreLinks should support ignoring header in file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "![i](/doc2.md#no-such)" },
        .{ .uri = "file:///workspace/doc2.md", .text = "" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/doc2.md#no-such"};
    try expectDiagnostics(&case, options, &.{});

    options.ignore_links = &.{"/doc2.md#*"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: ignoreLinks should support ignore header links if file is ignored" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "![i](/doc2.md#no-such)" },
        .{ .uri = "file:///workspace/doc2.md", .text = "" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/doc2.md"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: Should not detect checkboxes as invalid links" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\- [x]
        \\- [X]
        \\- [ ]
        \\
        \\* [x]
        \\* [X]
        \\* [ ]
        \\
        \\+ [x]
        \\+ [X]
        \\+ [ ]
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.ignore_links = &.{"/doc2.md"};
    try expectDiagnostics(&case, options, &.{});
}

test "Diagnostic Computer: Should detect invalid links with titles" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[link](<no such.md> "text")
        \\[link](<no such.md> 'text')
        \\[link](<no such.md> (text))
        \\[link](no-such.md "text")
        \\[link](no-such.md 'text')
        \\[link](no-such.md (text))
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(0, 8, 0, 18),
        Range.create(1, 8, 1, 18),
        Range.create(2, 8, 2, 18),
        Range.create(3, 7, 3, 17),
        Range.create(4, 7, 4, 17),
        Range.create(5, 7, 5, 17),
    });
}

test "Diagnostic Computer: Should generate diagnostics for non-existent header using file link to own file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[bad](doc.md#no-such)
        \\[bad](doc#no-such)
        \\[bad](/sub/doc.md#no-such)
        \\[bad](/sub/doc#no-such)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/sub/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnosticsOrderedByRange(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(0, 12, 0, 20),
        Range.create(1, 9, 1, 17),
        Range.create(2, 17, 2, 25),
        Range.create(3, 14, 3, 22),
    });
}

test "Diagnostic Computer: Own header link using file path link should be controlled by \"validateMarkdownFileLinkFragments\" instead of \"validateFragmentLinks\"" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[bad](doc.md#no-such)
        \\[bad](doc#no-such)
        \\[bad](/sub/doc.md#no-such)
        \\[bad](/sub/doc#no-such)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/sub/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.validate_fragment_links = .ignore;
    options.validate_markdown_file_link_fragments = .warning;
    try expectDiagnosticsOrderedByRange(&case, options, &.{
        Range.create(0, 12, 0, 20),
        Range.create(1, 9, 1, 17),
        Range.create(2, 17, 2, 25),
        Range.create(3, 14, 3, 22),
    });
}

test "Diagnostic Computer: Should use filename without brackets for bracketed link" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[link](<no such.md>)
        \\
        \\[def]: <no such.md>
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var result = try case.compute(defaultOptionsIgnoringUnusedDefinitions());
    defer result.deinit();

    try testing.expectEqual(@as(usize, 2), result.diagnostics.len);
    try testing.expectEqual(Range.create(0, 8, 0, 18), result.diagnostics[0].range);
    try testing.expectEqual(Range.create(2, 8, 2, 18), result.diagnostics[1].range);
    for (result.diagnostics) |diagnostic| {
        switch (diagnostic.data) {
            .file => |data| try testing.expectEqualStrings("/workspace/no such.md", data.fs_path),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "Diagnostic Computer: Should not validate line number links" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[link](#L1)
        \\[link](doc1.md#L1)
        \\[link](#L1,2)
        \\[link](doc1.md#L1,2)
        \\[link](#1)
        \\[link](doc1.md#1)
        \\[link](#1,2)
        \\[link](doc1.md#1,2)
        \\[link](#L1-L5)
        \\[link](doc1.md#L1-L5)
        \\[link](#1-5)
        \\[link](doc1.md#1-5)
        \\[link](#L1,2-L5,3)
        \\[link](doc1.md#L1,2-L5,3)
        \\[link](#1,2-5,3)
        \\[link](doc1.md#1,2-5,3)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc1.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should generate diagnostics for unused link definitions" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[ref]
        \\text
        \\[ref]: http://example.com
        \\[bad-ref]: http://example.com
        \\text
        \\[bad-ref2]: http://example.com
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(3, 0, 3, 29),
        Range.create(5, 0, 5, 30),
    });
}

test "Diagnostic Computer: Unused link definition diagnostic should span title" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "[unused]: http://example.com \"title\"",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(0, 0, 0, 36),
    });
}

test "Diagnostic Computer: Should generate diagnostics for duplicate link definitions" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[def]: http://example.com
        \\[other]: http://example.com
        \\[def]: http://example.com/other
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, defaultOptionsIgnoringUnusedDefinitions(), &.{
        Range.create(0, 1, 0, 4),
        Range.create(2, 1, 2, 4),
    });
}

test "Diagnostic Computer: Should not mark image reference as unused (#131)" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\text
        \\
        \\![][cat]
        \\
        \\[cat]: https://example.com/cat.png
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should detect reference link shorthand with nested brackets" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[[test]]
        \\
        \\[test]: http://example.com
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should detect reference links shorthand with escaped brackets" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\[abc][\[test\]]
        \\[\[test\]][]
        \\[\[test\]]
        \\
        \\[\[test\]]: http://example.com
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should handle file names with '%' in the name" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    // The fixture path contains a literal `%20`. The canonical URI form
    // percent-encodes the `%` as `%25`; internal links are resolved from their
    // raw text, so `/a%20b.md` targets the file named `a b.md` and fails.
    const source =
        \\[i](/a%20b.md)
        \\[i](a%20b.md)
        \\[i](./a%20b.md)
        \\[i](/a%2520b.md)
        \\[i](a%2520b.md)
        \\[i](./a%2520b.md)
        \\[i](<a b.md>)
    ;
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = source },
        .{ .uri = "file:///workspace/a%2520b.md", .text = "" },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(0, 4, 0, 13),
        Range.create(1, 4, 1, 12),
        Range.create(2, 4, 2, 14),
        Range.create(6, 5, 6, 11),
    });
}

test "Diagnostic Computer: Should not detect errors in inline code (#153)" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "- `[!xyz].js` `ab.js` `[^xyz].js` `[!x-z].js`。",
    }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: Should support angle bracket links with spaces in fragment" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const doc1 =
        \\[i](<doc space2.md>)
        \\[i](<doc space2.md#fr agment>)
        \\[i](<#fr agment>)
        \\
        \\# FR agment
        \\
    ;
    const doc2 =
        \\# FR agment
    ;
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc space1.md", .text = doc1 },
        .{ .uri = "file:///workspace/doc space2.md", .text = doc2 },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

// ─── Diagnostic Manager suite cases that exercise the computer ─────────────

test "Diagnostic Manager: Should support links both with and without .md file extension (with dot in file name, #153094)" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\# My header
        \\[good](#my-header)
        \\[good](/doc.test.md#my-header)
        \\[good](doc.test.md#my-header)
        \\[good](/doc.test#my-header)
        \\[good](doc.test#my-header)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.test.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Manager: Should resolve '/' relative to longest workspace root in multiroot workspace" {
    const allocator = testing.allocator;
    const roots = [_]URI{
        workspace_root,
        .{ .scheme = "file", .path = "/workspace/sub" },
    };
    const files = [_][]const u8{"file:///workspace/sub/img.png"};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc.md", .text = "![img](/sub/img.png)" },
        .{ .uri = "file:///workspace/sub/doc.md", .text = "![img](/img.png)" },
    };

    {
        var case = try Case.init(allocator, &documents, &files, &roots, 0);
        defer case.deinit();
        try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
    }
    {
        var case = try Case.init(allocator, &documents, &files, &roots, 1);
        defer case.deinit();
        try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
    }
}

// ─── Diagnostic Computer — HTML id anchors ─────────────────────────────────

test "Diagnostic Computer — HTML id anchors: Should not generate diagnostic for link to HTML id in own file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\<div id="my-target"></div>
        \\
        \\[link](#my-target)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer — HTML id anchors: Should still generate diagnostic for link to non-existent fragment even with HTML ids present" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\<div id="my-target"></div>
        \\
        \\[good](#my-target)
        \\[bad](#no-such-target)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(3, 6, 3, 21),
    });
}

test "Diagnostic Computer — HTML id anchors: Should not generate diagnostic for link to HTML id in code block" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\~~~
        \\<div id="my-target"></div>
        \\~~~
        \\[bad](#my-target)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{
        Range.create(3, 6, 3, 16),
    });
}

test "Diagnostic Computer — HTML id anchors: Should not generate diagnostic for link to HTML id in other file" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const doc1 =
        \\[good](doc2.md#my-target)
        \\[bad](doc2.md#no-such-target)
    ;
    const doc2 = "<span id=\"my-target\">content</span>";
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = doc1 },
        .{ .uri = "file:///workspace/doc2.md", .text = doc2 },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    var options = diagnostics.default_diagnostics_options;
    options.validate_markdown_file_link_fragments = .warning;
    try expectDiagnostics(&case, options, &.{
        Range.create(1, 13, 1, 28),
    });
}

test "Diagnostic Computer — HTML id anchors: Should not generate diagnostic for link to header that also has an HTML id" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\# My Header
        \\
        \\<div id="my-header"></div>
        \\
        \\[good](#my-header)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer — HTML id anchors: Should not generate diagnostic for link to HTML id with single quotes" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const source =
        \\<div id='my-target'></div>
        \\
        \\[link](#my-target)
    ;
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = source }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

test "Diagnostic Computer: fragment matching is case insensitive" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const doc1 =
        \\# My Header
        \\
        \\<div id="My-Target"></div>
        \\
        \\[header](#MY-HEADER)
        \\[html](#MY-TARGET)
        \\[file](doc.md#MY-HEADER)
        \\[file-html](doc.md#My-Target)
        \\[other](doc2.md#OTHER-HEADER)
    ;
    const doc2 =
        \\# Other Header
    ;
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc.md", .text = doc1 },
        .{ .uri = "file:///workspace/doc2.md", .text = doc2 },
    };
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    try expectDiagnostics(&case, diagnostics.default_diagnostics_options, &.{});
}

// ─── Native coverage of severity, codes and messages ───────────────────────

test "Diagnostic Computer: severity mapping follows the configured level" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{.{ .uri = "file:///workspace/doc.md", .text = "[bad](/no-such.md)" }};
    var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
    defer case.deinit();

    const levels = [_]struct { level: ?DiagnosticLevel, expected: ?DiagnosticSeverity }{
        .{ .level = .@"error", .expected = .@"error" },
        .{ .level = .warning, .expected = .warning },
        .{ .level = .hint, .expected = .hint },
        .{ .level = .ignore, .expected = null },
        .{ .level = null, .expected = null },
    };

    for (levels) |entry| {
        var options = diagnostics.default_diagnostics_options;
        options.validate_file_links = entry.level;
        var result = try case.compute(options);
        defer result.deinit();

        if (entry.expected) |expected| {
            try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
            try testing.expectEqual(expected, result.diagnostics[0].severity);
        } else {
            try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
        }
    }
}

test "Diagnostic Computer: diagnostic codes and messages match upstream" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "[file](/no-such.md)\n[ref][missing]\n[own](#missing)\n[other](doc2.md#missing)" },
        .{ .uri = "file:///workspace/doc2.md", .text = "" },
        .{ .uri = "file:///workspace/doc3.md", .text = "[dup]: http://a.example\n[dup]: http://b.example" },
        .{ .uri = "file:///workspace/doc4.md", .text = "[unused]: http://example.com" },
    };

    {
        var case = try Case.init(allocator, &documents, &.{}, &roots, 0);
        defer case.deinit();
        var result = try case.compute(diagnostics.default_diagnostics_options);
        defer result.deinit();

        try testing.expectEqual(@as(usize, 4), result.diagnostics.len);

        try testing.expectEqual(DiagnosticCode.link_no_such_file, result.diagnostics[0].code);
        try testing.expectEqualStrings("link.no-such-file", result.diagnostics[0].codeString());
        try testing.expectEqualStrings("File does not exist at path: /workspace/no-such.md", result.diagnostics[0].message);
        try testing.expectEqual(DiagnosticSeverity.warning, result.diagnostics[0].severity);
        switch (result.diagnostics[0].data) {
            .file => |data| try testing.expectEqualStrings("/workspace/no-such.md", data.fs_path),
            else => return error.TestUnexpectedResult,
        }

        try testing.expectEqual(DiagnosticCode.link_no_such_header_in_file, result.diagnostics[1].code);
        try testing.expectEqualStrings("Header does not exist in file: missing", result.diagnostics[1].message);

        try testing.expectEqual(DiagnosticCode.link_no_such_header_in_own_file, result.diagnostics[2].code);
        try testing.expectEqualStrings("No header found: 'missing'", result.diagnostics[2].message);

        try testing.expectEqual(DiagnosticCode.link_no_such_references, result.diagnostics[3].code);
        try testing.expectEqualStrings("No link definition found: 'missing'", result.diagnostics[3].message);
    }

    {
        var case = try Case.init(allocator, &documents, &.{}, &roots, 2);
        defer case.deinit();
        var result = try case.compute(defaultOptionsIgnoringUnusedDefinitions());
        defer result.deinit();

        try testing.expectEqual(@as(usize, 2), result.diagnostics.len);
        try testing.expectEqual(DiagnosticCode.link_duplicate_definition, result.diagnostics[0].code);
        try testing.expectEqualStrings("Link definition for 'dup' already exists", result.diagnostics[0].message);
        try testing.expectEqual(@as(usize, 1), result.diagnostics[0].related_information.len);
        try testing.expectEqualStrings("Link is also defined here", result.diagnostics[0].related_information[0].message);
        try testing.expectEqualStrings("file:///workspace/doc3.md", result.diagnostics[0].related_information[0].uri);

        try testing.expectEqual(DiagnosticCode.link_duplicate_definition, result.diagnostics[1].code);
        try testing.expectEqualStrings("Link definition for 'dup' already exists", result.diagnostics[1].message);
    }

    {
        var case = try Case.init(allocator, &documents, &.{}, &roots, 3);
        defer case.deinit();
        var result = try case.compute(diagnostics.default_diagnostics_options);
        defer result.deinit();

        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(DiagnosticCode.link_unused_definition, result.diagnostics[0].code);
        try testing.expectEqualStrings("Link definition is unused", result.diagnostics[0].message);
        try testing.expect(result.diagnostics[0].tags.unnecessary);
    }
}

// ─── Diagnostic Manager ────────────────────────────────────────────────────
//
// Upstream `Diagnostic Manager` cases. The manager's `IWorkspaceWithWatching`
// events are injected through `handleFileChanged`, standing in for
// `InMemoryWorkspace.watchFile`/`triggerFileDelete`.

test "Diagnostic Manager: Should not re-stat files on simple edits" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc1.md",
        .text = "![i](/nosuch.png)\n[ref]",
    }};
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, &.{}, &roots, 0);
    defer fixture.deinit();

    const options = diagnostics.default_diagnostics_options;

    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 2), result.diagnostics.len);
        try testing.expectEqual(Range.create(0, 5, 0, 16), result.diagnostics[0].range);
        try testing.expectEqual(Range.create(1, 1, 1, 4), result.diagnostics[1].range);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);

    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 2), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);

    // Edit the document: the reference link is now defined.
    const edited = "![i](/nosuch.png)\n[ref]\n[ref]: http://example.com";
    documents[0].text = edited;
    try fixture.setText(edited);

    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(Range.create(0, 5, 0, 16), result.diagnostics[0].range);
    }
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    }
    // The file hasn't changed so we should not have re-stated it.
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);
}

test "Diagnostic Manager: simple edit does not increment underlying stat calls" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "![i](/image.png)",
    }};
    const files = [_][]const u8{"file:///workspace/image.png"};
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, &files, &roots, 0);
    defer fixture.deinit();

    const options = diagnostics.default_diagnostics_options;
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);

    // A text edit that keeps the same links must reuse the known existence
    // state instead of hitting the workspace again.
    const edited = "![i](/image.png)\n\nsome more text";
    documents[0].text = edited;
    try fixture.setText(edited);
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);
}

test "Diagnostic Manager: File delete should revalidate diagnostics" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "![i](/other.png)",
    }};
    const files = [_][]const u8{"file:///workspace/other.png"};
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, &files, &roots, 0);
    defer fixture.deinit();

    var recorder = LinkedFileEventRecorder{};
    fixture.manager.on_linked_to_file_changed = .{
        .context = &recorder,
        .fire = LinkedFileEventRecorder.onLinkedFileChanged,
    };

    const options = diagnostics.default_diagnostics_options;
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }

    // Trigger watcher change: the server's watcher bridge supplies the same
    // delete event the upstream `watchFile` watcher would fire.
    fixture.workspace.files = &.{};
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const other_uri = try uri_mod.parse(arena_state.allocator(), "file:///workspace/other.png");
    try fixture.manager.handleFileChanged(other_uri, false);

    try testing.expectEqual(@as(usize, 1), recorder.fired);
    try testing.expectEqualStrings("/workspace/other.png", recorder.changed_path);
    try testing.expectEqual(@as(usize, 1), recorder.linking_count);

    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(Range.create(0, 5, 0, 15), result.diagnostics[0].range);
    }
    // The cached missing state answers the new link stat without touching the
    // underlying workspace.
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);
}

test "Diagnostic Manager: File create should clear diagnostics without re-stat" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "![i](/other.png)",
    }};
    const files = [_][]const u8{"file:///workspace/other.png"};
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, files[0..0], &roots, 0);
    defer fixture.deinit();

    var recorder = LinkedFileEventRecorder{};
    fixture.manager.on_linked_to_file_changed = .{
        .context = &recorder,
        .fire = LinkedFileEventRecorder.onLinkedFileChanged,
    };

    const options = diagnostics.default_diagnostics_options;
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try testing.expectEqual(Range.create(0, 5, 0, 15), result.diagnostics[0].range);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);

    // The file appears on disk: the watcher's create event flips the cached
    // existence state, so the next request needs no stat.
    fixture.workspace.files = files[0..1];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const other_uri = try uri_mod.parse(arena_state.allocator(), "file:///workspace/other.png");
    try fixture.manager.handleFileChanged(other_uri, true);

    try testing.expectEqual(@as(usize, 1), recorder.fired);
    try testing.expectEqualStrings("/workspace/other.png", recorder.changed_path);
    try testing.expectEqual(@as(usize, 1), recorder.linking_count);

    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 1), fixture.workspace.stat_call_count);
}

test "Diagnostic Manager: Should treat fragment links to self as marking file as existing" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/doc1.md", .text = "# header\n[link](#header)" },
        .{ .uri = "file:///workspace/doc2.md", .text = "[text](./doc1.md#header)" },
    };
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, &.{}, &roots, 0);
    defer fixture.deinit();
    // Only the first document exists for the first request.
    fixture.workspace.documents = documents[0..1];

    const options = diagnostics.default_diagnostics_options;
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 0), fixture.workspace.stat_call_count);

    // Now open a second document that links to the first. The first document's
    // self-fragment link marked it as existing, so no stat is needed.
    fixture.workspace.documents = documents[0..2];
    var doc2 = try TextDocument.init(allocator, documents[1].uri, "markdown", 1, documents[1].text);
    defer doc2.deinit();
    var parsed2 = try parser_adapter.parse(allocator, &doc2);
    defer parsed2.deinit();
    var result = try fixture.manager.computeDiagnostics(
        allocator,
        &doc2,
        parsed2.tokens,
        &parsed2.no_link_ranges,
        options,
    );
    defer result.deinit();

    try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try testing.expectEqual(@as(usize, 0), fixture.workspace.stat_call_count);
}

test "Diagnostic Manager: disposeDocumentResources removes linked-file state" {
    const allocator = testing.allocator;
    const roots = [_]URI{workspace_root};
    var documents = [_]KnownDocument{.{
        .uri = "file:///workspace/doc.md",
        .text = "![i](/other.png)",
    }};
    const files = [_][]const u8{"file:///workspace/other.png"};
    var fixture: ManagerFixture = undefined;
    try fixture.init(allocator, &documents, &files, &roots, 0);
    defer fixture.deinit();

    var recorder = LinkedFileEventRecorder{};
    fixture.manager.on_linked_to_file_changed = .{
        .context = &recorder,
        .fire = LinkedFileEventRecorder.onLinkedFileChanged,
    };

    const options = diagnostics.default_diagnostics_options;
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const doc_uri = try uri_mod.parse(arena_state.allocator(), "file:///workspace/doc.md");
    try fixture.manager.disposeDocumentResources(doc_uri);

    // The document no longer references the file, so a delete event has
    // nobody to notify.
    const other_uri = try uri_mod.parse(arena_state.allocator(), "file:///workspace/other.png");
    try fixture.manager.handleFileChanged(other_uri, false);
    try testing.expectEqual(@as(usize, 0), recorder.fired);

    // The next request has to stat the file again because the entry was
    // disposed with the document.
    {
        var result = try fixture.compute(options);
        defer result.deinit();
        try testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
    try testing.expectEqual(@as(usize, 2), fixture.workspace.stat_call_count);
}
