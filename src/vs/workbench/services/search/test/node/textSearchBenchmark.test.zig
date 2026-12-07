// End-to-end benchmark suite for `SearchService` (zlob + SIMD + PCRE2 JIT).
//
// Run with:
//   zig build bench-search -Doptimize=ReleaseFast
//   zig build bench-search -Doptimize=ReleaseFast -Dsearch-bench-filter="literal"

const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const search = @import("../../common/search.zig");
const workspace_context = @import("../../../workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const SearchService = @import("../../common/searchService.zig").SearchService;
const file_search = @import("../../node/fileSearch.zig");
const file_search_worker = @import("../../node/fileSearchWorker.zig");

fn enabled() bool {
    return build_options.bench;
}

fn nowNs(io: Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

const Case = struct {
    name: []const u8,
    folder: []const u8,
    pattern: []const u8,
    is_regex: bool = false,
    is_word_match: bool = false,
    is_case_sensitive: bool = false,
};

fn runOnce(allocator: Allocator, io: Io, case: Case) !struct { ns: i64, files: usize, matches: usize } {
    const root = Io.Dir.cwd().realPathFileAlloc(io, case.folder, allocator) catch return error.SkipZigTest;
    defer allocator.free(root);

    const context = try WorkspaceContextService.initWithFolders(allocator, "bench", &.{root});
    defer context.deinit();
    var service = SearchService.init(allocator, io, context, .{ .context = undefined, .read = null });

    var query = try search.TextQuery.initWithOptions(allocator, case.pattern, &.{root}, "", "", &.{}, .{
        .max_results = std.math.maxInt(usize),
    });
    defer query.deinit();
    query.is_regex = case.is_regex;
    query.is_word_match = case.is_word_match;
    query.is_case_sensitive = case.is_case_sensitive;
    query.settings.use_parent_ignore_files = false;
    query.settings.use_global_ignore_files = false;

    const start = nowNs(io);
    var job = try service.startTextSearch(&query);
    defer job.deinit(job.context);

    var files: usize = 0;
    var matches: usize = 0;
    while (true) {
        const step = try job.step(job.context, allocator, 256);
        defer allocator.free(step.results);
        for (step.results) |*file| {
            defer file.deinit();
            files += 1;
            for (file.results) |m| matches += m.range_locations.len;
        }
        for (step.messages) |msg| allocator.free(msg.text);
        if (step.messages.len > 0) allocator.free(step.messages);
        if (step.done) break;
    }
    return .{ .ns = nowNs(io) - start, .files = files, .matches = matches };
}

fn benchCase(case: Case) !void {
    if (!enabled()) return error.SkipZigTest;
    const allocator = std.heap.c_allocator;
    const io = std.testing.io;

    // Warmup run (populates OS dentry/page cache just like repeated rg runs)
    _ = runOnce(allocator, io, case) catch |err| switch (err) {
        error.SkipZigTest => return err,
        else => return err,
    };

    var times: [5]i64 = undefined;
    var files: usize = 0;
    var matches: usize = 0;
    for (&times) |*slot| {
        const res = try runOnce(allocator, io, case);
        slot.* = res.ns;
        files = res.files;
        matches = res.matches;
    }
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    const min_ms = @as(f64, @floatFromInt(times[0])) / 1_000_000.0;
    const med_ms = @as(f64, @floatFromInt(times[2])) / 1_000_000.0;
    std.debug.print("{s:<26} min={d:6.2}ms  med={d:6.2}ms  files={d:5}  matches={d}\n", .{
        case.name,
        min_ms,
        med_ms,
        files,
        matches,
    });
}

test "benchmark: Search literal rare (src)" {
    try benchCase(.{ .name = "literal rare (src)", .folder = "src", .pattern = "TextSearchWorker" });
}

test "benchmark: Search literal common (src)" {
    try benchCase(.{ .name = "literal common (src)", .folder = "src", .pattern = "allocator" });
}

test "benchmark: Search word match (src)" {
    try benchCase(.{ .name = "word match (src)", .folder = "src", .pattern = "allocator", .is_word_match = true });
}

test "benchmark: Search regex (src)" {
    try benchCase(.{ .name = "regex (src)", .folder = "src", .pattern = "fn [a-zA-Z0-9_]+\\(self", .is_regex = true });
}

test "benchmark: Search literal rare (vscode)" {
    try benchCase(.{ .name = "literal rare (vscode)", .folder = "vscode", .pattern = "ripgrepTextSearchEngine" });
}

test "benchmark: Search regex (vscode)" {
    try benchCase(.{ .name = "regex (vscode)", .folder = "vscode", .pattern = "class [A-Z][a-zA-Z0-9]+Service", .is_regex = true });
}

fn benchFileWalk(name: []const u8, folder: []const u8) !void {
    if (!enabled()) return;
    const allocator = std.heap.c_allocator;
    const io = std.testing.io;
    const root = Io.Dir.cwd().realPathFileAlloc(io, folder, allocator) catch return error.SkipZigTest;
    defer allocator.free(root);

    var settings = search.FileSearchSettings{};
    settings.use_parent_ignore_files = false;
    settings.use_global_ignore_files = false;

    const folders = [_]search.FolderInfo{.{ .resource = root, .name = folder }};
    var query = try search.FileQuery.init(allocator, &folders, .{
        .settings = settings,
    });
    defer query.deinit();

    // Warmup
    {
        var walker = try file_search.FileWalker.init(allocator, io, &query, "rg");
        defer walker.deinit();
        var outcome = try walker.walk();
        outcome.deinit();
    }

    var times: [5]i64 = undefined;
    var files: usize = 0;
    for (&times) |*slot| {
        const start = nowNs(io);
        var walker = try file_search.FileWalker.init(allocator, io, &query, "rg");
        defer walker.deinit();
        var outcome = try walker.walk();
        files = outcome.matches.len;
        outcome.deinit();
        slot.* = nowNs(io) - start;
    }

    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    const min_ms = @as(f64, @floatFromInt(times[0])) / 1_000_000.0;
    const med_ms = @as(f64, @floatFromInt(times[2])) / 1_000_000.0;
    std.debug.print("{s:<26} min={d:6.2}ms  med={d:6.2}ms  files={d:5}\n", .{
        name,
        min_ms,
        med_ms,
        files,
    });
}

test "benchmark: Search File walk (src)" {
    try benchFileWalk("file walk (src)", "src");
}

test "benchmark: Search File walk (vscode)" {
    try benchFileWalk("file walk (vscode)", "vscode");
}

test "benchmark: Search File walk compact (vscode)" {
    if (!enabled()) return;
    const allocator = std.heap.c_allocator;
    const io = std.testing.io;
    const root = Io.Dir.cwd().realPathFileAlloc(io, "vscode", allocator) catch return error.SkipZigTest;
    defer allocator.free(root);

    var settings = search.FileSearchSettings{};
    settings.use_parent_ignore_files = false;
    settings.use_global_ignore_files = false;

    const folders = [_]search.FolderInfo{.{ .resource = root, .name = "vscode" }};
    var query = try search.FileQuery.init(allocator, &folders, .{
        .settings = settings,
    });
    defer query.deinit();

    {
        var walker = try file_search.FileWalker.init(allocator, io, &query, "rg");
        defer walker.deinit();
        var outcome = try walker.walkCompact();
        outcome.deinit();
    }

    var times: [5]i64 = undefined;
    var files: usize = 0;
    for (&times) |*slot| {
        const start = nowNs(io);
        var walker = try file_search.FileWalker.init(allocator, io, &query, "rg");
        defer walker.deinit();
        var outcome = try walker.walkCompact();
        files = outcome.matches.len;
        outcome.deinit();
        slot.* = nowNs(io) - start;
    }

    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    const min_ms = @as(f64, @floatFromInt(times[0])) / 1_000_000.0;
    const med_ms = @as(f64, @floatFromInt(times[2])) / 1_000_000.0;
    std.debug.print("{s:<26} min={d:6.2}ms  med={d:6.2}ms  files={d:5}\n", .{
        "file walk compact (vscode)",
        min_ms,
        med_ms,
        files,
    });
}

test "benchmark: Search File quickopen cold+filter (vscode)" {
    if (!enabled()) return;
    const allocator = std.heap.c_allocator;
    const io = std.testing.io;
    const root = Io.Dir.cwd().realPathFileAlloc(io, "vscode", allocator) catch return error.SkipZigTest;
    defer allocator.free(root);

    var settings = search.FileSearchSettings{};
    settings.use_parent_ignore_files = false;
    settings.use_global_ignore_files = false;
    const folders = [_]search.FolderInfo{.{ .resource = root, .name = "vscode" }};

    // Cold beginSession + empty filter (listing + cache build + initial results)
    var cold_times: [5]i64 = undefined;
    var filter_editor_times: [5]i64 = undefined;
    var filter_short_times: [5]i64 = undefined;
    var result_count: usize = 0;

    // Warmup
    {
        var worker = try file_search_worker.FileSearchWorker.init(allocator, .{});
        defer worker.deinit();
        try worker.beginSession(&folders, &.{}, settings);
        try worker.request("");
        var res = worker.takeResultFor("", 30_000) orelse return error.Timeout;
        res.deinit();
        try worker.request("editor");
        var res2 = worker.takeResultFor("editor", 30_000) orelse return error.Timeout;
        res2.deinit();
    }

    for (0..5) |idx| {
        var worker = try file_search_worker.FileSearchWorker.init(allocator, .{});
        defer worker.deinit();

        const cold_start = nowNs(io);
        try worker.beginSession(&folders, &.{}, settings);
        try worker.request("");
        var cold_res = worker.takeResultFor("", 30_000) orelse return error.Timeout;
        result_count = cold_res.matches.len;
        cold_res.deinit();
        cold_times[idx] = nowNs(io) - cold_start;

        const filter_start = nowNs(io);
        try worker.request("editor");
        var res_editor = worker.takeResultFor("editor", 30_000) orelse return error.Timeout;
        res_editor.deinit();
        filter_editor_times[idx] = nowNs(io) - filter_start;

        const short_start = nowNs(io);
        try worker.request("e");
        var res_short = worker.takeResultFor("e", 30_000) orelse return error.Timeout;
        res_short.deinit();
        filter_short_times[idx] = nowNs(io) - short_start;
    }

    std.mem.sort(i64, &cold_times, {}, std.sort.asc(i64));
    std.mem.sort(i64, &filter_editor_times, {}, std.sort.asc(i64));
    std.mem.sort(i64, &filter_short_times, {}, std.sort.asc(i64));
    std.debug.print(
        "{s:<26} min={d:6.2}ms  med={d:6.2}ms  top={d}\n" ++
            "{s:<26} min={d:6.2}ms  med={d:6.2}ms\n" ++
            "{s:<26} min={d:6.2}ms  med={d:6.2}ms\n",
        .{
            "quickopen cold (vscode)",
            @as(f64, @floatFromInt(cold_times[0])) / 1_000_000.0,
            @as(f64, @floatFromInt(cold_times[2])) / 1_000_000.0,
            result_count,
            "quickopen 'editor'",
            @as(f64, @floatFromInt(filter_editor_times[0])) / 1_000_000.0,
            @as(f64, @floatFromInt(filter_editor_times[2])) / 1_000_000.0,
            "quickopen 'e'",
            @as(f64, @floatFromInt(filter_short_times[0])) / 1_000_000.0,
            @as(f64, @floatFromInt(filter_short_times[2])) / 1_000_000.0,
        },
    );
}
