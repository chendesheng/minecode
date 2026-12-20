// Port of the local ripgrep text-search cases in
// `src/vs/workbench/services/search/test/node/textSearch.integrationTest.ts`
// that the terminal Search view supports.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const search = @import("../../common/search.zig");
const workspace_context = @import("../../../workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const service_mod = @import("../../common/searchService.zig");
const SearchService = service_mod.SearchService;

const ContextCopy = struct {
    line_number: usize,
    text: []u8,
};

const FileCopy = struct {
    allocator: Allocator,
    path: []u8,
    match_count: usize,
    first_ranges: usize = 0,
    first_source: ?search.SearchRange = null,
    contexts: []ContextCopy,

    fn deinit(self: *FileCopy) void {
        self.allocator.free(self.path);
        for (self.contexts) |context| self.allocator.free(context.text);
        self.allocator.free(self.contexts);
    }
};

const QueryResult = struct {
    allocator: Allocator,
    files: []FileCopy,
    match_count: usize,
    limit_hit: bool,
    messages: []search.SearchMessage,

    fn deinit(self: *QueryResult) void {
        for (self.files) |*file| file.deinit();
        self.allocator.free(self.files);
        for (self.messages) |message| self.allocator.free(message.text);
        self.allocator.free(self.messages);
    }
};

fn writeFile(tmp: *std.testing.TmpDir, io: Io, path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |directory| try tmp.dir.createDirPath(io, directory);
    var file = try tmp.dir.createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

fn runQuery(
    allocator: Allocator,
    service: *SearchService,
    query: *const search.TextQuery,
) !QueryResult {
    var job = try service.startTextSearch(query);
    defer job.deinit(job.context);

    var files: std.ArrayList(FileCopy) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit();
        files.deinit(allocator);
    }
    var messages: std.ArrayList(search.SearchMessage) = .empty;
    errdefer {
        for (messages.items) |message| allocator.free(message.text);
        messages.deinit(allocator);
    }
    var total: usize = 0;
    var limit_hit = false;
    while (true) {
        const step = try job.step(job.context, allocator, 64);
        defer allocator.free(step.results);
        for (step.messages) |message| {
            try messages.append(allocator, .{ .text = message.text, .kind = message.kind });
        }
        if (step.messages.len > 0) allocator.free(step.messages);
        limit_hit = step.limit_hit;
        for (step.results) |*file| {
            defer file.deinit();
            var contexts: std.ArrayList(ContextCopy) = .empty;
            errdefer {
                for (contexts.items) |context| allocator.free(context.text);
                contexts.deinit(allocator);
            }
            for (file.contexts) |context| {
                try contexts.append(allocator, .{
                    .line_number = context.line_number,
                    .text = try allocator.dupe(u8, context.text),
                });
            }
            var match_count: usize = 0;
            for (file.results) |match| match_count += match.range_locations.len;
            const first_ranges = if (file.results.len > 0) file.results[0].range_locations.len else 0;
            const first_source = if (file.results.len > 0 and file.results[0].range_locations.len > 0)
                file.results[0].range_locations[0].source
            else
                null;
            total += match_count;
            try files.append(allocator, .{
                .allocator = allocator,
                .path = try allocator.dupe(u8, file.resource),
                .match_count = match_count,
                .first_ranges = first_ranges,
                .first_source = first_source,
                .contexts = try contexts.toOwnedSlice(allocator),
            });
            contexts.deinit(allocator);
        }
        if (step.done) break;
    }
    return .{
        .allocator = allocator,
        .files = try files.toOwnedSlice(allocator),
        .match_count = total,
        .limit_hit = limit_hit,
        .messages = try messages.toOwnedSlice(allocator),
    };
}

fn makeQuery(
    allocator: Allocator,
    pattern: []const u8,
    roots: []const []const u8,
    options: search.TextQueryOptions,
) !search.TextQuery {
    var query = try search.TextQuery.initWithOptions(allocator, pattern, roots, "", "", &.{}, options);
    // Ignore files in the harness checkout's parents are incidental; keep
    // fixture-local .gitignore/ignore behavior for the ignore-file tests.
    query.settings.use_parent_ignore_files = false;
    query.settings.use_global_ignore_files = false;
    return query;
}

test "TextSearch: plain, regex and word searches" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "a.txt", "alpha beta\nALPHA\n");
    try writeFile(&tmp, io, "sub/b.txt", "alpha\n");
    try writeFile(&tmp, io, "sub/c.md", "alpha\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "alpha", &.{root}, .{});
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), result.files.len);
    try std.testing.expectEqual(@as(usize, 4), result.match_count);

    q.is_regex = true;
    q.pattern[0] = 'a';
    var regex_result = try runQuery(allocator, &service, &q);
    defer regex_result.deinit();
    try std.testing.expect(regex_result.match_count >= 3);

    q.is_regex = false;
    q.is_word_match = true;
    var word_result = try runQuery(allocator, &service, &q);
    defer word_result.deinit();
    try std.testing.expectEqual(@as(usize, 4), word_result.match_count);
}

