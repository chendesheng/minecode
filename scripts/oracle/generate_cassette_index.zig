//! Regenerate or check the embedded Vim and Helix indexes from the checkout root.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;

const targets = [_]struct { data: Str, output: Str }{
    .{
        .data = "src/vs/editor/contrib/vim/test/data/oracle",
        .output = "src/vs/editor/contrib/vim/test/browser/vimCassettes.generated.zig",
    },
    .{
        .data = "src/vs/editor/contrib/helix/test/data/oracle",
        .output = "src/vs/editor/contrib/helix/test/browser/helixCassettes.generated.zig",
    },
};
const command = "zig run scripts/oracle/generate_cassette_index.zig";
const Index = struct { contents: Str, count: usize };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const check = args.len == 2 and std.mem.eql(u8, args[1], "--check");
    if (args.len != 1 and !check) {
        std.debug.print("usage: " ++ command ++ " [-- --check]\n", .{});
        return 1;
    }

    // Validate both corpora before writing either index.
    const root = Io.Dir.cwd();
    var indexes: [targets.len]Index = undefined;
    for (targets, &indexes) |target, *index| {
        var dir = try root.openDir(io, target.data, .{ .iterate = true });
        defer dir.close(io);
        const git = try std.process.run(arena, io, .{
            .argv = &.{ "git", "ls-files", "-z", "--", target.data },
        });
        if (!git.term.success()) {
            std.debug.print("git ls-files failed for {s}: {s}\n", .{ target.data, git.stderr });
            return 1;
        }
        index.* = loadIndex(arena, io, dir, git.stdout) catch |err| {
            std.debug.print("{s}: {t}\n", .{ target.data, err });
            return 1;
        };
    }
    for (targets, indexes) |target, index| {
        if (check) {
            if (!try indexMatches(arena, io, root, target.output, index.contents)) {
                std.debug.print("{s}: stale index. Regenerate with '" ++ command ++ "'\n", .{target.output});
                return 1;
            }
        } else {
            try root.writeFile(io, .{ .sub_path = target.output, .data = index.contents });
        }
        std.debug.print("{s}: {d} cassettes\n", .{ target.output, index.count });
    }
    return 0;
}

fn indexMatches(arena: Allocator, io: Io, root: Io.Dir, path: Str, expected: Str) !bool {
    const actual = root.readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    // A Git checkout may have converted the generated file to CRLF.
    return std.mem.eql(u8, try std.mem.replaceOwned(u8, arena, actual, "\r\n", "\n"), expected);
}

fn portable(name: Str) bool {
    if (name.len <= ".json".len or !std.mem.endsWith(u8, name, ".json")) return false;
    for (name[0 .. name.len - ".json".len], 0..) |c, i| {
        if (std.ascii.isLower(c) or std.ascii.isDigit(c) or (i != 0 and c == '_')) continue;
        return false;
    }
    return true;
}

fn validateNames(arena: Allocator, files: []const Str, tracked: Str) !void {
    // The filesystem can hide aliases on macOS and Windows. Include Git's
    // NUL-delimited paths for validation, but only embed files present on disk.
    var names: std.ArrayList(Str) = .empty;
    try names.appendSlice(arena, files);
    var paths = std.mem.tokenizeScalar(u8, tracked, 0);
    while (paths.next()) |path| {
        if (std.ascii.endsWithIgnoreCase(path, ".json"))
            try names.append(arena, std.fs.path.basenamePosix(path));
    }

    var folded: std.StringHashMapUnmanaged(Str) = .empty;
    for (names.items) |name| {
        const entry = try folded.getOrPut(arena, try std.ascii.allocLowerString(arena, name));
        if (entry.found_existing and !std.mem.eql(u8, entry.value_ptr.*, name)) {
            diagnostic("case-insensitive filename collision: {s} and {s}", .{ entry.value_ptr.*, name });
            return error.FilenameCollision;
        }
        entry.value_ptr.* = name;
    }
    for (names.items) |name| {
        if (!portable(name)) {
            diagnostic("non-portable cassette filename: {s}. Use lowercase ASCII names", .{name});
            return error.NonPortableFilename;
        }
    }
}

fn diagnostic(comptime fmt: Str, args: anytype) void {
    if (!@import("builtin").is_test) std.debug.print(fmt ++ "\n", args);
}

