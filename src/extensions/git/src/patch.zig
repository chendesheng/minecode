// Git-owned patch interpretation for Minecode's pager integration. This has
// no upstream equivalent: the pager protocol and snapshot reconstruction are a
// Minecode product behavior, isolated here so it stays usable without a
// running JavaScript extension host. Recognize standalone patches and the
// default medium format of a single git show. For a commit the original stream
// stays open alongside the text comparisons.
// A patch names objects, not necessarily HEAD, the current index or disk.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = std.ArrayList(u8);
const processes = @import("../../../vs/base/node/processes.zig");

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

fn isValidBlobId(id: []const u8) bool {
    if (id.len < 4 or id.len > 64 or std.mem.allEqual(u8, id, '0')) return false;
    for (id) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn writeBatchInput(io: Io, input: Io.File, data: []const u8) !void {
    defer input.close(io);
    try input.writeStreamingAll(io, data);
}

fn runCatFileBatch(a: Allocator, io: Io, stdin_data: []const u8) anyerror!?[]u8 {
    var child = try processes.spawn(io, .{
        .argv = &.{ "git", "--no-pager", "--no-lazy-fetch", "--no-replace-objects", "cat-file", "--batch" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.killAndWait(io);

    var writer = try io.concurrent(writeBatchInput, .{ io, child.stdin.?, stdin_data });
    child.stdin = null;
    defer writer.cancel(io) catch {};

    var multi_buf: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(a, io, multi_buf.toStreams(), &.{child.stdout.?});
    defer reader.deinit();

    while (reader.fill(65536, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try reader.checkAnyError();
    try writer.await(io);
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return null;

    return try reader.toOwnedSlice(0);
}

/// Resolves all unique valid base blob IDs across a multi-file patch in a
/// single `git cat-file --batch` invocation instead of spawning one git process
/// per file. Missing, non-blob, binary, or non-UTF-8 objects are omitted from
/// the returned map so callers fall back to hunk-only rendering.
fn fetchLocalBlobs(a: Allocator, io: Io, ids: []const []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var blobs: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (ids.len == 0) return blobs;

    var stdin_buf: Buffer = .empty;
    for (ids) |id| {
        try stdin_buf.appendSlice(a, id);
        try stdin_buf.append(a, '\n');
    }

    const stdout = (runCatFileBatch(a, io, stdin_buf.items) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return blobs,
    }) orelse return blobs;
    try parseCatFileBatchOutput(a, ids, stdout, &blobs);
    return blobs;
}

fn parseCatFileBatchOutput(
    a: Allocator,
    ids: []const []const u8,
    stdout: []const u8,
    blobs: *std.StringHashMapUnmanaged([]const u8),
) !void {
    var pos: usize = 0;
    for (ids) |id| {
        if (pos >= stdout.len) break;
        const nl = std.mem.indexOfScalarPos(u8, stdout, pos, '\n') orelse break;
        const header = stdout[pos..nl];
        pos = nl + 1;

        var fields = std.mem.splitScalar(u8, header, ' ');
        _ = fields.next() orelse continue; // oid or query
        const kind = fields.next() orelse continue;
        const size_str = fields.next() orelse continue; // "missing", "ambiguous", "submodule" have only 2 fields
        if (fields.next() != null) continue;
        const size = std.fmt.parseUnsigned(usize, size_str, 10) catch continue;
        if (pos + size > stdout.len) break;
        const content = stdout[pos .. pos + size];
        pos += size;
        if (pos < stdout.len and stdout[pos] == '\n') pos += 1;

        if (!std.mem.eql(u8, kind, "blob")) continue;
        if (!std.unicode.utf8ValidateSlice(content) or std.mem.indexOfScalar(u8, content, 0) != null) continue;
        const normalized = if (std.mem.indexOf(u8, content, "\r\n") != null)
            try std.mem.replaceOwned(u8, a, content, "\r\n", "\n")
        else
            content;
        try blobs.put(a, id, normalized);
    }
}

fn apply(a: Allocator, original: []const u8, changes: []const Hunk) ![]const u8 {
    var modified: Buffer = .empty;
    try modified.ensureTotalCapacity(a, original.len);
    var rest = original;
    var line: usize = 0;
    for (changes) |change| {
        if (line > change.before) return error.InvalidPatch;
        if (line < change.before) {
            var pos: usize = 0;
            while (line < change.before) : (line += 1) {
                const end = std.mem.indexOfScalarPos(u8, rest, pos, '\n') orelse return error.InvalidPatch;
                pos = end + 1;
            }
            try modified.appendSlice(a, rest[0..pos]);
            rest = rest[pos..];
        }
        if (!std.mem.startsWith(u8, rest, change.original)) return error.InvalidPatch;
        rest = rest[change.original.len..];
        line += std.mem.countScalar(u8, change.original, '\n');
        try modified.appendSlice(a, change.modified);
    }
    try modified.appendSlice(a, rest);
    return modified.items;
}

const ParsedFile = struct {
    original_path: []const u8,
    modified_path: []const u8,
    added: bool,
    base_id: []const u8,
    changes: []const Hunk,
};

fn parseFileHeaderAndHunks(a: Allocator, section: []const u8) !ParsedFile {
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
    return .{
        .original_path = left,
        .modified_path = right,
        .added = added,
        .base_id = id,
        .changes = changes.items,
    };
}

fn materializeComparison(
    a: Allocator,
    parsed: ParsedFile,
    blobs: *const std.StringHashMapUnmanaged([]const u8),
) !Comparison {
    const base: ?[]const u8 = if (parsed.added) "" else blobs.get(parsed.base_id);
    if (base) |original| {
        const modified = try apply(a, original, parsed.changes);
        return .{ .original_path = parsed.original_path, .modified_path = parsed.modified_path, .original = original, .modified = modified };
    }
    // A patch from another repository may lack its base. Keep hunk headings
    // as shared separators instead of inventing the omitted lines.
    var lhs: Buffer = .empty;
    var rhs: Buffer = .empty;
    for (parsed.changes) |change| {
        if (parsed.changes.len > 1 or change.before != 0) {
            try lhs.appendSlice(a, change.header);
            try lhs.append(a, '\n');
            try rhs.appendSlice(a, change.header);
            try rhs.append(a, '\n');
        }
        try lhs.appendSlice(a, change.original);
        try rhs.appendSlice(a, change.modified);
    }
    return .{ .original_path = parsed.original_path, .modified_path = parsed.modified_path, .original = lhs.items, .modified = rhs.items };
}

pub const Patch = struct {
    pub const Commit = struct {
        label: []const u8,
        preamble: []const u8,
    };
    files: []const Comparison,
    commit: ?Commit,
};

fn commitId(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "commit ")) return null;
    const id = std.mem.sliceTo(line[7..], ' ');
    if (id.len < 4 or id.len > 64) return null;
    for (id) |c| if (!std.ascii.isHex(c)) return null;
    const decoration = line[7 + id.len ..];
    if (decoration.len != 0 and !(std.mem.startsWith(u8, decoration, " (") and decoration[decoration.len - 1] == ')')) return null;
    return id;
}

pub fn isCandidate(first: []const u8) bool {
    return std.mem.startsWith(u8, first, "diff --git ") or commitId(first) != null;
}

// Validate the preamble instead of searching arbitrary log output for a
// patch. In particular a second commit must never be folded into the first.
fn commitLabel(a: Allocator, header: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, header, '\n');
    const id = commitId(lines.first()) orelse return error.InvalidPatch;
    var author = lines.next() orelse return error.InvalidPatch;
    if (std.mem.startsWith(u8, author, "Merge: ")) author = lines.next() orelse return error.InvalidPatch;
    if (!std.mem.startsWith(u8, author, "Author: ") or
        !std.mem.startsWith(u8, lines.next() orelse return error.InvalidPatch, "Date: ") or
        (lines.next() orelse return error.InvalidPatch).len != 0) return error.InvalidPatch;
    var subject: []const u8 = "";
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!std.mem.startsWith(u8, line, "    ")) return error.InvalidPatch;
        if (subject.len == 0) subject = line[4..];
    }
    // Match git.viewCommit's short hash and subject in the multi-diff tab.
    const hash = id[0..@min(7, id.len)];
    return if (subject.len == 0) hash else std.fmt.allocPrint(a, "{s} - {s}", .{ hash, subject });
}