test "TextSearch: disk search skips files above the size limit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "small.txt", "needle");
    try writeFile(&tmp, io, "large.txt", "needle!!");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });
    var query = try makeQuery(allocator, "needle", &.{root}, .{ .max_file_size = 7 });
    defer query.deinit();
    var result = try runQuery(allocator, &service, &query);
    defer result.deinit();
    try std.testing.expectEqual(1, result.files.len);
    try std.testing.expectEqualStrings("small.txt", std.fs.path.basename(result.files[0].path));
}

test "TextSearch: multiline PCRE2 matches map CRLF and UTF-8 to editor ranges" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "data.txt", "head\r\né2026-12-07\r\nOK\r\ntail\r\n");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });
    var query = try makeQuery(allocator, "(?<=é)[0-9]{4}-[0-9]{2}-[0-9]{2}\\s+OK", &.{root}, .{});
    defer query.deinit();
    query.is_regex = true;
    var single = try runQuery(allocator, &service, &query);
    defer single.deinit();
    try std.testing.expectEqual(0, single.match_count);
    query.is_multiline = true;
    var multi = try runQuery(allocator, &service, &query);
    defer multi.deinit();
    try std.testing.expectEqual(1, multi.match_count);
    try std.testing.expectEqual(search.SearchRange.init(1, 2, 2, 2), multi.files[0].first_source.?);
}

test "TextSearch: includes, excludes and ignore files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, ".gitignore", "ignored.txt\n");
    try writeFile(&tmp, io, "kept.txt", "needle\n");
    try writeFile(&tmp, io, "ignored.txt", "needle\n");
    try writeFile(&tmp, io, "sub/kept.txt", "needle\n");
    try writeFile(&tmp, io, "sub/drop.md", "needle\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "needle", &.{root}, .{});
    defer q.deinit();
    var ignored = try runQuery(allocator, &service, &q);
    defer ignored.deinit();
    try std.testing.expectEqual(@as(usize, 3), ignored.files.len);

    try replaceOwned(allocator, &q.include_pattern, "**/sub/**");
    var included = try runQuery(allocator, &service, &q);
    defer included.deinit();
    try std.testing.expectEqual(@as(usize, 2), included.files.len);

    try replaceOwned(allocator, &q.include_pattern, "");
    try replaceOwned(allocator, &q.exclude_pattern, "**/sub/**");
    var excluded = try runQuery(allocator, &service, &q);
    defer excluded.deinit();
    try std.testing.expectEqual(@as(usize, 1), excluded.files.len);

    q.use_ignore_files = false;
    q.settings.use_ignore_files = false;
    try replaceOwned(allocator, &q.exclude_pattern, "");
    var unignored = try runQuery(allocator, &service, &q);
    defer unignored.deinit();
    try std.testing.expectEqual(@as(usize, 4), unignored.files.len);
}

test "TextSearch: surrounding contexts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "ctx.txt", "before\nneedle here\nafter\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "needle", &.{root}, .{ .surrounding_context = 1 });
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(@as(usize, 2), result.files[0].contexts.len);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].contexts[0].line_number);
    try std.testing.expectEqualStrings("before", result.files[0].contexts[0].text);
    try std.testing.expectEqual(@as(usize, 3), result.files[0].contexts[1].line_number);
    try std.testing.expectEqualStrings("after", result.files[0].contexts[1].text);
}

test "TextSearch: result limit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "a.txt", "alpha alpha\nalpha\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "alpha", &.{root}, .{});
    defer q.deinit();
    q.max_results = 1;
    var limited = try runQuery(allocator, &service, &q);
    defer limited.deinit();
    try std.testing.expectEqual(@as(usize, 1), limited.match_count);
    try std.testing.expect(limited.limit_hit);
}

