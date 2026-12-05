// Native URI value for the Markdown language service.
//
// Upstream uses `vscode-uri`'s immutable `URI` class. This port keeps the same
// component model but borrows its strings from a caller-provided arena. The
// editor's model resources use `std.Uri`; `fromStd` and the workspace adapter
// are the only conversion points.

const std = @import("std");
const Allocator = std.mem.Allocator;
const std_uri = @import("../../../../../../../../base/common/stdUri.zig");

pub const URI = struct {
    scheme: []const u8 = "",
    authority: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    fragment: []const u8 = "",

    pub fn isEmpty(self: URI) bool {
        return self.scheme.len == 0 and self.authority.len == 0 and self.path.len == 0 and
            self.query.len == 0 and self.fragment.len == 0;
    }

    pub fn deinit(self: URI, allocator: Allocator) void {
        if (self.scheme.len > 0) allocator.free(self.scheme);
        if (self.authority.len > 0) allocator.free(self.authority);
        if (self.path.len > 0) allocator.free(self.path);
        if (self.query.len > 0) allocator.free(self.query);
        if (self.fragment.len > 0) allocator.free(self.fragment);
    }

    pub fn toString(self: URI, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        if (self.scheme.len > 0) {
            try out.appendSlice(arena, self.scheme);
            try out.append(arena, ':');
        }
        if (self.authority.len > 0 or std.ascii.eqlIgnoreCase(self.scheme, "file")) {
            try out.appendSlice(arena, "//");
            try out.appendSlice(arena, self.authority);
        }
        try out.appendSlice(arena, self.path);
        if (self.query.len > 0) {
            try out.append(arena, '?');
            try out.appendSlice(arena, self.query);
        }
        if (self.fragment.len > 0) {
            try out.append(arena, '#');
            try out.appendSlice(arena, self.fragment);
        }
        return out.toOwnedSlice(arena);
    }

    /// Stable resource identity without a fragment. Used for maps/indexes.
    /// Lowercases scheme, host, and Windows drive letter so `file:///C:/a` and
    /// `file:///c:/a` share one key.
    pub fn resourceKey(self: URI, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        if (self.scheme.len > 0) {
            for (self.scheme) |byte| try out.append(arena, std.ascii.toLower(byte));
            try out.append(arena, ':');
        }
        if (self.authority.len > 0 or std.ascii.eqlIgnoreCase(self.scheme, "file")) {
            try out.appendSlice(arena, "//");
            const at = std.mem.indexOfScalar(u8, self.authority, '@');
            if (at) |index| {
                try out.appendSlice(arena, self.authority[0 .. index + 1]);
                for (self.authority[index + 1 ..]) |byte| try out.append(arena, std.ascii.toLower(byte));
            } else {
                for (self.authority) |byte| try out.append(arena, std.ascii.toLower(byte));
            }
        }
        const path_start = out.items.len;
        try out.appendSlice(arena, self.path);
        if (!std.ascii.eqlIgnoreCase(self.scheme, "http") and !std.ascii.eqlIgnoreCase(self.scheme, "https")) {
            normalizeDriveLetterInPlace(out.items[path_start..]);
        }
        if (self.query.len > 0) {
            try out.append(arena, '?');
            try out.appendSlice(arena, self.query);
        }
        return out.toOwnedSlice(arena);
    }

    pub fn withFragment(self: URI, fragment: []const u8) URI {
        var copy = self;
        copy.fragment = fragment;
        return copy;
    }

    pub fn withoutFragment(self: URI) URI {
        var copy = self;
        copy.fragment = "";
        return copy;
    }

    pub fn withPath(self: URI, path: []const u8) URI {
        var copy = self;
        copy.path = path;
        return copy;
    }

    pub fn equals(a: URI, b: URI) bool {
        return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and
            authoritiesEql(a.authority, b.authority) and
            pathsEql(a.path, b.path) and
            std.mem.eql(u8, a.query, b.query) and
            std.mem.eql(u8, a.fragment, b.fragment);
    }
};

