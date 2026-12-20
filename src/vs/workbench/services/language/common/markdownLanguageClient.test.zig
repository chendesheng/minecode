// Integration tests for `markdownLanguageClient.zig`: a separate server OS
// thread, lazy document synchronization, typed symbol/folding requests,
// version rejection, cancellation and clean shutdown with zero leaks.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Client = @import("markdownLanguageClient.zig").Client;
const DocumentSymbol = @import("markdown_language_server").documentSymbol.DocumentSymbol;
const FoldingRange = @import("markdown_language_server").foldingRange.FoldingRange;

const SymbolSummary = struct {
    called: usize = 0,
    nil: usize = 0,
    count: usize = 0,
    child_count: usize = 0,
    first_name: [64]u8 = undefined,
    first_name_len: usize = 0,

    fn ready(context: *anyopaque, symbols: ?[]const DocumentSymbol) void {
        const self: *SymbolSummary = @ptrCast(@alignCast(context));
        self.called += 1;
        const list = symbols orelse {
            self.nil += 1;
            return;
        };
        self.count = list.len;
        if (list.len == 0) return;
        self.child_count = list[0].children.len;
        self.first_name_len = @min(list[0].name.len, self.first_name.len);
        @memcpy(self.first_name[0..self.first_name_len], list[0].name[0..self.first_name_len]);
    }

    fn firstName(self: *const SymbolSummary) []const u8 {
        return self.first_name[0..self.first_name_len];
    }
};

const FoldSummary = struct {
    called: usize = 0,
    nil: usize = 0,
    count: usize = 0,
    first_start: usize = 0,
    first_end: usize = 0,

    fn ready(context: *anyopaque, ranges: ?[]const FoldingRange) void {
        const self: *FoldSummary = @ptrCast(@alignCast(context));
        self.called += 1;
        const list = ranges orelse {
            self.nil += 1;
            return;
        };
        self.count = list.len;
        if (list.len == 0) return;
        self.first_start = list[0].start_line;
        self.first_end = list[0].end_line;
    }
};

test "markdown client: runs on a separate server thread and serves symbols/folding" {
    const allocator = testing.allocator;
    const client = try Client.start(allocator, testing.io);
    defer client.deinit();
    try testing.expect(client.serverThreadId() != @as(u64, @intCast(std.Thread.getCurrentId())));

    try client.didOpen("file:///test.md", "markdown", "# One\n\n## Two\ntext\n");

    var symbols = SymbolSummary{};
    _ = try client.requestDocumentSymbols("file:///test.md", 1, false, .{
        .context = &symbols,
        .complete = SymbolSummary.ready,
    });
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), symbols.called);
    try testing.expectEqual(@as(usize, 1), symbols.count);
    try testing.expectEqualStrings("# One", symbols.firstName());
    try testing.expectEqual(@as(usize, 1), symbols.child_count);

    var folds = FoldSummary{};
    _ = try client.requestFoldingRanges("file:///test.md", 1, .{
        .context = &folds,
        .complete = FoldSummary.ready,
    });
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), folds.called);
    try testing.expectEqual(@as(usize, 2), folds.count);
}

test "markdown client: incremental edits, stale versions and cancellation" {
    const allocator = testing.allocator;
    const client = try Client.start(allocator, testing.io);
    defer client.deinit();

    try client.didOpenVersion("file:///test.md", "markdown", 1, "# One\ntext\n");
    try client.didChangeContent("file:///test.md", 2, &.{.{
        .range_offset = 0,
        .range_length = 5,
        .text = "## Two",
    }});

    var symbols = SymbolSummary{};
    _ = try client.requestDocumentSymbols("file:///test.md", 2, false, .{
        .context = &symbols,
        .complete = SymbolSummary.ready,
    });
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), symbols.count);
    try testing.expectEqualStrings("## Two", symbols.firstName());

    // A version that is no longer current is rejected, not answered with
    // structure for the old text.
    _ = try client.requestDocumentSymbols("file:///test.md", 1, false, .{
        .context = &symbols,
        .complete = SymbolSummary.ready,
    });
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), symbols.nil);

    // Canceled requests are removed from the handler table; the late reply is
    // discarded during dispatch.
    var folds = FoldSummary{};
    const id = try client.requestFoldingRanges("file:///test.md", 2, .{
        .context = &folds,
        .complete = FoldSummary.ready,
    });
    client.cancel(id);
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 0), folds.called);
}

test "markdown client: unknown document returns a null result" {
    const allocator = testing.allocator;
    const client = try Client.start(allocator, testing.io);
    defer client.deinit();

    var symbols = SymbolSummary{};
    _ = try client.requestDocumentSymbols("file:///missing.md", 1, false, .{
        .context = &symbols,
        .complete = SymbolSummary.ready,
    });
    _ = client.dispatchResponses(true);
    try testing.expectEqual(@as(usize, 1), symbols.called);
    try testing.expectEqual(@as(usize, 1), symbols.nil);
    try testing.expectEqual(@as(usize, 0), symbols.count);
}