test "TextSearch: open dirty buffers win over disk" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "open.txt", "disk-only\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "open.txt" });
    defer allocator.free(path);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();

    const State = struct {
        path: []const u8,
        fn read(ctx: *anyopaque, alloc: Allocator, requested: []const u8) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, self.path, requested)) return null;
            return try alloc.dupe(u8, "buffer-alpha\n");
        }
        fn open(ctx: *anyopaque, alloc: Allocator) anyerror![][]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const paths = try alloc.alloc([]u8, 1);
            paths[0] = try alloc.dupe(u8, self.path);
            return paths;
        }
        fn free(_: *anyopaque, alloc: Allocator, paths: [][]u8) void {
            for (paths) |value| alloc.free(value);
            alloc.free(paths);
        }
    };
    var state = State{ .path = path };
    var service = SearchService.init(allocator, io, context, .{
        .context = &state,
        .read = State.read,
        .open_files = State.open,
        .free_paths = State.free,
    });

    var q = try makeQuery(allocator, "alpha", &.{root}, .{});
    defer q.deinit();
    var buffer_result = try runQuery(allocator, &service, &q);
    defer buffer_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), buffer_result.match_count);

    var disk_query = try makeQuery(allocator, "disk-only", &.{root}, .{});
    defer disk_query.deinit();
    var disk_result = try runQuery(allocator, &service, &disk_query);
    defer disk_result.deinit();
    try std.testing.expectEqual(@as(usize, 0), disk_result.match_count);
}

fn replaceOwned(allocator: Allocator, field: *[]u8, value: []const u8) !void {
    const copy = try allocator.dupe(u8, value);
    allocator.free(field.*);
    field.* = copy;
}

test "TextSearch: exclude exceptions and sibling clauses" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, ".gitignore", "build/\n");
    try writeFile(&tmp, io, "build/keep.txt", "needle\n");
    try writeFile(&tmp, io, "build/drop.txt", "needle\n");
    try writeFile(&tmp, io, "node_modules/@types/index.d.ts", "needle\n");
    try writeFile(&tmp, io, "node_modules/other.txt", "needle\n");
    try writeFile(&tmp, io, "a.txt", "needle\n");
    try writeFile(&tmp, io, "site.css", "needle\n");
    try writeFile(&tmp, io, "site.less", "needle\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    const entries = [_]@import("../../../../../base/common/glob.zig").ExcludeEntry{
        .{ .pattern = "node_modules" },
        .{ .pattern = "!node_modules/@types" },
        .{ .pattern = "!build/keep.txt" },
        .{ .pattern = "!a.txt" },
    };
    var q = try search.TextQuery.initWithOptions(allocator, "needle", &.{root}, "", "", &.{}, .{
        .exclude_entries = &entries,
    });
    defer q.deinit();
    var exceptions = try runQuery(allocator, &service, &q);
    defer exceptions.deinit();
    try std.testing.expectEqual(@as(usize, 5), exceptions.files.len);
    var saw_keep = false;
    var saw_types = false;
    for (exceptions.files) |file| {
        if (std.mem.endsWith(u8, file.path, "build/keep.txt")) saw_keep = true;
        if (std.mem.endsWith(u8, file.path, "node_modules/@types/index.d.ts")) saw_types = true;
        try std.testing.expect(!std.mem.endsWith(u8, file.path, "build/drop.txt"));
        try std.testing.expect(!std.mem.endsWith(u8, file.path, "node_modules/other.txt"));
    }
    try std.testing.expect(saw_keep and saw_types);

    var sibling_tmp = std.testing.tmpDir(.{});
    defer sibling_tmp.cleanup();
    try writeFile(&sibling_tmp, io, "site.css", "needle\n");
    try writeFile(&sibling_tmp, io, "site.less", "needle\n");
    var sibling_root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sibling_root_len = try sibling_tmp.dir.realPath(io, &sibling_root_buffer);
    const sibling_root = sibling_root_buffer[0..sibling_root_len];
    const sibling_context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{sibling_root});
    defer sibling_context.deinit();
    var sibling_service = SearchService.init(allocator, io, sibling_context, .{ .context = undefined, .read = null });
    const sibling_entries = [_]@import("../../../../../base/common/glob.zig").ExcludeEntry{
        .{ .pattern = "*.css", .when = "$(basename).less" },
    };
    var sibling_query = try search.TextQuery.initWithOptions(allocator, "needle", &.{sibling_root}, "**/site*", "", &.{}, .{
        .exclude_entries = &sibling_entries,
    });
    defer sibling_query.deinit();
    var sibling_result = try runQuery(allocator, &sibling_service, &sibling_query);
    defer sibling_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), sibling_result.files.len);
    try std.testing.expect(std.mem.endsWith(u8, sibling_result.files[0].path, "site.less"));
}