fn normalizeDriveLetterInPlace(path: []u8) void {
    const drive_index: usize = if (path.len > 0 and path[0] == '/') 1 else 0;
    if (path.len > drive_index + 1 and std.ascii.isAlphabetic(path[drive_index]) and path[drive_index + 1] == ':') {
        path[drive_index] = std.ascii.toLower(path[drive_index]);
    }
}

pub fn authoritiesEql(a: []const u8, b: []const u8) bool {
    const a_at = std.mem.indexOfScalar(u8, a, '@');
    const b_at = std.mem.indexOfScalar(u8, b, '@');
    if (a_at != null or b_at != null) {
        if (a_at == null or b_at == null) return false;
        if (!std.mem.eql(u8, a[0..a_at.?], b[0..b_at.?])) return false;
        return std.ascii.eqlIgnoreCase(a[a_at.? + 1 ..], b[b_at.? + 1 ..]);
    }
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn pathsEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (std.mem.eql(u8, a, b)) return true;
    const drive_index: usize = if (a.len > 0 and a[0] == '/' and b[0] == '/') 1 else 0;
    if (a.len > drive_index + 1 and
        std.ascii.isAlphabetic(a[drive_index]) and a[drive_index + 1] == ':' and
        std.ascii.isAlphabetic(b[drive_index]) and b[drive_index + 1] == ':')
    {
        return std.ascii.toLower(a[drive_index]) == std.ascii.toLower(b[drive_index]) and
            std.mem.eql(u8, a[drive_index + 1 ..], b[drive_index + 1 ..]);
    }
    return false;
}

pub fn hasWindowsDrive(path: []const u8) ?u8 {
    const drive_index: usize = if (path.len > 0 and path[0] == '/') 1 else 0;
    if (path.len > drive_index + 1 and std.ascii.isAlphabetic(path[drive_index]) and path[drive_index + 1] == ':') {
        return std.ascii.toLower(path[drive_index]);
    }
    return null;
}

pub const Schemes = struct {
    pub const file = "file";
    pub const untitled = "untitled";
    pub const vscode_resource = "vscode-resource";
};

pub fn schemesEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn parse(arena: Allocator, text: []const u8) !URI {
    var rest = text;
    var fragment: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '#')) |index| {
        fragment = rest[index + 1 ..];
        rest = rest[0..index];
    }
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '?')) |index| {
        query = rest[index + 1 ..];
        rest = rest[0..index];
    }

    var scheme: []const u8 = "";
    var authority: []const u8 = "";
    if (schemeEnd(rest)) |colon| {
        scheme = rest[0..colon];
        rest = rest[colon + 1 ..];
    }
    if (std.mem.startsWith(u8, rest, "//")) {
        const after = rest[2..];
        const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
        authority = after[0..slash];
        rest = after[slash..];
    }
    const scheme_copy = try arena.dupe(u8, scheme);
    errdefer arena.free(scheme_copy);
    const authority_copy = try arena.dupe(u8, authority);
    errdefer arena.free(authority_copy);
    const path_copy = try arena.dupe(u8, rest);
    errdefer arena.free(path_copy);
    const query_copy = try arena.dupe(u8, query);
    errdefer arena.free(query_copy);
    const fragment_copy = try arena.dupe(u8, fragment);
    return .{
        .scheme = scheme_copy,
        .authority = authority_copy,
        .path = path_copy,
        .query = query_copy,
        .fragment = fragment_copy,
    };
}

fn schemeEnd(text: []const u8) ?usize {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    if (colon == 0 or !std.ascii.isAlphabetic(text[0])) return null;
    for (text[1..colon]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return null;
    }
    return colon;
}

