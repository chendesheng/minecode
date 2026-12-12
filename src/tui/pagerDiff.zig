// Terminal adaptation for Git's pager protocol. Only a standalone, complete
// unified patch can be represented by the workbench comparison editors.
// A patch names objects, not necessarily HEAD, the current index or disk.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = std.ArrayList(u8);

pub const Comparison = struct {
    original_path: []const u8,
    modified_path: []const u8,
    original: []const u8,
    modified: []const u8,
};

const Hunk = struct {
    header: []const u8,
    before: usize,
    after: usize,
    original: []const u8,
    modified: []const u8,
};

const Range = struct {
    offset: usize,
    count: usize,

    fn parse(field: []const u8, sign: u8) !Range {
        if (field.len < 2 or field[0] != sign) return error.InvalidPatch;
        var nums = std.mem.splitScalar(u8, field[1..], ',');
        const start = try std.fmt.parseUnsigned(usize, nums.first(), 10);
        const count = if (nums.next()) |n| try std.fmt.parseUnsigned(usize, n, 10) else 1;
        if (nums.next() != null or (start == 0 and count != 0)) return error.InvalidPatch;
        return .{ .offset = if (count == 0) start else start - 1, .count = count };
    }
};

const Lines = std.mem.SplitIterator(u8, .scalar);

fn hunk(a: Allocator, header: []const u8, lines: *Lines) !Hunk {
    var fields = std.mem.tokenizeScalar(u8, header, ' ');
    _ = fields.next();
    const left = try Range.parse(fields.next() orelse return error.InvalidPatch, '-');
    const right = try Range.parse(fields.next() orelse return error.InvalidPatch, '+');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidPatch, "@@")) return error.InvalidPatch;
    var old = left.count;
    var new = right.count;
    var lhs: Buffer = .empty;
    var rhs: Buffer = .empty;
    while (old > 0 or new > 0) {
        const line = lines.next() orelse return error.InvalidPatch;
        if (line.len == 0 or std.mem.indexOfScalar(u8, " +-", line[0]) == null) return error.InvalidPatch;
        // Git emits a separate, localized marker after a line without EOL.
        const no_eol = std.mem.startsWith(u8, lines.rest(), "\\ ");
        if (no_eol) _ = lines.next();
        if (line[0] != '+') {
            if (old == 0) return error.InvalidPatch;
            old -= 1;
            try lhs.appendSlice(a, line[1..]);
            if (!no_eol) try lhs.append(a, '\n');
        }
        if (line[0] != '-') {
            if (new == 0) return error.InvalidPatch;
            new -= 1;
            try rhs.appendSlice(a, line[1..]);
            if (!no_eol) try rhs.append(a, '\n');
        }
    }
    return .{ .header = header, .before = left.offset, .after = right.offset, .original = lhs.items, .modified = rhs.items };
}

// Decode Git's core.quotePath representation. Paths are labels and virtual
// URI components only. They never become filesystem reads or Git arguments.
fn fileName(a: Allocator, raw: []const u8) ![]const u8 {
    const field = std.mem.sliceTo(raw, '\t');
    if (field.len == 0) return error.InvalidPatch;
    if (field[0] != '"') return field;
    var name: Buffer = .empty;
    var i: usize = 1;
    while (i < field.len) : (i += 1) {
        switch (field[i]) {
            '"' => {
                if (i != field.len - 1 or !std.unicode.utf8ValidateSlice(name.items)) return error.InvalidPatch;
                return name.items;
            },
            '\\' => {
                i += 1;
                if (i == field.len) return error.InvalidPatch;
                switch (field[i]) {
                    '\\', '"' => try name.append(a, field[i]),
                    '0'...'3' => {
                        if (i + 3 > field.len) return error.InvalidPatch;
                        const byte = try std.fmt.parseUnsigned(u8, field[i..][0..3], 8);
                        if (byte < 32 or byte == 127) return error.InvalidPatch;
                        try name.append(a, byte);
                        i += 2;
                    },
                    else => return error.InvalidPatch,
                }
            },
            else => try name.append(a, field[i]),
        }
    }
    return error.InvalidPatch;
}