test "TextSearch: nested workspace roots are not searched twice" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "a.txt", "needle\n");
    try writeFile(&tmp, io, "nested/b.txt", "needle\n");

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const nested = try std.fs.path.join(allocator, &.{ root, "nested" });
    defer allocator.free(nested);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{ root, nested });
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "needle", &.{ root, nested }, .{});
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
}

fn fixturesRoot(allocator: Allocator) !?[]u8 {
    const resolved = Io.Dir.cwd().realPathFileAlloc(std.testing.io, "vscode/src/vs/workbench/services/search/test/node/fixtures", allocator) catch return null;
    defer allocator.free(resolved);
    return try allocator.dupe(u8, resolved);
}

test "TextSearch: upstream fixtures, UTF-16 and Unicode ranges" {
    const allocator = std.testing.allocator;
    const root_value = try fixturesRoot(allocator) orelse return error.SkipZigTest;
    defer allocator.free(root_value);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root_value});
    defer context.deinit();
    var service = SearchService.init(allocator, std.testing.io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "GameOfLife", &.{root_value}, .{});
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 4), result.match_count);

    try replaceOwned(allocator, &q.pattern, "Helvetica");
    var utf16 = try runQuery(allocator, &service, &q);
    defer utf16.deinit();
    try std.testing.expectEqual(@as(usize, 3), utf16.match_count);

    try replaceOwned(allocator, &q.pattern, "语");
    var unicode = try runQuery(allocator, &service, &q);
    defer unicode.deinit();
    try std.testing.expectEqual(@as(usize, 1), unicode.match_count);
}

test "TextSearch: invalid regex is rejected before starting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const context = try WorkspaceContextService.initEmpty(allocator, "test");
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });
    var q = try search.TextQuery.init(allocator, "(", &.{}, "", "", &.{});
    defer q.deinit();
    q.is_regex = true;
    try std.testing.expectError(error.InvalidSearchPattern, service.startTextSearch(&q));
}

test "TextSearch: cancellation stops a native search" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(data);
    @memset(data, 'a');
    try writeFile(&tmp, io, "data.txt", data);
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });
    var q = try makeQuery(allocator, "needle", &.{root}, .{});
    defer q.deinit();
    var job = try service.startTextSearch(&q);
    const started = @import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io);
    job.cancel(job.context);
    job.deinit(job.context);
    const elapsed = @import("../../../../../base/common/timeCompat.zig").milliTimestamp(std.testing.io) - started;
    try std.testing.expect(elapsed < 2000);
}

test "TextSearch: symlink loop terminates and file links are searchable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, io, "a.txt", "needle\n");
    try tmp.dir.symLink(io, ".", "loop", .{ .is_directory = true });
    try tmp.dir.symLink(io, "a.txt", "link.txt", .{});
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });
    var q = try makeQuery(allocator, "needle", &.{root}, .{});
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.match_count);
}

