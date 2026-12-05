// Native URI adapter for the built-in Markdown extension port.
//
// The extension sources use `vscode.Uri` (the `vscode-uri` package). The
// native Markdown language service already carries that component model in
// `vscode-markdown-languageservice/src/util/uri.zig`; this module re-exports it
// and adds the two formatting helpers the extension needs:
//
// - `formatEncoded` mirrors `URI.toString()` (the encoded form used when a
//   resolved target is shown or passed to the host);
// - `format` mirrors `URI.toString(true)` (the raw form used when inserting a
//   pasted link into a document, so `%20` is preserved).
//
// Percent-encoding follows VS Code's `encodeURIComponentFast`: unreserved
// characters plus `!'()*` stay literal, `/` is allowed in paths only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const native = @import("../../../../vs/workbench/services/language/common/markdownLanguageService/vscode-markdown-languageservice/src/util/uri.zig");

pub const URI = native.URI;
pub const parse = native.parse;
pub const fromStd = native.fromStd;
pub const dirname = native.dirname;
pub const basename = native.basename;
pub const extname = native.extname;
pub const posixDirname = native.posixDirname;
pub const normalizePosix = native.normalizePosix;
pub const posixRelative = native.posixRelative;
pub const joinPath = native.joinPath;
pub const fsPath = native.fsPath;
pub const nativeFsPath = native.nativeFsPath;

pub const Schemes = struct {
    pub const http = "http";
    pub const https = "https";
    pub const file = "file";
    pub const untitled = "untitled";
    pub const mailto = "mailto";
};

pub fn schemesEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// `path.extname` over a plain path (the native helper expects a URI).
pub fn pathExtname(path: []const u8) []const u8 {
    const base = basename(path);
    if (base.len == 0) return "";
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    return base[dot..];
}

/// Removes one trailing separator, matching `path.replace(/\/$/, '')`.
pub fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len > 1 and path[path.len - 1] == '/') return path[0 .. path.len - 1];
    if (path.len == 1 and path[0] == '/') return "";
    return path;
}

/// `Utils.resolvePath`: absolute paths replace the path on the same
/// scheme/authority; relative paths resolve against the URI directory.
pub fn resolvePath(arena: Allocator, uri: URI, path: []const u8) !URI {
    // `path.posix.resolve(uri.path, path)`: an absolute path resets to the
    // scheme/authority root, a relative path joins onto the given base.
    if (path.len > 0 and path[0] == '/') {
        return uri.withPath(try normalizePosix(arena, path));
    }
    return joinPath(arena, uri, path);
}

fn appendEncoded(
    list_allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    allow_slash: bool,
) !void {
    const digits = "0123456789ABCDEF";
    for (text) |ch| {
        const unreserved = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or
            ch == '.' or ch == '~' or ch == '!' or ch == '\'' or ch == '(' or ch == ')' or ch == '*';
        if (unreserved or (allow_slash and ch == '/')) {
            try out.append(list_allocator, ch);
        } else {
            try out.append(list_allocator, '%');
            try out.append(list_allocator, digits[ch >> 4]);
            try out.append(list_allocator, digits[ch & 0xF]);
        }
    }
}

fn appendAuthority(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), authority: []const u8) !void {
    const digits = "0123456789ABCDEF";
    const at_index = std.mem.indexOfScalar(u8, authority, '@');
    for (authority, 0..) |raw, idx| {
        // Only lowercase the host portion (after any `userinfo@`), matching `URI.toString`.
        const ch = if (at_index != null and idx <= at_index.?) raw else std.ascii.toLower(raw);
        const allowed = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or
            ch == '.' or ch == '~' or ch == '!' or ch == '\'' or ch == '(' or
            ch == ')' or ch == '*' or ch == '[' or ch == ']' or ch == ':' or ch == '@';
        if (allowed) {
            try out.append(list_allocator, ch);
        } else {
            try out.append(list_allocator, '%');
            try out.append(list_allocator, digits[ch >> 4]);
            try out.append(list_allocator, digits[ch & 0xF]);
        }
    }
}

fn formatUri(arena: Allocator, uri: URI, encoded: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    if (uri.scheme.len > 0) {
        try out.appendSlice(arena, uri.scheme);
        try out.append(arena, ':');
    }
    if (uri.authority.len > 0 or std.mem.eql(u8, uri.scheme, Schemes.file)) {
        try out.appendSlice(arena, "//");
        if (uri.authority.len > 0) {
            if (encoded) try appendAuthority(arena, &out, uri.authority) else try out.appendSlice(arena, uri.authority);
        }
    }
    if (encoded) try appendEncoded(arena, &out, uri.path, true) else try out.appendSlice(arena, uri.path);
    if (uri.query.len > 0) {
        try out.append(arena, '?');
        if (encoded) try appendEncoded(arena, &out, uri.query, false) else try out.appendSlice(arena, uri.query);
    }
    if (uri.fragment.len > 0) {
        try out.append(arena, '#');
        if (encoded) try appendEncoded(arena, &out, uri.fragment, false) else try out.appendSlice(arena, uri.fragment);
    }
    return out.toOwnedSlice(arena);
}

/// `uri.toString()`.
pub fn formatEncoded(arena: Allocator, uri: URI) ![]const u8 {
    return formatUri(arena, uri, true);
}

/// `uri.toString(true)` (`skipEncoding`).
pub fn format(arena: Allocator, uri: URI) ![]const u8 {
    return formatUri(arena, uri, false);
}

const testing = std.testing;

test "uri adapter: encoded and raw formatting" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const session = try parse(arena, "agent-host-session://copilotcli/session-id?chat=chat-id");
    try testing.expectEqualStrings(
        "agent-host-session://copilotcli/session-id?chat%3Dchat-id",
        try formatEncoded(arena, session),
    );

    const raw = try parse(arena, "https://www.microsoft.com/%20");
    try testing.expectEqualStrings("https://www.microsoft.com/%20", try format(arena, raw));
    try testing.expectEqualStrings("https://www.microsoft.com/%2520", try formatEncoded(arena, raw));
}

test "uri adapter: resolvePath" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try parse(arena, "test://projects/project/sub/readme.md");
    const dir = try dirname(arena, doc);
    try testing.expectEqualStrings("/project/sub/img.png", (try resolvePath(arena, dir, "img.png")).path);
    try testing.expectEqualStrings("/project/img.png", (try resolvePath(arena, dir, "../img.png")).path);
    try testing.expectEqualStrings("/images/a.png", (try resolvePath(arena, doc, "/images/a.png")).path);
}