pub fn fromStd(arena: Allocator, uri: std.Uri) !URI {
    var temporary = std.heap.ArenaAllocator.init(arena);
    defer temporary.deinit();
    const temp = temporary.allocator();
    const raw_authority = try std_uri.authority(uri, temp);
    const raw_path = try std_uri.path(uri, temp);
    var normalized_authority = raw_authority;
    var normalized_path = raw_path;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "file") and raw_authority.len == 0) {
        if (std.mem.startsWith(u8, raw_path, "\\\\")) {
            const rest = raw_path[2..];
            const sep = std.mem.indexOfAny(u8, rest, "/\\") orelse rest.len;
            normalized_authority = rest[0..sep];
            var buf: std.ArrayList(u8) = .empty;
            for (rest[sep..]) |byte| try buf.append(temp, if (byte == '\\') '/' else byte);
            if (buf.items.len == 0) try buf.append(temp, '/');
            normalized_path = buf.items;
        } else if (raw_path.len >= 2 and std.ascii.isAlphabetic(raw_path[0]) and raw_path[1] == ':') {
            var buf: std.ArrayList(u8) = .empty;
            try buf.append(temp, '/');
            for (raw_path) |byte| try buf.append(temp, if (byte == '\\') '/' else byte);
            normalized_path = buf.items;
        }
    }
    const scheme_copy = try arena.dupe(u8, uri.scheme);
    errdefer arena.free(scheme_copy);
    const authority_copy = try arena.dupe(u8, normalized_authority);
    errdefer arena.free(authority_copy);
    const path_copy = try arena.dupe(u8, normalized_path);
    errdefer arena.free(path_copy);
    const query_copy = try arena.dupe(u8, try std_uri.query(uri, temp));
    errdefer arena.free(query_copy);
    const fragment_copy = try arena.dupe(u8, try std_uri.fragment(uri, temp));
    return .{
        .scheme = scheme_copy,
        .authority = authority_copy,
        .path = path_copy,
        .query = query_copy,
        .fragment = fragment_copy,
    };
}

/// Decoded URI path in POSIX spelling, used by portable link resolution.
/// Percent escapes are decoded exactly once.
pub fn fsPath(arena: Allocator, uri: URI) ![]const u8 {
    if (std.mem.indexOfScalar(u8, uri.path, '%') == null) {
        return arena.dupe(u8, uri.path);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.ensureTotalCapacity(arena, uri.path.len);
    var index: usize = 0;
    while (index < uri.path.len) {
        if (uri.path[index] == '%' and index + 2 < uri.path.len) {
            const high = std.fmt.charToDigit(uri.path[index + 1], 16) catch 255;
            const low = std.fmt.charToDigit(uri.path[index + 2], 16) catch 255;
            if (high != 255 and low != 255) {
                try out.append(arena, @intCast(high * 16 + low));
                index += 3;
                continue;
            }
        }
        try out.append(arena, uri.path[index]);
        index += 1;
    }
    return out.toOwnedSlice(arena);
}

/// Native filesystem path for the server's disk adapter. Keep slash-based
/// URI paths inside the language service and convert only at the I/O boundary.
pub fn nativeFsPath(allocator: Allocator, uri: URI) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const decoded = try std_uri.fsPath(.{
        .scheme = uri.scheme,
        .host = .{ .percent_encoded = uri.authority },
        .path = .{ .percent_encoded = uri.path },
    }, arena);
    return allocator.dupe(u8, decoded);
}

pub fn dirname(arena: Allocator, uri: URI) !URI {
    return uri.withPath(try posixDirname(arena, uri.path));
}

pub fn extname(uri: URI) []const u8 {
    const base = basename(uri.path);
    if (base.len == 0) return "";
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    return base[dot..];
}

pub fn basename(path: []const u8) []const u8 {
    if (path.len == 0) return "";
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    const slash = std.mem.lastIndexOfScalar(u8, path[0..end], '/');
    return if (slash) |index| path[index + 1 .. end] else path[0..end];
}

pub fn posixDirname(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0) return arena.dupe(u8, ".");
    if (std.mem.eql(u8, path, "/")) return arena.dupe(u8, "/");
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    const slash = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse return arena.dupe(u8, ".");
    if (slash == 0) return arena.dupe(u8, "/");
    return arena.dupe(u8, path[0..slash]);
}

/// `path.posix.join` over URI paths with `.`/`..` normalization.
pub fn joinPath(arena: Allocator, base: URI, value_in: []const u8) !URI {
    var value = value_in;
    if (value.len > 0 and value[0] == '/') {
        while (value.len > 0 and value[0] == '/') value = value[1..];
    }
    const absolute = if (base.path.len > 0) base.path[0] == '/' else true;
    const normalized = try normalizeJoinedPosix(arena, absolute, base.path, value);
    return base.withPath(normalized);
}