test "TextSearch: upstream fixture result counts" {
    const allocator = std.testing.allocator;
    const root_value = try fixturesRoot(allocator) orelse return error.SkipZigTest;
    defer allocator.free(root_value);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root_value});
    defer context.deinit();
    var service = SearchService.init(allocator, std.testing.io, context, .{ .context = undefined, .read = null });

    const Case = struct {
        pattern: []const u8,
        count: usize,
        is_regex: bool = false,
        is_word: bool = false,
        include: []const u8 = "",
        exclude: []const u8 = "",
        max: usize = search.DEFAULT_MAX_SEARCH_RESULTS,
    };
    const cases = [_]Case{
        .{ .pattern = "GameOfLife", .count = 4 },
        .{ .pattern = "Game.?fL\\w?fe", .count = 4, .is_regex = true },
        .{ .pattern = "G\\u{0061}m\\u0065OfLife", .count = 4, .is_regex = true },
        .{ .pattern = "Life(?!P)", .count = 8, .is_regex = true },
        .{ .pattern = "GameOfLife.*", .count = 4, .is_regex = true },
        .{ .pattern = "GameOfLife", .count = 4, .is_word = true },
        .{ .pattern = " GameOfLife ", .count = 1, .is_word = true },
        .{ .pattern = ", as =", .count = 1, .is_word = true },
        .{ .pattern = "e", .count = 785 },
        .{ .pattern = "e", .count = 391, .exclude = "**/examples" },
        .{ .pattern = "e", .count = 414, .exclude = "**/examples,!examples/small.js" },
        .{ .pattern = "e", .count = 394, .include = "**/examples/**" },
        .{ .pattern = "e", .count = 371, .include = "**/examples/**", .exclude = "**/examples/small.js" },
        .{ .pattern = "a", .count = 520, .max = 520 },
        .{ .pattern = "ahsogehtdas", .count = 0 },
        .{ .pattern = "-size", .count = 9 },
    };
    for (cases) |case| {
        var q = try search.TextQuery.initWithOptions(allocator, case.pattern, &.{root_value}, case.include, case.exclude, &.{}, .{
            .max_results = case.max,
        });
        defer q.deinit();
        q.is_regex = case.is_regex;
        q.is_word_match = case.is_word;
        var result = try runQuery(allocator, &service, &q);
        defer result.deinit();
        try std.testing.expectEqual(case.count, result.match_count);
    }

    var unicode = try makeQuery(allocator, "语", &.{root_value}, .{});
    defer unicode.deinit();
    var unicode_result = try runQuery(allocator, &service, &unicode);
    defer unicode_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), unicode_result.match_count);
}

test "TextSearch: upstream context, multi-match and Unicode ranges" {
    const allocator = std.testing.allocator;
    const root_value = try fixturesRoot(allocator) orelse return error.SkipZigTest;
    defer allocator.free(root_value);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root_value});
    defer context.deinit();
    var service = SearchService.init(allocator, std.testing.io, context, .{ .context = undefined, .read = null });

    var context_query = try search.TextQuery.initWithOptions(allocator, "compiler.typeCheck();", &.{root_value}, "", "", &.{}, .{
        .surrounding_context = 1,
    });
    defer context_query.deinit();
    var context_result = try runQuery(allocator, &service, &context_query);
    defer context_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), context_result.match_count);
    try std.testing.expectEqual(@as(usize, 1), context_result.files.len);
    try std.testing.expectEqual(@as(usize, 2), context_result.files[0].contexts.len);
    try std.testing.expectEqual(@as(usize, 24), context_result.files[0].contexts[0].line_number);
    try std.testing.expectEqualStrings("        compiler.addUnit(prog,\"input.ts\");", context_result.files[0].contexts[0].text);
    try std.testing.expectEqual(@as(usize, 26), context_result.files[0].contexts[1].line_number);
    try std.testing.expectEqualStrings("        compiler.emit();", context_result.files[0].contexts[1].text);

    var multi = try search.TextQuery.initWithOptions(allocator, "h\\d,", &.{root_value}, "", "", &.{}, .{});
    defer multi.deinit();
    multi.is_regex = true;
    var multi_result = try runQuery(allocator, &service, &multi);
    defer multi_result.deinit();
    try std.testing.expectEqual(@as(usize, 15), multi_result.match_count);
    try std.testing.expectEqual(@as(usize, 3), multi_result.files.len);
    try std.testing.expectEqual(@as(usize, 5), multi_result.files[0].first_ranges);

    var unicode = try makeQuery(allocator, "语", &.{root_value}, .{});
    defer unicode.deinit();
    var unicode_result = try runQuery(allocator, &service, &unicode);
    defer unicode_result.deinit();
    const source = unicode_result.files[0].first_source.?;
    try std.testing.expectEqual(@as(usize, 0), source.start_line_number);
    try std.testing.expectEqual(@as(usize, "汉".len), source.start_column);
    try std.testing.expectEqual(@as(usize, "汉语".len), source.end_column);
}