fn pureRename(section: []const u8) bool {
    var lines = std.mem.splitScalar(u8, section, '\n');
    _ = lines.first();
    if (!std.mem.eql(u8, lines.next() orelse return false, "similarity index 100%")) return false;
    for ([_][]const u8{ "rename from ", "rename to " }) |prefix| {
        const line = lines.next() orelse return false;
        if (!std.mem.startsWith(u8, line, prefix) or line.len == prefix.len) return false;
    }
    return lines.rest().len == 0;
}

/// All allocations belong to the caller's temporary arena. Pure renames
/// have no text hunks and remain in the retained git show stream.
pub fn parse(a: Allocator, io: ?Io, patch: []const u8) !Patch {
    var parsed_files: std.ArrayList(ParsedFile) = .empty;
    var rest = patch;
    var commit: ?Patch.Commit = null;
    if (std.mem.startsWith(u8, rest, "commit ")) {
        const end = std.mem.indexOf(u8, rest, "\ndiff --git ") orelse return error.InvalidPatch;
        const preamble = rest[0..end];
        commit = .{ .label = try commitLabel(a, preamble), .preamble = preamble };
        rest = rest[end + 1 ..];
    }
    while (rest.len > 0) {
        const end = if (std.mem.indexOf(u8, rest, "\ndiff --git ")) |i| i + 1 else rest.len;
        const section = rest[0..end];
        if (commit == null or !pureRename(section)) try parsed_files.append(a, try parseFileHeaderAndHunks(a, section));
        rest = rest[end..];
    }

    var blobs: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (io) |worker| {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var unique_ids: std.ArrayList([]const u8) = .empty;
        for (parsed_files.items) |file| {
            if (file.added or !isValidBlobId(file.base_id)) continue;
            const gop = try seen.getOrPut(a, file.base_id);
            if (!gop.found_existing) try unique_ids.append(a, file.base_id);
        }
        if (unique_ids.items.len > 0) {
            blobs = try fetchLocalBlobs(a, worker, unique_ids.items);
        }
    }

    var files = try std.ArrayList(Comparison).initCapacity(a, parsed_files.items.len);
    for (parsed_files.items) |parsed| {
        files.appendAssumeCapacity(try materializeComparison(a, parsed, &blobs));
    }
    return .{ .files = files.items, .commit = commit };
}