fn localBlob(a: Allocator, io: Io, id: []const u8) !?[]const u8 {
    if (id.len < 4 or id.len > 64 or std.mem.allEqual(u8, id, '0')) return null;
    for (id) |byte| if (!std.ascii.isHex(byte)) return null;
    const result = std.process.run(a, io, .{
        .argv = &.{ "git", "--no-pager", "--no-lazy-fetch", "--no-replace-objects", "cat-file", "blob", id },
        .stdout_limit = .unlimited,
    }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return null,
    };
    if (result.term != .exited or result.term.exited != 0) return null;
    if (!std.unicode.utf8ValidateSlice(result.stdout) or std.mem.indexOfScalar(u8, result.stdout, 0) != null) return null;
    if (std.mem.indexOf(u8, result.stdout, "\r\n") != null) return try std.mem.replaceOwned(u8, a, result.stdout, "\r\n", "\n");
    return result.stdout;
}

fn apply(a: Allocator, original: []const u8, changes: []const Hunk) ![]const u8 {
    var modified: Buffer = .empty;
    var rest = original;
    var line: usize = 0;
    for (changes) |change| {
        if (line > change.before) return error.InvalidPatch;
        while (line < change.before) : (line += 1) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.InvalidPatch;
            try modified.appendSlice(a, rest[0 .. end + 1]);
            rest = rest[end + 1 ..];
        }
        if (!std.mem.startsWith(u8, rest, change.original)) return error.InvalidPatch;
        rest = rest[change.original.len..];
        line += std.mem.countScalar(u8, change.original, '\n');
        try modified.appendSlice(a, change.modified);
    }
    try modified.appendSlice(a, rest);
    return modified.items;
}

fn parseFile(a: Allocator, io: ?Io, section: []const u8) !Comparison {
    var lines = std.mem.splitScalar(u8, section, '\n');
    if (!std.mem.startsWith(u8, lines.first(), "diff --git ")) return error.InvalidPatch;
    var id: []const u8 = "";
    var old: ?[]const u8 = null;
    var new: ?[]const u8 = null;
    var changes: std.ArrayList(Hunk) = .empty;
    var before: usize = 0;
    var after: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 and lines.rest().len == 0) break;
        if (std.mem.startsWith(u8, line, "@@ ")) {
            if (old == null or new == null) return error.InvalidPatch;
            const change = try hunk(a, line, &lines);
            if (change.before < before or change.after < after or change.before - before != change.after - after) return error.InvalidPatch;
            before = change.before +| std.mem.countScalar(u8, change.original, '\n');
            after = change.after +| std.mem.countScalar(u8, change.modified, '\n');
            try changes.append(a, change);
        } else if (changes.items.len != 0) {
            return error.InvalidPatch;
        } else if (std.mem.startsWith(u8, line, "index ")) {
            id = std.mem.sliceTo(line[6..], '.');
        } else if (std.mem.startsWith(u8, line, "--- ")) {
            old = try fileName(a, line[4..]);
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            new = try fileName(a, line[4..]);
        } else {
            for ([_][]const u8{ "new file mode ", "deleted file mode ", "similarity index ", "rename from ", "rename to ", "copy from ", "copy to " }) |prefix| {
                if (std.mem.startsWith(u8, line, prefix)) break;
            } else return error.InvalidPatch;
        }
    }
    if (changes.items.len == 0) return error.InvalidPatch;
    var left = old.?;
    var right = new.?;
    const added = std.mem.eql(u8, left, "/dev/null");
    const deleted = std.mem.eql(u8, right, "/dev/null");
    if ((added or std.mem.startsWith(u8, left, "a/")) and (deleted or std.mem.startsWith(u8, right, "b/"))) {
        if (!added) left = left[2..];
        if (!deleted) right = right[2..];
    }
    if (added) left = right;
    if (deleted) right = left;
    if (left.len == 0 or right.len == 0) return error.InvalidPatch;
    const base = if (added) "" else if (io) |worker| try localBlob(a, worker, id) else null;
    if (base) |original| {
        const modified = try apply(a, original, changes.items);
        return .{ .original_path = left, .modified_path = right, .original = original, .modified = modified };
    }
    // A patch from another repository may lack its base. Keep hunk headings
    // as shared separators instead of inventing the omitted lines.
    var lhs: Buffer = .empty;
    var rhs: Buffer = .empty;
    for (changes.items) |change| {
        if (changes.items.len > 1 or change.before != 0) {
            try lhs.appendSlice(a, change.header);
            try lhs.append(a, '\n');
            try rhs.appendSlice(a, change.header);
            try rhs.append(a, '\n');
        }
        try lhs.appendSlice(a, change.original);
        try rhs.appendSlice(a, change.modified);
    }
    return .{ .original_path = left, .modified_path = right, .original = lhs.items, .modified = rhs.items };
}