test "TextSearch: multiroot fixtures and global excludes" {
    const allocator = std.testing.allocator;
    const fixtures = try fixturesRoot(allocator) orelse return error.SkipZigTest;
    defer allocator.free(fixtures);
    const examples = try std.fs.path.join(allocator, &.{ fixtures, "examples" });
    defer allocator.free(examples);
    const more = try std.fs.path.join(allocator, &.{ fixtures, "more" });
    defer allocator.free(more);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{ examples, more });
    defer context.deinit();
    var service = SearchService.init(allocator, std.testing.io, context, .{ .context = undefined, .read = null });

    var conway = try makeQuery(allocator, "conway", &.{ examples, more }, .{});
    defer conway.deinit();
    var conway_result = try runQuery(allocator, &service, &conway);
    defer conway_result.deinit();
    try std.testing.expectEqual(@as(usize, 8), conway_result.match_count);

    var e = try makeQuery(allocator, "e", &.{ examples, more }, .{});
    defer e.deinit();
    try replaceOwned(allocator, &e.exclude_pattern, "**/*.txt");
    var e_txt = try runQuery(allocator, &service, &e);
    defer e_txt.deinit();
    try std.testing.expectEqual(@as(usize, 394), e_txt.match_count);

    try replaceOwned(allocator, &e.exclude_pattern, "**/*.txt,**/*.js");
    var e_none = try runQuery(allocator, &service, &e);
    defer e_none.deinit();
    try std.testing.expectEqual(@as(usize, 0), e_none.match_count);
}

test "TextSearch: filtered exclude exceptions do not consume the limit" {
    const allocator = std.testing.allocator;
    const fixtures = try fixturesRoot(allocator) orelse return error.SkipZigTest;
    defer allocator.free(fixtures);
    const examples = try std.fs.path.join(allocator, &.{ fixtures, "examples" });
    defer allocator.free(examples);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{fixtures});
    defer context.deinit();
    var service = SearchService.init(allocator, std.testing.io, context, .{ .context = undefined, .read = null });

    var q = try search.TextQuery.initWithOptions(allocator, "e", &.{fixtures}, "examples/employee.js", "examples,!examples", &.{}, .{
        .max_results = 1,
    });
    defer q.deinit();
    var result = try runQuery(allocator, &service, &q);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.match_count);
    try std.testing.expect(result.limit_hit);
}

test "TextSearch: SIMD literal variants, repeated chars and non-ASCII" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "lit.txt", "x\nababa\naaaa\ncafé CAFÉ\n汉语词典\n0123456789abcdef_LongNeedle_XYZ\n");

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    const Case = struct {
        pattern: []const u8,
        expected: usize,
        case_sensitive: bool = false,
    };
    const cases = [_]Case{
        .{ .pattern = "x", .expected = 2 }, // "x" and "XYZ"
        .{ .pattern = "x", .expected = 1, .case_sensitive = true },
        .{ .pattern = "aa", .expected = 2 }, // "aaaa" non-overlapping
        .{ .pattern = "aba", .expected = 1 },
        .{ .pattern = "café", .expected = 1, .case_sensitive = true },
        .{ .pattern = "café", .expected = 2, .case_sensitive = false },
        .{ .pattern = "语", .expected = 1 },
        .{ .pattern = "_longneedle_xyz", .expected = 1, .case_sensitive = false },
    };
    for (cases) |case| {
        var q = try makeQuery(allocator, case.pattern, &.{root}, .{});
        defer q.deinit();
        q.is_case_sensitive = case.case_sensitive;
        var res = try runQuery(allocator, &service, &q);
        defer res.deinit();
        try std.testing.expectEqual(case.expected, res.match_count);
    }
}

test "TextSearch: whole-word SIMD and Unicode boundary fallback" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "word.txt", "alpha xalpha alphax alpha_1\néalpha alphaé\nxababa aba\n");

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "alpha", &.{root}, .{});
    defer q.deinit();
    q.is_word_match = true;
    var res = try runQuery(allocator, &service, &q);
    defer res.deinit();
    // Only the standalone "alpha" on line 0 matches; "éalpha" and "alphaé" are rejected by PCRE2 UCP \b.
    try std.testing.expectEqual(@as(usize, 1), res.match_count);

    var q2 = try makeQuery(allocator, "aba", &.{root}, .{});
    defer q2.deinit();
    q2.is_word_match = true;
    var res2 = try runQuery(allocator, &service, &q2);
    defer res2.deinit();
    try std.testing.expectEqual(@as(usize, 1), res2.match_count);
}

