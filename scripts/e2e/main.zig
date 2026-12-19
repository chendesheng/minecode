//! Run plain-text workflows against a staged or installed Minecode.
const std = @import("std");
pub const std_options: std.Options = .{ .log_level = .warn };
const builtin = @import("builtin");
const dsl = @import("dsl.zig");
const smoke = @import("smoke.zig");
const fixture = @import("fixture.zig");
const Pool = @import("parallel-tests").Pool;
const Str = dsl.Str;
const eq = dsl.eq;
const mem = std.mem;
const cwd = std.Io.Dir.cwd;
const platform = @tagName(builtin.os.tag);
const Script = struct { name: Str, path: Str, source: Str };
const Job = struct {
    script: Script,
    launcher: Str,
    native_only: bool,
    artifacts: Str,
    dependencies: ?Str,
    root: Str,
    timeout_ms: u32,
};
const Suite = enum { offline, cases, extensions, pinned, gallery, smoke, languages, all };
const usage =
    \\zig build test-e2e [-Dtest-workers=N] -- [--package-dir DIR | --install-dir DIR]
    \\    [--suite offline|cases|extensions|pinned|gallery|smoke|languages|all] [--dependencies DIR]
    \\    [--native-only] [--test GLOB ...] [--retries N] [--case-timeout-ms N]
    \\    [--list | --check] [--artifacts-dir DIR] [FILE.e2e ...]
    \\The default offline suite includes cases and extensions.
    \\