/// All allocations belong to the caller's temporary arena. Reject the whole
/// stream if any section would lose information, so text remains available.
pub fn parse(a: Allocator, io: ?Io, patch: []const u8) ![]const Comparison {
    var files: std.ArrayList(Comparison) = .empty;
    var rest = patch;
    while (rest.len > 0) {
        const end = if (std.mem.indexOf(u8, rest, "\ndiff --git ")) |i| i + 1 else rest.len;
        try files.append(a, try parseFile(a, io, rest[0..end]));
        rest = rest[end..];
    }
    return files.items;
}

test "app: pager applies zero-context hunks to the original object without guessing the working file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.splitScalar(u8, "+insert\n-old\n+new\n\\ No newline at end of file\n", '\n');
    const changes = [_]Hunk{
        try hunk(a, "@@ -1,0 +2 @@", &lines),
        try hunk(a, "@@ -3 +4 @@ surrounding function", &lines),
    };
    try std.testing.expectEqualStrings("first\ninsert\nbetween\nnew", try apply(a, "first\nbetween\nold\n", &changes));
    try std.testing.expectError(error.InvalidPatch, apply(a, "first\nbetween\nother\n", &changes));
}

test "app: pager parses Git labels, context, additions, deletions and missing final newlines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const patch =
        \\diff --git a/name b/name
        \\new file mode 100644
        \\--- /dev/null
        \\+++ "b/\346\235\261.txt"
        \\@@ -0,0 +1 @@
        \\+hello
        \\\ No newline at end of file
        \\diff --git a/x y b/x y
        \\deleted file mode 100644
        \\--- a/x y
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-removed
        \\diff --git a/z b/z
        \\--- a/z
        \\+++ b/z
        \\@@ -2,2 +2,2 @@ title
        \\ same
        \\-old
        \\+new
        \\
    ;
    const files = try parse(arena.allocator(), null, patch);
    try std.testing.expectEqual(3, files.len);
    try std.testing.expectEqualStrings("東.txt", files[0].modified_path);
    try std.testing.expectEqualStrings("", files[0].original);
    try std.testing.expectEqualStrings("hello", files[0].modified);
    try std.testing.expectEqualStrings("x y", files[1].original_path);
    try std.testing.expectEqualStrings("removed\n", files[1].original);
    try std.testing.expectEqualStrings("", files[1].modified);
    try std.testing.expectEqualStrings("@@ -2,2 +2,2 @@ title\nsame\nold\n", files[2].original);
    try std.testing.expectEqualStrings("@@ -2,2 +2,2 @@ title\nsame\nnew\n", files[2].modified);
}

test "app: pager leaves mixed, binary and incomplete output intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const valid = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n";
    for ([_][]const u8{
        "commit subject\n" ++ valid,
        valid ++ "diff --git a/y b/y\nBinary files a/y and b/y differ\n",
        valid ++ "trailing notes\n",
        valid ++ "@@ -3 +3 @@\n-incomplete\n",
        valid ++ "diff --git a/y b/z\nrename from y\nrename to z\n",
    }) |patch| try std.testing.expectError(error.InvalidPatch, parse(arena.allocator(), null, patch));
}