pub fn normalizePosix(arena: Allocator, path: []const u8) ![]const u8 {
    const absolute = path.len > 0 and path[0] == '/';
    return normalizeJoinedPosix(arena, absolute, path, "");
}

fn normalizeJoinedPosix(arena: Allocator, absolute: bool, first: []const u8, second: []const u8) ![]const u8 {
    var stack_parts: [64][]const u8 = undefined;
    var stack_len: usize = 0;
    var heap_parts: ?std.ArrayListUnmanaged([]const u8) = null;
    defer if (heap_parts) |*hp| hp.deinit(arena);

    const sources = [_][]const u8{ first, second };
    for (sources) |src| {
        if (src.len == 0) continue;
        var iterator = std.mem.splitScalar(u8, src, '/');
        while (iterator.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (heap_parts) |*hp| {
                    if (hp.items.len > 0 and !std.mem.eql(u8, hp.items[hp.items.len - 1], "..")) {
                        _ = hp.pop();
                    } else if (!absolute) {
                        try hp.append(arena, "..");
                    }
                } else {
                    if (stack_len > 0 and !std.mem.eql(u8, stack_parts[stack_len - 1], "..")) {
                        stack_len -= 1;
                    } else if (!absolute) {
                        if (stack_len < stack_parts.len) {
                            stack_parts[stack_len] = "..";
                            stack_len += 1;
                        } else {
                            var hp: std.ArrayListUnmanaged([]const u8) = .empty;
                            try hp.ensureTotalCapacity(arena, stack_len + 16);
                            hp.appendSliceAssumeCapacity(stack_parts[0..stack_len]);
                            hp.appendAssumeCapacity("..");
                            heap_parts = hp;
                        }
                    }
                }
                continue;
            }
            if (heap_parts) |*hp| {
                try hp.append(arena, part);
            } else if (stack_len < stack_parts.len) {
                stack_parts[stack_len] = part;
                stack_len += 1;
            } else {
                var hp: std.ArrayListUnmanaged([]const u8) = .empty;
                try hp.ensureTotalCapacity(arena, stack_len + 16);
                hp.appendSliceAssumeCapacity(stack_parts[0..stack_len]);
                hp.appendAssumeCapacity(part);
                heap_parts = hp;
            }
        }
    }

    const parts: []const []const u8 = if (heap_parts) |hp| hp.items else stack_parts[0..stack_len];
    if (parts.len == 0) {
        return arena.dupe(u8, if (absolute) "/" else ".");
    }
    var total_len: usize = if (absolute) 1 else 0;
    for (parts, 0..) |part, index| {
        if (index > 0) total_len += 1;
        total_len += part.len;
    }
    const out = try arena.alloc(u8, total_len);
    var pos: usize = 0;
    if (absolute) {
        out[pos] = '/';
        pos += 1;
    }
    for (parts, 0..) |part, index| {
        if (index > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos .. pos + part.len], part);
        pos += part.len;
    }
    return out;
}

/// `path.posix.relative`.
pub fn posixRelative(arena: Allocator, from: []const u8, to: []const u8) ![]const u8 {
    const from_abs = from.len > 0 and from[0] == '/';
    const to_abs = to.len > 0 and to[0] == '/';
    if (from_abs != to_abs) return arena.dupe(u8, to);
    var from_parts: std.ArrayList([]const u8) = .empty;
    defer from_parts.deinit(arena);
    var to_parts: std.ArrayList([]const u8) = .empty;
    defer to_parts.deinit(arena);
    try collectPathParts(arena, &from_parts, from, from_abs);
    try collectPathParts(arena, &to_parts, to, to_abs);
    var common: usize = 0;
    while (common < from_parts.items.len and common < to_parts.items.len and
        pathSegmentEql(common, from_parts.items[common], to_parts.items[common])) : (common += 1)
    {}
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var index = common;
    while (index < from_parts.items.len) : (index += 1) {
        if (out.items.len > 0) try out.append(arena, '/');
        try out.appendSlice(arena, "..");
    }
    index = common;
    while (index < to_parts.items.len) : (index += 1) {
        if (out.items.len > 0) try out.append(arena, '/');
        try out.appendSlice(arena, to_parts.items[index]);
    }
    if (out.items.len == 0) try out.append(arena, '.');
    return out.toOwnedSlice(arena);
}

