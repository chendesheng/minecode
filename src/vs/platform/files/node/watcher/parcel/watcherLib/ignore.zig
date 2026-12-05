// Port of `src/Glob.hh`/`Glob.cc` and the ignore handling from `Watcher` in
// `@parcel/watcher` v2.5.6 (external package).
//
// Upstream compiles `ignore` globs with picomatch and matches them against the
// path relative to the watched root. The terminal uses the repository's glob
// matcher instead. Non-glob entries are resolved to absolute paths and matched
// as prefixes, like upstream `ignorePaths`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const glob = @import("../../../../../../base/common/glob.zig");
const files = @import("../../../../common/files.zig");

pub const Ignore = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    ignore_case: bool,
    directories: ?glob.Expression = null,
    paths: []const []const u8,
    expression: ?glob.Expression,

    pub fn init(allocator: Allocator, root: []const u8, patterns: []const []const u8) !Ignore {
        return initWithCase(allocator, root, patterns, @import("builtin").os.tag != .linux);
    }

    pub fn initWithCase(allocator: Allocator, root: []const u8, patterns: []const []const u8, ignore_case: bool) !Ignore {
        var self = Ignore{
            .ignore_case = ignore_case,
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .paths = &.{},
            .expression = null,
        };
        errdefer self.arena.deinit();

        const arena = self.arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        var sources = std.array_list.Managed(glob.Source).init(arena);

        var directories = std.array_list.Managed(glob.Source).init(arena);
        const common = @import("../../../../common/watcher.zig");
        for (patterns) |pattern| {
            if (isGlob(pattern)) {
                try sources.append(common.normalizeWatcherPattern(root, .{ .string = pattern }));
                if (std.mem.endsWith(u8, pattern, "/**")) {
                    try directories.append(common.normalizeWatcherPattern(root, .{ .string = pattern[0 .. pattern.len - 3] }));
                }
            } else {
                const resolved = if (std.fs.path.isAbsolute(pattern))
                    try arena.dupe(u8, pattern)
                else
                    try std.fs.path.join(arena, &.{ root, pattern });
                try paths.append(arena, resolved);
            }
        }

        const options: glob.Options = .{ .ignore_case = ignore_case };
        if (directories.items.len != 0) self.directories = try glob.Expression.initSources(arena, directories.items, options);
        self.paths = try paths.toOwnedSlice(arena);
        if (sources.items.len > 0) {
            self.expression = try glob.Expression.initSources(arena, sources.items, options);
        }
        return self;
    }

    pub fn deinit(self: *Ignore) void {
        self.arena.deinit();
    }

    pub fn isDirectoryIgnored(self: *const Ignore, path: []const u8) bool {
        return self.isIgnored(path) or (if (self.directories) |expr| expr.matches(path) else false);
    }

    pub fn isIgnored(self: *const Ignore, path: []const u8) bool {
        for (self.paths) |ignored| {
            if (if (self.ignore_case) std.ascii.eqlIgnoreCase(path, ignored) else std.mem.eql(u8, path, ignored)) return true;
            if (files.isParent(path, ignored, self.ignore_case)) return true;
        }
        if (self.expression) |expression| {
            if (expression.matches(path)) return true;
        }
        return false;
    }
};

pub fn isGlob(value: []const u8) bool {
    for (value) |ch| {
        switch (ch) {
            '*', '?', '[', ']', '{', '}' => return true,
            else => {},
        }
    }
    return false;
}

test "Ignore: paths and globs" {
    if (std.fs.path.sep != '/') return;
    var ignore = try Ignore.init(std.testing.allocator, "/root", &.{ "build", "**/node_modules/**" });
    defer ignore.deinit();
    try std.testing.expect(ignore.isIgnored("/root/build"));
    try std.testing.expect(ignore.isIgnored("/root/build/out"));
    try std.testing.expect(ignore.isIgnored("/root/pkg/node_modules/x"));
    try std.testing.expect(!ignore.isIgnored("/root/src/main.zig"));
}

test "Ignore handles absolute globs, case folding and excluded directory roots" {
    const root = if (std.fs.path.sep == '/') "/root" else "C:\\root";
    var ignore = try Ignore.initWithCase(std.testing.allocator, root, &.{ "BUILD", root ++ "/foo/*.js", "**/node_modules/**" }, true);
    defer ignore.deinit();
    try std.testing.expect(ignore.isIgnored(root ++ "/build"));
    try std.testing.expect(ignore.isIgnored(root ++ "/foo/INDEX.JS"));
    try std.testing.expect(ignore.isDirectoryIgnored(root ++ "/packages/NODE_MODULES"));
    try std.testing.expect(!ignore.isDirectoryIgnored(root ++ "/packages/node_modules_extra"));
}