;
fn defaultCaseTimeoutMs(suite: Suite) u32 {
    return switch (suite) {
        .offline, .cases, .extensions, .pinned => 120_000,
        .smoke, .languages => 90_000,
        .gallery, .all => 600_000,
    };
}
fn parseCaseTimeout(value: Str) !u32 {
    const parsed = std.fmt.parseInt(u32, value, 10) catch return error.InvalidTimeout;
    if (parsed == 0) return error.InvalidTimeout;
    return parsed;
}
fn parseRetries(value: Str) !usize {
    return std.fmt.parseInt(u8, value, 10) catch return error.InvalidRetries;
}
fn applicable(raw: Str) !bool {
    var lines = mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const s = dsl.trim(line);
        if (s.len == 0) continue;
        if (s[0] != '#') break;
        const i = mem.findScalar(u8, s, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(dsl.trim(s[1..i]), "platforms")) continue;
        var names = mem.tokenizeScalar(u8, s[i + 1 ..], ',');
        var found = false;
        while (names.next()) |name| {
            const n = dsl.trim(name);
            for ([_]Str{ "linux", "macos", "windows" }) |os| {
                if (std.ascii.eqlIgnoreCase(os, n)) break;
            } else return error.UnknownPlatform;
            found = found or std.ascii.eqlIgnoreCase(platform, n);
        }
        return found;
    }
    return true;
}
fn glob(a: mem.Allocator, pattern: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '^');
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        switch (c) {
            '*' => try out.appendSlice(a, ".*"),
            '?' => try out.append(a, '.'),
            '[' => {
                if (mem.findScalarPos(u8, pattern, i + 1, ']')) |end| {
                    if (end > i + 1) {
                        try out.append(a, '[');
                        i += 1;
                        if (pattern[i] == '!') {
                            try out.append(a, '^');
                            i += 1;
                        }
                        try out.appendSlice(a, pattern[i .. end + 1]);
                        i = end;
                        continue;
                    }
                }
                try out.appendSlice(a, "\\[");
            },
            else => {
                if (!std.ascii.isAlphanumeric(c)) try out.append(a, '\\');
                try out.append(a, c);
            },
        }
    }
    try out.append(a, '$');
    return out.toOwnedSlice(a);
}
fn less(_: void, x: Str, y: Str) bool {
    return mem.lessThan(u8, x, y);
}
fn print(io: std.Io, comptime fmt: Str, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buffer);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}
pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (eq(args[args.len - 1], "--minecode-test-worker")) {
        try Pool.serveCases(init, runCase);
        return 0;
    }
    var paths: std.ArrayList(Str) = .empty;
    var filters: std.ArrayList(Str) = .empty;
    var list = false;
    var check = false;
    var prefix: ?Str = null;
    var staged = false;
    var native_only = false;
    var artifacts: ?Str = null;
    var dependencies: ?Str = null;
    var suite: Suite = .offline;
    var retries: usize = 0;
    var case_timeout_ms: ?u32 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (dsl.starts(arg, "--minecode-test-workers=") or dsl.starts(arg, "--minecode-test-timeout-ms=")) continue;
        if (eq(arg, "--help")) {
            try print(io, "{s}", .{usage});
            return 0;
        }
        if (eq(arg, "--list")) {
            list = true;
        } else if (eq(arg, "--native-only")) {
            native_only = true;
        } else if (eq(arg, "--check")) {
            check = true;
        } else if (!dsl.starts(arg, "-")) {
            try paths.append(a, arg);
        } else {
            i += 1;
            if (i == args.len) return error.MissingArgument;
            const value = args[i];
            if (eq(arg, "--test")) {
                try filters.append(a, value);
            } else if (eq(arg, "--suite")) {
                suite = std.meta.stringToEnum(Suite, value) orelse return error.InvalidSuite;
            } else if (eq(arg, "--dependencies")) {
                dependencies = value;
            } else if (eq(arg, "--retries")) {
                retries = try parseRetries(value);
            } else if (eq(arg, "--case-timeout-ms")) {
                case_timeout_ms = try parseCaseTimeout(value);
            } else if (eq(arg, "--artifacts-dir")) {
                artifacts = value;
            } else if (eq(arg, "--package-dir") or eq(arg, "--install-dir")) {
                if (prefix != null) return error.ConflictingPrefixes;
                prefix = value;
                staged = eq(arg, "--package-dir");
            } else return error.UnknownOption;
        }
    }
    var generated: smoke.Generated = .empty;
    if (paths.items.len == 0) {
        if (suite == .languages or suite == .all) {
            const exe = if (prefix) |p| try fixture.installation(a, io, p, staged, native_only) else null;
            generated = try smoke.languages(a, io, exe);
            try paths.appendSlice(a, generated.keys());
        }
        for ([_]Suite{ .cases, .extensions, .pinned, .gallery, .smoke }) |group| {
            if (suite != group and suite != .all and !(suite == .offline and (group == .cases or group == .extensions))) continue;
            const path = try std.fs.path.join(a, &.{ "scripts/e2e", @tagName(group) });
            var dir = try cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.kind == .file and mem.endsWith(u8, entry.name, ".e2e")) try paths.append(a, try std.fs.path.join(a, &.{ path, entry.name }));
            }
        }
        mem.sort(Str, paths.items, {}, less);
    }
    const found = try a.alloc(bool, filters.items.len);
    @memset(found, false);
    var scripts: std.ArrayList(Script) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (paths.items) |path| {
        const name = std.fs.path.stem(path);
        if (!eq(std.fs.path.extension(path), ".e2e") or name.len == 0 or eq(name, ".") or eq(name, "..")) return error.InvalidScriptPath;
        if (suite == .smoke and dependencies == null and smoke.taskProvider(name) and filters.items.len == 0 and !check and !list) continue;
        const raw = generated.get(path) orelse try cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
        if (!try applicable(raw)) continue;
        if ((try names.getOrPut(a, name)).found_existing) {
            std.debug.print("Duplicate test name {s}\n", .{name});
            return 2;
        }
        var selected = found.len == 0;
        for (filters.items, 0..) |pattern, j| {
            if (try dsl.matches(try glob(a, pattern), name)) {
                found[j] = true;
                selected = true;
            }
        }
        if (!selected) continue;
        if (list) {
            try print(io, "{s}\n", .{name});
            continue;
        }
        var at: dsl.Location = .{};
        var validation = std.heap.ArenaAllocator.init(init.gpa);
        defer validation.deinit();
        _ = dsl.parse(validation.allocator(), raw, &at) catch |err| {
            std.debug.print("{s}:{d}: {s} ({s})\n", .{ path, at.line, at.source, @errorName(err) });
            return 2;
        };
        try scripts.append(a, .{ .path = path, .name = name, .source = raw });
    }
    for (found, filters.items) |ok, pattern| if (!ok) {
        std.debug.print("No matching tests for {s}\n", .{pattern});
        return 2;
    };
    if (names.count() == 0) return error.NoApplicableScripts;
    if (list) return 0;
    if (check) {
        try print(io, "{d} scripts validated\n", .{scripts.items.len});
        return 0;
    }
    const launcher = try fixture.installation(a, io, prefix orelse return error.MissingInstallOrPackageDir, staged, native_only);
    const target = artifacts orelse try fixture.temp(a, io, init.environ_map, "artifacts");
    const timeout_ms = case_timeout_ms orelse defaultCaseTimeoutMs(suite);
    var display_pool: Pool = undefined;
    try display_pool.init(init.minimal, null);
    const workers = @min(display_pool.worker_count, scripts.items.len);
    display_pool.deinit();
    try print(io, "Platform: {s}\nInstalled launcher: {s}\nWorkers: {d}\n", .{ platform, launcher, workers });
    const State = struct { outcome: enum { pending, passed, flaky, failed } = .pending };
    const states = try a.alloc(State, scripts.items.len);
    @memset(states, .{});
    var pending: std.ArrayList(usize) = .empty;
    for (0..scripts.items.len) |index| try pending.append(a, index);
    var attempt: usize = 1;
    while (pending.items.len != 0) {
        const batch = try a.dupe(usize, pending.items);
        const results = try runBatch(a, io, init.minimal, init.environ_map, scripts.items, batch, launcher, target, dependencies, native_only, timeout_ms, attempt);
        var retry: std.ArrayList(usize) = .empty;
        for (batch, results) |index, result| {
            const script = scripts.items[index];
            const state = &states[index];
            if (result.passed) {
                if (attempt == 1) {
                    state.outcome = .passed;
                    try print(io, "PASS {s} ({d} ms)\n", .{ script.name, result.elapsed_ms });
                } else {
                    state.outcome = .flaky;
                    try print(io, "FLAKY {s} (passed on attempt {d} in {d} ms)\n", .{ script.name, attempt, result.elapsed_ms });
                }
                continue;
            }
            if (attempt <= retries) {
                try print(io, "RETRY {s} (attempt {d} failed)\n{s}", .{ script.name, attempt, result.failure });
                try retry.append(a, index);
            } else {
                state.outcome = .failed;
                try fixture.write(io, try std.fs.path.join(a, &.{ target, script.name, "failure.txt" }), result.failure);
                try print(io, "{s}", .{result.failure});
            }
        }
        pending = retry;
        attempt += 1;
    }
    var flaky: usize = 0;
    var failures: usize = 0;
    for (states) |state| switch (state.outcome) {
        .passed => {},
        .flaky => flaky += 1,
        .failed => failures += 1,
        .pending => unreachable,
    };
    try print(io, "{d} passed ({d} flaky), {d} failed\nArtifacts: {s}\n", .{ scripts.items.len - failures, flaky, failures, target });
    return @intFromBool(failures != 0);
}