fn pathSegmentEql(segment_index: usize, a: []const u8, b: []const u8) bool {
    if (segment_index == 0 and a.len == 2 and b.len == 2 and a[1] == ':' and b[1] == ':' and
        std.ascii.isAlphabetic(a[0]) and std.ascii.isAlphabetic(b[0]))
    {
        return std.ascii.toLower(a[0]) == std.ascii.toLower(b[0]);
    }
    return std.mem.eql(u8, a, b);
}

fn collectPathParts(allocator: std.mem.Allocator, parts: *std.ArrayList([]const u8), path: []const u8, absolute: bool) !void {
    var iterator = std.mem.splitScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!absolute) {
                try parts.append(allocator, "..");
            }
            continue;
        }
        try parts.append(allocator, part);
    }
}

/// `isParentDir`: same scheme/authority and a strict descendant path under
/// `parent`. Mirrors upstream `util/path.ts`: equal paths and mismatched
/// absolute/relative paths return `false`, and filenames starting with `..`
/// (e.g. `..foo.md`) inside `parent` return `true`.
pub fn isParentDir(arena: Allocator, parent: URI, child: URI) bool {
    if (!std.ascii.eqlIgnoreCase(parent.scheme, child.scheme)) return false;
    if (!authoritiesEql(parent.authority, child.authority)) return false;
    const relative = posixRelative(arena, parent.path, child.path) catch return false;
    if (relative.len == 0 or std.mem.eql(u8, relative, ".")) return false;
    if (relative[0] == '/') return false;
    if (std.mem.eql(u8, relative, "..") or std.mem.startsWith(u8, relative, "../")) return false;
    return true;
}

const testing = @import("std").testing;

test "uri: native filesystem path decodes drives, UNC, and escapes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const drive = try parse(arena, "file:///C:/repo/a%20b%2520.md");
    const native = try nativeFsPath(arena, drive);
    if (@import("builtin").os.tag == .windows) {
        try testing.expectEqualStrings("C:\\repo\\a b%20.md", native);
        const unc = try parse(arena, "file://server/share/a%20b.md");
        try testing.expectEqualStrings("\\\\server\\share\\a b.md", try nativeFsPath(arena, unc));
    } else {
        try testing.expectEqualStrings("/C:/repo/a b%20.md", native);
    }
}

test "uri: parse, join, relative and dirname" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try parse(arena, "file:///root/docs/readme.md#intro");
    try testing.expectEqualStrings("file", doc.scheme);
    try testing.expectEqualStrings("/root/docs/readme.md", doc.path);
    try testing.expectEqualStrings("intro", doc.fragment);
    const joined = try joinPath(arena, try dirname(arena, doc), "../guide/./a.md");
    try testing.expectEqualStrings("/root/guide/a.md", joined.path);
    try testing.expectEqualStrings("/root/docs", try posixDirname(arena, doc.path));
    try testing.expectEqualStrings("../guide/a.md", try posixRelative(arena, "/root/docs", "/root/guide/a.md"));
    try testing.expect(isParentDir(arena, try parse(arena, "file:///root"), doc));
}

test "uri: normalizePosix preserves relative parent segments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `path.posix.normalize` keeps a leading `..` on a relative path and drops
    // it only when the input is absolute.
    try testing.expectEqualStrings("../images/a.png", try normalizePosix(arena, "../images/./a.png"));
    try testing.expectEqualStrings("../../a.png", try normalizePosix(arena, "../../a.png"));
    try testing.expectEqualStrings("/images/a.png", try normalizePosix(arena, "/../images/a.png"));
    try testing.expectEqualStrings("a/b", try normalizePosix(arena, "a/./b/"));
}
