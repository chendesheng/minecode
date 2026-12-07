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
