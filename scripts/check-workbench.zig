// Workbench composition and dependency-boundary checker.
//
// Resolves every literal `@import("...zig")` relative to its source file,
// including imports in inline test blocks, and reports the dependency matrix
// between the top-level `src/vs` folders. The rules enforce the ownership
// boundaries described in `docs/editor-workbench-boundary-plan.md`:
//
//  * `editor` and `platform` must not import `workbench`.
//  * `platform` must not import `editor`, except for upstream-verified
//    importers (today only the agent-host diff worker, which is not ported).
//  * `platform/opener` and `platform/undoRedo` must not import `editor`.
//  * the portable Workbench shell must not import features or contain inline
//    tests, and `src/vs` must not import `src/tui`.
//  * every `*.test.zig` under `src/vs` is registered in the layer test root
//    that owns its upstream path, so splitting test binaries cannot silently
//    drop a suite.
//  * sub-layer boundaries from the build-performance plan hold:
//    `editor/common` does not import `editor/browser`, `editor/browser` does
//    not import `editor/contrib`, and `workbench/{browser,services}` do not
//    import `workbench/contrib` or `workbench/workbench.common.main.zig`.
//    A shrinking exception file lists the remaining production edges.
//
// Named module imports cannot expose Workbench code: no build module maps to
// `src/vs/workbench`, and the matrix is computed only from resolved paths.
// A `workbench` facade imported by platform/editor is therefore caught as a
// normal path edge.
const std = @import("std");

const shell = "src/vs/workbench/browser/workbench.zig";
const native_window = "src/tui/workbenchWindow.zig";
const exceptions = @embedFile("workbench-imports.txt");
const sub_layer_exceptions = @embedFile("workbench-sub-layer-imports.txt");

/// Roots that register test files: the six layer roots that `zig build test`
/// runs, plus the specialized opt-in suites (cassettes, gallery qualification,
/// benchmarks, watcher, terminal and JSON). Every `*.test.zig` under `src` must
/// be reachable from one of them so a new suite cannot silently stop running.
const test_registration_roots = [_][]const u8{
    "src/base_tests.zig",
    "src/platform_tests.zig",
    "src/editor_core_tests.zig",
    "src/editor_tests.zig",
    "src/workbench_tests.zig",
    "src/tui_tests.zig",
    "src/oracle_tests.zig",
    "src/gallery_qualification_tests.zig",
    "src/json_bench_tests.zig",
    "src/json_tests.zig",
    "src/markdown_bench_tests.zig",
    "src/watcher_tests.zig",
    "src/terminal_tests.zig",
    "src/model_bench_tests.zig",
    "src/diff_bench_tests.zig",
    "src/tree_bench_tests.zig",
};

const Folder = enum {
    base,
    platform,
    editor,
    workbench,
    code,
    server,
    sessions,
};

const folder_names = [_][]const u8{
    "base",
    "platform",
    "editor",
    "workbench",
    "code",
    "server",
    "sessions",
};

const Counts = struct {
    production: u64 = 0,
    test_edges: u64 = 0,
};

fn folderOf(path: []const u8) ?Folder {
    const prefix = "src/vs/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const name = rest[0..end];
    inline for (folder_names, 0..) |candidate, index| {
        if (std.mem.eql(u8, name, candidate)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

const SubLayer = enum {
    editor_common,
    editor_browser,
    editor_contrib,
    editor_all,
    workbench_browser,
    workbench_services,
    workbench_contrib,
    workbench_api,
    workbench_common_main,
};

fn subLayerOf(path: []const u8) ?SubLayer {
    const prefix = "src/vs/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    if (std.mem.startsWith(u8, rest, "editor/")) {
        const tail = rest["editor/".len..];
        if (std.mem.eql(u8, tail, "editor.all.zig")) return .editor_all;
        const end = std.mem.indexOfScalar(u8, tail, '/') orelse return null;
        const name = tail[0..end];
        if (std.mem.eql(u8, name, "common")) return .editor_common;
        if (std.mem.eql(u8, name, "browser")) return .editor_browser;
        if (std.mem.eql(u8, name, "contrib")) return .editor_contrib;
        return null;
    }
    if (std.mem.startsWith(u8, rest, "workbench/")) {
        const tail = rest["workbench/".len..];
        if (std.mem.eql(u8, tail, "workbench.common.main.zig")) return .workbench_common_main;
        const end = std.mem.indexOfScalar(u8, tail, '/') orelse return null;
        const name = tail[0..end];
        if (std.mem.eql(u8, name, "browser")) return .workbench_browser;
        if (std.mem.eql(u8, name, "services")) return .workbench_services;
        if (std.mem.eql(u8, name, "contrib")) return .workbench_contrib;
        if (std.mem.eql(u8, name, "api")) return .workbench_api;
        return null;
    }
    return null;
}

fn subLayerViolation(from: SubLayer, to: SubLayer) bool {
    return switch (from) {
        .editor_common => to == .editor_browser or to == .editor_all,
        .editor_browser => to == .editor_contrib or to == .editor_all,
        .editor_contrib => to == .editor_all,
        .workbench_browser => to == .workbench_contrib or to == .workbench_common_main,
        .workbench_services => to == .workbench_contrib or to == .workbench_api,
        else => false,
    };
}

fn isTestPath(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".test.zig")) return true;
    return std.mem.indexOf(u8, path, "/test/") != null;
}

