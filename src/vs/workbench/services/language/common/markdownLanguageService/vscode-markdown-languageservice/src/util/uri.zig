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
        var out = std.array_list.Managed(u8).init(arena);
        if (self.scheme.len > 0) {
            try out.appendSlice(self.scheme);
            try out.append(':');
        }
        if (self.authority.len > 0 or std.mem.eql(u8, self.scheme, "file")) {
            try out.appendSlice("//");
            try out.appendSlice(self.authority);
        }
        try out.appendSlice(self.path);
        if (self.query.len > 0) {
            try out.append('?');
            try out.appendSlice(self.query);
        }
        if (self.fragment.len > 0) {
            try out.append('#');
            try out.appendSlice(self.fragment);
        }
        return out.toOwnedSlice();
    }

    /// Stable resource identity without a fragment. Used for maps/indexes.
    pub fn resourceKey(self: URI, arena: Allocator) ![]const u8 {
        var copy = self;
        copy.fragment = "";
        return copy.toString(arena);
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
            std.mem.eql(u8, a.authority, b.authority) and
            std.mem.eql(u8, a.path, b.path) and
            std.mem.eql(u8, a.query, b.query) and
            std.mem.eql(u8, a.fragment, b.fragment);
    }
};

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
    return .{
        .scheme = try arena.dupe(u8, scheme),
        .authority = try arena.dupe(u8, authority),
        .path = try arena.dupe(u8, rest),
        .query = try arena.dupe(u8, query),
        .fragment = try arena.dupe(u8, fragment),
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
    return .{
        .scheme = try arena.dupe(u8, uri.scheme),
        .authority = try arena.dupe(u8, try std_uri.authority(uri, temp)),
        .path = try arena.dupe(u8, try std_uri.path(uri, temp)),
        .query = try arena.dupe(u8, try std_uri.query(uri, temp)),
        .fragment = try arena.dupe(u8, try std_uri.fragment(uri, temp)),
    };
}

/// Decoded URI path in POSIX spelling, used by portable link resolution.
/// Percent escapes are decoded exactly once.
pub fn fsPath(arena: Allocator, uri: URI) ![]const u8 {
    var out = std.array_list.Managed(u8).init(arena);
    var index: usize = 0;
    while (index < uri.path.len) {
        if (uri.path[index] == '%' and index + 2 < uri.path.len) {
            const high = std.fmt.charToDigit(uri.path[index + 1], 16) catch 255;
            const low = std.fmt.charToDigit(uri.path[index + 2], 16) catch 255;
            if (high != 255 and low != 255) {
                try out.append(@intCast(high * 16 + low));
                index += 3;
                continue;
            }
        }
        try out.append(uri.path[index]);
        index += 1;
    }
    return out.toOwnedSlice();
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
    var combined = std.array_list.Managed(u8).init(arena);
    if (base.path.len > 0) try combined.appendSlice(base.path);
    if (combined.items.len == 0 or combined.items[combined.items.len - 1] != '/') try combined.append('/');
    if (value.len > 0 and value[0] == '/') {
        while (value.len > 0 and value[0] == '/') value = value[1..];
    }
    try combined.appendSlice(value);
    const normalized = try normalizePosix(arena, combined.items);
    return base.withPath(normalized);
}

pub fn normalizePosix(arena: Allocator, path: []const u8) ![]const u8 {
    const absolute = path.len > 0 and path[0] == '/';
    var parts = std.array_list.Managed([]const u8).init(arena);
    var iterator = std.mem.splitScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            // `path.posix.normalize` preserves leading `..` segments on a
            // relative path and only drops them when resolving an absolute
            // path. Relative link destinations depend on the prefix.
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!absolute) {
                try parts.append("..");
            }
            continue;
        }
        try parts.append(part);
    }
    var out = std.array_list.Managed(u8).init(arena);
    if (absolute) try out.append('/');
    for (parts.items, 0..) |part, index| {
        if (index > 0) try out.append('/');
        try out.appendSlice(part);
    }
    if (out.items.len == 0) try out.append(if (absolute) '/' else '.');
    return out.toOwnedSlice();
}

/// `path.posix.relative`.
pub fn posixRelative(arena: Allocator, from: []const u8, to: []const u8) ![]const u8 {
    const from_abs = from.len > 0 and from[0] == '/';
    const to_abs = to.len > 0 and to[0] == '/';
    if (from_abs != to_abs) return arena.dupe(u8, to);
    var from_parts = std.array_list.Managed([]const u8).init(arena);
    var to_parts = std.array_list.Managed([]const u8).init(arena);
    collectPathParts(&from_parts, from);
    collectPathParts(&to_parts, to);
    var common: usize = 0;
    while (common < from_parts.items.len and common < to_parts.items.len and
        std.mem.eql(u8, from_parts.items[common], to_parts.items[common])) : (common += 1)
    {}
    var out = std.array_list.Managed(u8).init(arena);
    var index = common;
    while (index < from_parts.items.len) : (index += 1) {
        if (out.items.len > 0) try out.append('/');
        try out.appendSlice("..");
    }
    index = common;
    while (index < to_parts.items.len) : (index += 1) {
        if (out.items.len > 0) try out.append('/');
        try out.appendSlice(to_parts.items[index]);
    }
    if (out.items.len == 0) try out.append('.');
    return out.toOwnedSlice();
}

fn collectPathParts(parts: *std.array_list.Managed([]const u8), path: []const u8) void {
    var iterator = std.mem.splitScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        parts.append(part) catch return;
    }
}

/// `isParentDir`: same scheme/authority and a path prefix that ends at a
/// directory separator.
pub fn isParentDir(arena: Allocator, parent: URI, child: URI) bool {
    if (!std.ascii.eqlIgnoreCase(parent.scheme, child.scheme)) return false;
    if (!std.mem.eql(u8, parent.authority, child.authority)) return false;
    const relative = posixRelative(arena, parent.path, child.path) catch return false;
    return !std.mem.startsWith(u8, relative, "..");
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