test "TextSearch: regex prefilter edge cases and inline flags" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "rx.txt", "ab\nb\naab\nfoo\nbar\nALPHA\nfn myFunc(self, x)\n");

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    const Case = struct { pattern: []const u8, expected: usize, case_sensitive: bool = true };
    const cases = [_]Case{
        .{ .pattern = "a?b", .expected = 4 }, // "ab", "b", "aab" ("ab"), "bar" ("b")
        .{ .pattern = "a*b", .expected = 4 },
        .{ .pattern = "a{0,2}b", .expected = 4 },
        .{ .pattern = "foo|bar", .expected = 2 },
        .{ .pattern = "(?i)alpha", .expected = 1 },
        .{ .pattern = "fn [a-zA-Z0-9_]+\\(self", .expected = 1 },
    };
    for (cases) |case| {
        var q = try makeQuery(allocator, case.pattern, &.{root}, .{});
        defer q.deinit();
        q.is_regex = true;
        q.is_case_sensitive = case.case_sensitive;
        var res = try runQuery(allocator, &service, &q);
        defer res.deinit();
        try std.testing.expectEqual(case.expected, res.match_count);
    }
}

test "TextSearch: CRLF previews, contexts, and binary/invalid-UTF8 lazy checks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "crlf.txt", "first\r\nneedle_line\r\nthird\r\n");
    // NUL byte well after the needle must still classify the file as binary.
    var bin_buf: [2048]u8 = @splat('a');
    @memcpy(bin_buf[0..6], "needle");
    bin_buf[1500] = 0;
    try writeFile(&tmp, io, "binary.dat", &bin_buf);
    // Invalid UTF-8 byte 0xFF before needle decodes to 3-byte U+FFFD.
    try writeFile(&tmp, io, "badutf8.txt", &[_]u8{ 0xFF, 'n', 'e', 'e', 'd', 'l', 'e', '\n' });

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "needle", &.{root}, .{ .surrounding_context = 1 });
    defer q.deinit();
    var res = try runQuery(allocator, &service, &q);
    defer res.deinit();
    // binary.dat is rejected; crlf.txt and badutf8.txt match.
    try std.testing.expectEqual(@as(usize, 2), res.files.len);
    for (res.files) |file| {
        if (std.mem.endsWith(u8, file.path, "crlf.txt")) {
            try std.testing.expectEqual(@as(usize, 2), file.contexts.len);
            try std.testing.expectEqualStrings("first", file.contexts[0].text);
            try std.testing.expectEqualStrings("third", file.contexts[1].text);
        } else {
            try std.testing.expect(std.mem.endsWith(u8, file.path, "badutf8.txt"));
            try std.testing.expectEqual(@as(usize, 3), file.first_source.?.start_column);
        }
    }

    // Regex ^...$ on CRLF must match without trailing \r.
    var rx = try makeQuery(allocator, "^needle_line$", &.{root}, .{});
    defer rx.deinit();
    rx.is_regex = true;
    var rx_res = try runQuery(allocator, &service, &rx);
    defer rx_res.deinit();
    try std.testing.expectEqual(@as(usize, 1), rx_res.match_count);
}

test "TextSearch: bare include glob and directory pruning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(&tmp, io, "root.txt", "needle\n");
    try writeFile(&tmp, io, "a/b/nested.txt", "needle\n");
    try writeFile(&tmp, io, "a/b/other.md", "needle\n");
    try writeFile(&tmp, io, "skip/dir/ignored.txt", "needle\n");

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try search.TextQuery.initWithOptions(allocator, "needle", &.{root}, "*.txt", "**/skip/**", &.{}, .{});
    defer q.deinit();
    q.settings.use_parent_ignore_files = false;
    q.settings.use_global_ignore_files = false;
    var res = try runQuery(allocator, &service, &q);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 2), res.files.len);
}

test "TextSearch: parallel multi-dir search respects max_results without leaks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var d: usize = 0;
    while (d < 8) : (d += 1) {
        var f: usize = 0;
        while (f < 8) : (f += 1) {
            const rel = try std.fmt.allocPrint(allocator, "dir{d}/file{d}.txt", .{ d, f });
            defer allocator.free(rel);
            try writeFile(&tmp, io, rel, "hit one\nhit two\nhit three\n");
        }
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var q = try makeQuery(allocator, "hit", &.{root}, .{ .max_results = 25 });
    defer q.deinit();
    var res = try runQuery(allocator, &service, &q);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 25), res.match_count);
    try std.testing.expect(res.limit_hit);
}