const BatchResult = struct { passed: bool, elapsed_ms: i64, failure: Str = "" };

fn runBatch(a: mem.Allocator, io: std.Io, proc: std.process.Init.Minimal, env: *const std.process.Environ.Map, scripts: []const Script, batch: []const usize, launcher: Str, target: Str, dependencies: ?Str, native_only: bool, timeout_ms: u32, attempt: usize) ![]BatchResult {
    const results = try a.alloc(BatchResult, batch.len);
    @memset(results, .{ .passed = false, .elapsed_ms = 0 });
    const roots = try a.alloc(Str, batch.len);
    @memset(roots, "");
    defer for (roots) |root| if (root.len != 0) cleanup(io, root);
    const inputs = try a.alloc(Str, batch.len);
    for (batch, 0..) |index, j| {
        const script = scripts[index];
        const attempt_dir = try std.fs.path.join(a, &.{ target, script.name, try std.fmt.allocPrint(a, "attempt-{d}", .{attempt}) });
        try cwd().createDirPath(io, attempt_dir);
        const root = try fixture.temp(a, io, env, "e2e");
        roots[j] = root;
        inputs[j] = try std.json.Stringify.valueAlloc(a, Job{
            .script = script,
            .launcher = launcher,
            .native_only = native_only,
            .root = root,
            .artifacts = attempt_dir,
            .dependencies = dependencies,
            .timeout_ms = timeout_ms,
        }, .{});
    }
    var pool: Pool = undefined;
    try pool.init(proc, null);
    defer pool.deinit();
    try pool.startCases(inputs);
    for (batch, 0..) |index, j| {
        const script = scripts[index];
        const slot = pool.waitCase(j);
        cleanup(io, roots[j]);
        roots[j] = "";
        if (slot.stderr.len != 0) try std.Io.File.stderr().writeStreamingAll(io, slot.stderr);
        if (slot.flags.status == .pass) {
            results[j] = .{ .passed = true, .elapsed_ms = slot.elapsed_ms };
            continue;
        }
        const path = try std.fs.path.join(a, &.{ target, script.name, try std.fmt.allocPrint(a, "attempt-{d}", .{attempt}), "failure.txt" });
        if (slot.err) |err| {
            try fixture.write(io, path, try std.fmt.allocPrint(a, "FAIL {s}: worker {s}\n", .{ script.path, @errorName(err) }));
        }
        results[j] = .{ .passed = false, .elapsed_ms = slot.elapsed_ms, .failure = try fixture.read(a, io, path) orelse return error.MissingCaseFailure };
    }
    return results;
}