test "git patch: applies zero-context hunks to the original object without guessing the working file" {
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

test "git patch: parses Git labels, context, additions, deletions and missing final newlines" {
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
    const result = try parse(arena.allocator(), null, patch);
    try std.testing.expect(result.commit == null);
    const files = result.files;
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

test "git patch: recognizes a single git show with a decorated header and pure renames" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header =
        \\commit aeeaa5717f7ded56fde6641de802f9d1b1e70148 (HEAD -> main)
        \\Author: Example <example@example.org>
        \\Date:   Sat Dec 12 23:26:11 2026 +0800
        \\
        \\    extract packages
        \\
        \\    diff --git a/example b/example
        \\
        \\    Reviewed-by: 東
        \\
        \\
    ;
    const file = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n";
    const moved = "diff --git a/y b/z\nsimilarity index 100%\nrename from y\nrename to z\n";
    const result = try parse(a, null, header ++ moved ++ file ++ moved);
    try std.testing.expectEqualStrings("aeeaa57 - extract packages", result.commit.?.label);
    try std.testing.expectEqualStrings(header[0 .. header.len - 1], result.commit.?.preamble);
    const files = result.files;
    try std.testing.expectEqual(1, files.len);
    try std.testing.expectEqualStrings("x", files[0].modified_path);
    for ([_][]const u8{
        header ++ header ++ file,
        header ++ file ++ header ++ file,
        header ++ file ++ moved ++ "notes\n",
        header ++ file ++ "diff --git a/y b/z\nsimilarity index 100%\nrename from y\n",
        header ++ file ++ "diff --git a/y b/y\nBinary files a/y and b/y differ\n",
        file ++ moved,
    }) |patch| try std.testing.expectError(error.InvalidPatch, parse(a, null, patch));
}

test "git patch: leaves mixed, binary and incomplete output intact" {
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

test "git patch: parses cat-file --batch output with valid, CRLF, binary, non-blob, and missing entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ids = [_][]const u8{ "aaaa111", "bbbb222", "cccc333", "dddd444", "eeee555" };
    const stdout =
        "aaaa111000000000000000000000000000000000 blob 12\nhello\r\nworld\n" ++
        "bbbb222 missing\n" ++
        "cccc333000000000000000000000000000000000 blob 5\nab\x00cd\n" ++
        "dddd444000000000000000000000000000000000 tree 4\n1234\n" ++
        "eeee555000000000000000000000000000000000 blob 6\nplain\n\n";

    var blobs: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseCatFileBatchOutput(a, &ids, stdout, &blobs);
    try std.testing.expectEqual(@as(usize, 2), blobs.count());
    try std.testing.expectEqualStrings("hello\nworld", blobs.get("aaaa111").?);
    try std.testing.expect(blobs.get("bbbb222") == null);
    try std.testing.expect(blobs.get("cccc333") == null);
    try std.testing.expect(blobs.get("dddd444") == null);
    try std.testing.expectEqualStrings("plain\n", blobs.get("eeee555").?);
}