const DiagnosticsSummary = struct {
    called: usize = 0,
    missing: usize = 0,
    count: usize = 0,
    first_code: ?@import("markdown_language_server").diagnostics.DiagnosticCode = null,

    fn ready(context: *anyopaque, result: anyerror!?@import("markdown_language_server").diagnostics.DiagnosticsResult) void {
        const self: *DiagnosticsSummary = @ptrCast(@alignCast(context));
        self.called += 1;
        const value = result catch {
            self.missing += 1;
            return;
        };
        const present = value orelse {
            self.missing += 1;
            return;
        };
        var owned = present;
        defer owned.deinit();
        self.count = owned.diagnostics.len;
        if (self.count > 0) self.first_code = owned.diagnostics[0].code;
    }
};

const RevalidationSummary = struct {
    called: usize = 0,
    last_count: usize = 0,

    fn complete(context: *anyopaque, documents: []const @import("markdownLanguageClient.zig").RevalidatedDocument) void {
        const self: *RevalidationSummary = @ptrCast(@alignCast(context));
        self.called += 1;
        self.last_count = documents.len;
    }
};

test "markdown client: watcher file change invalidates caches and notifies dependents" {
    const allocator = testing.allocator;
    const diagnostics_mod = @import("markdown_language_server").diagnostics;
    const std_uri = @import("../../../../base/common/stdUri.zig");
    const client_mod = @import("markdownLanguageClient.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &path_buffer);
    const root_uri = try std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = path_buffer[0..root_len] } });
    defer allocator.free(root_uri);

    const writeFile = struct {
        fn write(dir: std.Io.Dir, name: []const u8, text: []const u8) !void {
            var file = try dir.createFile(testing.io, name, .{ .truncate = true });
            defer file.close(testing.io);
            try file.writeStreamingAll(testing.io, text);
        }
    }.write;

    const fileUri = struct {
        fn make(base: []const u8, allocator_in: Allocator, name: []const u8) ![]u8 {
            const path = try std.fs.path.join(allocator_in, &.{ base, name });
            defer allocator_in.free(path);
            return std_uri.encodedResource(allocator_in, .{ .scheme = "file", .path = .{ .raw = path } });
        }
    }.make;

    try writeFile(tmp.dir, "a.md", "[link](./b.md#beta)\n");
    try writeFile(tmp.dir, "b.md", "# Beta\n");
    try writeFile(tmp.dir, "unrelated.md", "# Unrelated\n");

    const a_uri = try fileUri(path_buffer[0..root_len], allocator, "a.md");
    defer allocator.free(a_uri);
    const b_uri = try fileUri(path_buffer[0..root_len], allocator, "b.md");
    defer allocator.free(b_uri);
    const unrelated_uri = try fileUri(path_buffer[0..root_len], allocator, "unrelated.md");
    defer allocator.free(unrelated_uri);

    const client = try client_mod.Client.start(allocator, testing.io);
    defer client.deinit();
    try client.setWorkspaceFolder(root_uri);
    try client.didOpenVersion(a_uri, "markdown", 1, "[link](./b.md#beta)\n");

    var diagnostics = DiagnosticsSummary{};
    _ = try client.requestDiagnostics(a_uri, 1, diagnostics_mod.default_diagnostics_options, .{
        .context = &diagnostics,
        .complete = DiagnosticsSummary.ready,
    });
    while (diagnostics.called == 0) try testing.expect(client.dispatchResponses(true));
    try testing.expectEqual(@as(usize, 0), diagnostics.count);

    var revalidation = RevalidationSummary{};
    client.setRevalidationCallback(.{ .context = &revalidation, .complete = RevalidationSummary.complete });

    // A watched change to the linked heading invalidates the target TOC and
    // notifies the open dependent document.
    try writeFile(tmp.dir, "b.md", "# Gamma\n");
    try client.notifyFileChange(b_uri, .changed);
    _ = try client.requestDiagnostics(a_uri, 1, diagnostics_mod.default_diagnostics_options, .{
        .context = &diagnostics,
        .complete = DiagnosticsSummary.ready,
    });
    while (diagnostics.called < 2) try testing.expect(client.dispatchResponses(true));
    try testing.expectEqual(@as(usize, 1), revalidation.last_count);
    try testing.expectEqual(@as(usize, 1), diagnostics.count);
    try testing.expectEqual(diagnostics_mod.DiagnosticCode.link_no_such_header_in_file, diagnostics.first_code.?);

    // An unrelated watched change does not schedule validation.
    const revalidations_before = revalidation.called;
    try writeFile(tmp.dir, "unrelated.md", "# Unrelated changed\n");
    try client.notifyFileChange(unrelated_uri, .changed);
    _ = try client.requestDiagnostics(a_uri, 1, diagnostics_mod.default_diagnostics_options, .{
        .context = &diagnostics,
        .complete = DiagnosticsSummary.ready,
    });
    while (diagnostics.called < 3) try testing.expect(client.dispatchResponses(true));
    try testing.expectEqual(revalidations_before, revalidation.called);
}