fn cleanup(io: std.Io, root: Str) void {
    cwd().deleteTree(io, root) catch |err| std.debug.print("Cannot clean up {s}: {s}\n", .{ root, @errorName(err) });
}

fn runCase(init: std.process.Init, input: Str) !bool {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try std.json.parseFromSliceLeaky(Job, a, input, .{});
    const script = job.script;
    var at: dsl.Location = .{};
    const steps = try dsl.parse(a, script.source, &at);
    const group = std.fs.path.basename(std.fs.path.dirname(script.path) orelse "");
    const smoke_case = if (eq(group, "smoke")) script.name else "";
    @import("runner.zig").run(a, init.io, init.environ_map, job.root, job.launcher, job.artifacts, smoke_case, job.dependencies, job.native_only, job.timeout_ms, steps, &at) catch |err| {
        const message = try std.fmt.allocPrint(a, "FAIL {s}:{d}: {s} ({s})\n", .{ script.path, at.line, at.source, @errorName(err) });
        try fixture.write(init.io, try std.fs.path.join(a, &.{ job.artifacts, "failure.txt" }), message);
        return false;
    };
    return true;
}
test "platform selection only considers leading comments" {
    try std.testing.expect(try applicable("launch\n# platforms: invalid"));
    try std.testing.expect(try applicable("# intro\n# Platforms: Windows, Linux, macOS\nlaunch"));
    try std.testing.expectError(error.UnknownPlatform, applicable("# platforms: linux, beos"));
    try std.testing.expect(try applicable("# platforms: windows") == (builtin.os.tag == .windows));
}
test "glob filters" {
    const a = std.testing.allocator;
    const pattern = try glob(a, "foo-*[ab]?.txt");
    defer a.free(pattern);
    try std.testing.expect(try dsl.matches(pattern, "foo-ba1.txt"));
    try std.testing.expect(!try dsl.matches(pattern, "foo-ba1_txt"));
}
test "case budgets and retry options are validated" {
    try std.testing.expectEqual(@as(u32, 120_000), defaultCaseTimeoutMs(.offline));
    try std.testing.expectEqual(@as(u32, 120_000), defaultCaseTimeoutMs(.pinned));
    try std.testing.expectEqual(@as(u32, 90_000), defaultCaseTimeoutMs(.smoke));
    try std.testing.expectEqual(@as(u32, 600_000), defaultCaseTimeoutMs(.gallery));
    try std.testing.expectEqual(@as(u32, 600_000), defaultCaseTimeoutMs(.all));
    try std.testing.expectEqual(@as(u32, 1), try parseCaseTimeout("1"));
    try std.testing.expectError(error.InvalidTimeout, parseCaseTimeout("0"));
    try std.testing.expectError(error.InvalidTimeout, parseCaseTimeout("-1"));
    try std.testing.expectError(error.InvalidTimeout, parseCaseTimeout("nope"));
    try std.testing.expectEqual(@as(usize, 0), try parseRetries("0"));
    try std.testing.expectEqual(@as(usize, 1), try parseRetries("1"));
    try std.testing.expectError(error.InvalidRetries, parseRetries("-1"));
    try std.testing.expectError(error.InvalidRetries, parseRetries("300"));
}
test {
    _ = @import("dsl.zig");
    _ = @import("screen.zig");
    _ = @import("processes.zig");
    _ = @import("fixture.zig");
}