fn lessThan(_: void, lhs: Str, rhs: Str) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn loadIndex(arena: Allocator, io: Io, dir: Io.Dir, tracked: Str) !Index {
    var files: std.ArrayList(Str) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".json")) continue;
        if (entry.kind != .file and (try dir.statFile(io, entry.name, .{})).kind != .file) continue;
        try files.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort(Str, files.items, {}, lessThan);
    try validateNames(arena, files.items, tracked);

    var out = Io.Writer.Allocating.init(arena);
    try out.writer.writeAll(
        \\// Generated by scripts/oracle/generate_cassette_index.zig. Do not edit.
        \\pub const files = [_]struct { name: []const u8, data: []const u8 }{
        \\
    );
    var ids: std.StringHashMapUnmanaged(Str) = .empty;
    for (files.items) |name| {
        const data = try dir.readFileAlloc(io, name, arena, .unlimited);
        const item = std.json.parseFromSliceLeaky(struct { case: std.json.Value = .null }, arena, data, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            diagnostic("{s}: invalid cassette JSON ({t})", .{ name, err });
            return error.InvalidCassetteJson;
        };
        if (item.case != .string or item.case.string.len == 0) {
            diagnostic("{s}: invalid cassette case ID", .{name});
            return error.InvalidCaseId;
        }
        const id = item.case.string;
        const entry = try ids.getOrPut(arena, id);
        if (entry.found_existing) {
            diagnostic("duplicate cassette case ID '{s}': {s} and {s}", .{ id, entry.value_ptr.*, name });
            return error.DuplicateCaseId;
        }
        entry.value_ptr.* = name;
        try out.writer.print("    .{{ .name = \"{s}\", .data = @embedFile(\"../data/oracle/{s}\") }},\n", .{ name, name });
    }
    try out.writer.writeAll("};\n");
    return .{ .contents = out.written(), .count = files.items.len };
}

const testing = std.testing;

test "detect case collisions on disk and aliases visible only to Git" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.FilenameCollision, validateNames(a, &.{ "append_A.json", "append_a.json" }, ""));
    try testing.expectError(error.FilenameCollision, validateNames(a, &.{"append_a.json"}, "oracle/append_A.json\x00oracle/append_a.json\x00"));
    try testing.expectError(error.NonPortableFilename, validateNames(a, &.{}, "oracle/open_O.json\x00"));
}

test "filenames use lowercase ASCII and start with a letter or digit" {
    try testing.expect(portable("2_open_upper_o.json"));
    for ([_]Str{ "open_O.json", "open.JSON", "_foo.json", ".json", "a-b.json", "é.json" }) |name| {
        try testing.expect(!portable(name));
    }
}

test "embed sorted filenames once and keep case-sensitive IDs distinct" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "append_upper_a.json", .data = "{\"case\":\"append_A\"}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "append_a.json", .data = "{\"case\":\"append_a\"}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "README.md", .data = "ignored" });
    const index = try loadIndex(arena.allocator(), testing.io, tmp.dir, "oracle/append_a.json\x00oracle/README.md\x00");
    try testing.expectEqual(2, index.count);
    try testing.expectEqualStrings(
        \\// Generated by scripts/oracle/generate_cassette_index.zig. Do not edit.
        \\pub const files = [_]struct { name: []const u8, data: []const u8 }{
        \\    .{ .name = "append_a.json", .data = @embedFile("../data/oracle/append_a.json") },
        \\    .{ .name = "append_upper_a.json", .data = @embedFile("../data/oracle/append_upper_a.json") },
        \\};
        \\
    , index.contents);
}

test "reject malformed JSON, invalid IDs and duplicate IDs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.json", .data = "{\"case\":\"same\"}" });
    for ([_]struct { data: Str, err: anyerror }{
        .{ .data = "{", .err = error.InvalidCassetteJson },
        .{ .data = "{}", .err = error.InvalidCaseId },
        .{ .data = "{\"case\":\"\"}", .err = error.InvalidCaseId },
        .{ .data = "{\"case\":[65]}", .err = error.InvalidCaseId },
        .{ .data = "{\"case\":\"same\"}", .err = error.DuplicateCaseId },
    }) |item| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.json", .data = item.data });
        try testing.expectError(item.err, loadIndex(arena.allocator(), testing.io, tmp.dir, ""));
    }
}

test "check rejects missing and stale indexes and accepts CRLF checkouts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "index.zig";
    try testing.expect(!try indexMatches(arena.allocator(), testing.io, tmp.dir, path, "index\n"));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "index\r\n" });
    try testing.expect(!try indexMatches(arena.allocator(), testing.io, tmp.dir, path, "other\n"));
    try testing.expect(try indexMatches(arena.allocator(), testing.io, tmp.dir, path, "index\n"));
}