const FileReferencesSummary = struct {
    called: usize = 0,
    missing: usize = 0,
    count: usize = 0,
    first_uri: [256]u8 = undefined,
    first_uri_len: usize = 0,

    fn ready(context: *anyopaque, result: anyerror!?[]@import("markdownLanguageClient.zig").ReferenceLocation) void {
        const self: *FileReferencesSummary = @ptrCast(@alignCast(context));
        self.called += 1;
        const maybe = result catch {
            self.missing += 1;
            return;
        };
        const locations = maybe orelse {
            self.missing += 1;
            return;
        };
        defer {
            for (locations) |*location| location.deinit(testing.allocator);
            testing.allocator.free(locations);
        }
        self.count = locations.len;
        if (locations.len == 0) return;
        self.first_uri_len = @min(locations[0].uri.len, self.first_uri.len);
        @memcpy(self.first_uri[0..self.first_uri_len], locations[0].uri[0..self.first_uri_len]);
    }

    fn firstName(self: *const FileReferencesSummary) []const u8 {
        return self.first_uri[0..self.first_uri_len];
    }
};

test "markdown client: file references are delivered asynchronously and owned by the callback" {
    const allocator = testing.allocator;
    const client_mod = @import("markdownLanguageClient.zig");
    const std_uri = @import("../../../../base/common/stdUri.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &path_buffer);
    const root_uri = try std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = path_buffer[0..root_len] } });
    defer allocator.free(root_uri);

    const writeFile = struct {
        fn write(dir: std.Io.Dir, name: []const u8, text: []const u8) !void {
            var file = try dir.createFile(testing.io, name, .{ .truncate = true });
            defer file.close(testing.io);
            try file.writeStreamingAll(testing.io, text);
        }
    }.write;
    const fileUri = struct {
        fn make(base: []const u8, allocator_in: Allocator, name: []const u8) ![]u8 {
            const path = try std.fs.path.join(allocator_in, &.{ base, name });
            defer allocator_in.free(path);
            return std_uri.encodedResource(allocator_in, .{ .scheme = "file", .path = .{ .raw = path } });
        }
    }.make;

    try writeFile(tmp.dir, "a.md", "[link](./target.md)\n");
    try writeFile(tmp.dir, "target.md", "# Target\n");
    const a_uri = try fileUri(path_buffer[0..root_len], allocator, "a.md");
    defer allocator.free(a_uri);
    const target_uri = try fileUri(path_buffer[0..root_len], allocator, "target.md");
    defer allocator.free(target_uri);

    const client = try client_mod.Client.start(allocator, testing.io);
    defer client.deinit();
    try client.setWorkspaceFolder(root_uri);

    var summary = FileReferencesSummary{};
    _ = try client.requestFileReferences(target_uri, .{
        .context = &summary,
        .complete = FileReferencesSummary.ready,
    });
    while (summary.called == 0) try testing.expect(client.dispatchResponses(true));
    try testing.expectEqual(@as(usize, 1), summary.called);
    try testing.expectEqual(@as(usize, 0), summary.missing);
    try testing.expectEqual(@as(usize, 1), summary.count);
    try testing.expectEqualStrings(a_uri, summary.firstName());

    // A canceled request removes the window handler; the late response is
    // discarded during dispatch and the callback never runs.
    const id = try client.requestFileReferences(target_uri, .{
        .context = &summary,
        .complete = FileReferencesSummary.ready,
    });
    client.cancel(id);
    _ = client.dispatchResponses(false);
    try testing.expectEqual(@as(usize, 1), summary.called);
}

test "markdownLanguageClient: beginShutdown discards queued requests without leaks" {
    const allocator = testing.allocator;
    const client = try Client.start(allocator, testing.io);
    defer client.deinit();

    try client.didOpen("file:///cancel.md", "markdown", "# Heading\n\n[link](#heading)\n");
    const Noop = struct {
        fn onDiag(_: *anyopaque, _: anyerror!?@import("markdownLanguageClient.zig").DiagnosticsResult) void {}
    };
    var dummy: u8 = 0;
    for (0..32) |i| {
        try client.didChange("file:///cancel.md", @intCast(i + 2), "# Heading\n\n[link](#heading)\n");
        _ = try client.requestDiagnostics("file:///cancel.md", @intCast(i + 2), .{
            .validate_references = .warning,
            .validate_fragment_links = .warning,
            .validate_file_links = .warning,
        }, .{ .context = &dummy, .complete = Noop.onDiag });
    }
    client.beginShutdown();
    client.beginShutdown();
}