fn lineOf(source: []const u8, offset: usize) usize {
    return std.mem.count(u8, source[0..offset], "\n") + 1;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var allowed: std.StringHashMapUnmanaged(bool) = .empty;
    defer allowed.deinit(allocator);
    {
        var lines = std.mem.tokenizeAny(u8, exceptions, "\r\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            try allowed.put(allocator, trimmed, false);
        }
    }

    var sub_allowed: std.StringHashMapUnmanaged(bool) = .empty;
    defer sub_allowed.deinit(allocator);
    {
        var lines = std.mem.tokenizeAny(u8, sub_layer_exceptions, "\r\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            try sub_allowed.put(allocator, trimmed, false);
        }
    }

    var matrix: [folder_names.len][folder_names.len]Counts = undefined;
    for (&matrix) |*row| for (row) |*cell| {
        cell.* = .{};
    };
    var ok = true;
    var saw_shell = false;
    var saw_native = false;
    var test_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (test_files.items) |path| allocator.free(path);
        test_files.deinit(allocator);
    }
    var root = try std.Io.Dir.cwd().openDir(init.io, "src", .{ .iterate = true });
    defer root.close(init.io);
    var walker = try root.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind == .directory) {
            if (entry.basename[0] == '.') continue;
            try walker.enter(init.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const is_test_file = std.mem.endsWith(u8, entry.basename, ".test.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        const source = try entry.dir.readFileAllocOptions(init.io, entry.basename, temp, .unlimited, .of(u8), 0);
        const relative_path = try std.fmt.allocPrint(temp, "src/{s}", .{entry.path});
        const path = try temp.dupe(u8, relative_path);
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        if (is_test_file) {
            const registered_path = try allocator.dupe(u8, path["src/".len..]);
            errdefer allocator.free(registered_path);
            try test_files.append(allocator, registered_path);
        }
        const is_shell = std.mem.eql(u8, path, shell);
        const is_native = std.mem.eql(u8, path, native_window);
        const from = folderOf(path);
        const test_edge = isTestPath(path);
        if (is_shell) saw_shell = true;
        if (is_native) saw_native = true;

        var tokens = std.zig.Tokenizer.init(source);
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) break;
            if (is_shell and token.tag == .keyword_test) {
                std.log.err("inline test in portable Workbench; use an owner test path", .{});
                ok = false;
            }
            if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import")) continue;
            if (tokens.next().tag != .l_paren) continue;
            const name = tokens.next();
            if (name.tag != .string_literal) continue;
            const imported = try std.zig.string_literal.parseAlloc(temp, source[name.loc.start..name.loc.end]);
            if (!std.mem.endsWith(u8, imported, ".zig")) continue;
            std.mem.replaceScalar(u8, imported, '\\', '/');
            const target = try std.fs.path.resolveAllocPosix(temp, &.{ std.fs.path.dirnamePosix(path) orelse ".", imported });
            const to = folderOf(target);
            if (!test_edge) {
                if (subLayerOf(path)) |from_layer| {
                    if (subLayerOf(target)) |to_layer| {
                        if (subLayerViolation(from_layer, to_layer)) {
                            const sub_edge = try std.fmt.allocPrint(temp, "{s} -> {s}", .{ path, target });
                            if (sub_allowed.getPtr(sub_edge)) |found| {
                                found.* = true;
                            } else {
                                std.log.err("sub-layer import: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), sub_edge });
                                ok = false;
                            }
                        }
                    }
                }
            }
            if (from != null and to != null and from.? != to.?) {
                const counts = &matrix[@backingInt(from.?)][@backingInt(to.?)];
                if (test_edge) {
                    counts.test_edges += 1;
                } else {
                    counts.production += 1;
                }
            }

            if (is_shell and (std.mem.startsWith(u8, target, "src/vs/workbench/contrib/") or std.mem.startsWith(u8, target, "src/vs/editor/contrib/") or std.mem.startsWith(u8, target, "src/extensions/"))) {
                std.log.err("feature import in portable Workbench: {s}", .{target});
                ok = false;
            }

            const edge = try std.fmt.allocPrint(temp, "{s} -> {s}", .{ path, target });
            if (allowed.getPtr(edge)) |found| {
                found.* = true;
                continue;
            }

            // The shell and the native window are composition points. Their
            // edges are listed explicitly in the exceptions file.
            if (std.mem.eql(u8, target, shell)) {
                std.log.err("unexpected composition import: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), edge });
                ok = false;
                continue;
            }
            if (from != null and std.mem.startsWith(u8, target, "src/tui/")) {
                std.log.err("portable code imports the native host: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), edge });
                ok = false;
                continue;
            }
            if (from == .editor and to == .workbench) {
                std.log.err("editor imports Workbench: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), target });
                ok = false;
                continue;
            }
            if (from == .platform and to == .workbench) {
                std.log.err("platform imports Workbench: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), target });
                ok = false;
                continue;
            }
            if (from == .platform and to == .editor) {
                std.log.err("platform imports editor: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), target });
                ok = false;
                continue;
            }
        }
    }

    // Every test file under `src` must be reachable from one of the test
    // roots. `zig build test` runs the layer roots instead of the monolithic
    // `src/tests.zig`; an unregistered suite would silently stop running.
    {
        var reachable: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var keys = reachable.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            reachable.deinit(allocator);
        }
        try collectReachableFiles(allocator, init.io, &test_registration_roots, &reachable);
        for (test_files.items) |path| {
            const source_path = try std.fmt.allocPrint(allocator, "src/{s}", .{path});
            defer allocator.free(source_path);
            if (reachable.contains(source_path)) continue;
            std.log.err("test file is not registered in any test root: {s}", .{path});
            ok = false;
        }
    }

    var sub_it = sub_allowed.iterator();
    var sub_remaining: usize = 0;
    while (sub_it.next()) |entry| {
        if (entry.value_ptr.*) {
            sub_remaining += 1;
            continue;
        }
        std.log.err("remove obsolete sub-layer exception: {s}", .{entry.key_ptr.*});
        ok = false;
    }

    var it = allowed.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*) continue;
        std.log.err("remove obsolete exception: {s}", .{entry.key_ptr.*});
        ok = false;
    }

    std.debug.print("dependency matrix (production/test import edges)\n", .{});
    std.debug.print("{s:12}", .{"importer\\target"});
    for (folder_names) |name| std.debug.print("{s:>12}", .{name});
    std.debug.print("\n", .{});
    inline for (folder_names, 0..) |name, from_index| {
        std.debug.print("{s:12}", .{name});
        inline for (folder_names, 0..) |_, to_index| {
            const counts = matrix[from_index][to_index];
            var buffer: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d}/{d}", .{ counts.production, counts.test_edges }) catch "?";
            std.debug.print("{s:>12}", .{text});
        }
        std.debug.print("\n", .{});
    }

    std.debug.print("sub-layer production exceptions: {d}\n", .{sub_remaining});
    if (!ok or !saw_shell or !saw_native) return error.WorkbenchBoundary;
}

/// Walks literal `@import("...zig")` edges from `roots` and records every
/// reachable `src/...` path.
fn collectReachableFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: []const []const u8,
    reachable: *std.StringHashMapUnmanaged(void),
) !void {
    // Queue entries alias the map keys, which the caller frees.
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(allocator);
    for (roots) |root| {
        const copy = try allocator.dupe(u8, root);
        try reachable.put(allocator, copy, {});
        try queue.append(allocator, copy);
    }
    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const source_path = queue.items[index];
        const source = std.Io.Dir.cwd().readFileAllocOptions(io, source_path, allocator, .unlimited, .of(u8), 0) catch continue;
        defer allocator.free(source);
        var tokens = std.zig.Tokenizer.init(source);
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) break;
            if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import")) continue;
            if (tokens.next().tag != .l_paren) continue;
            const name = tokens.next();
            if (name.tag != .string_literal) continue;
            const imported = std.zig.string_literal.parseAlloc(allocator, source[name.loc.start..name.loc.end]) catch continue;
            defer allocator.free(imported);
            if (!std.mem.endsWith(u8, imported, ".zig")) continue;
            std.mem.replaceScalar(u8, imported, '\\', '/');
            const target = try std.fs.path.resolveAllocPosix(allocator, &.{ std.fs.path.dirnamePosix(source_path) orelse ".", imported });
            defer allocator.free(target);
            if (!std.mem.startsWith(u8, target, "src/")) continue;
            if (reachable.contains(target)) continue;
            const copy = try allocator.dupe(u8, target);
            try reachable.put(allocator, copy, {});
            try queue.append(allocator, copy);
        }
    }
}
