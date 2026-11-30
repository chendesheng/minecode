// Schema URI helpers matching `vscode-uri` 3.2.0 semantics over `std.Uri` / `stdUri.zig`.
//
// Handles `normalizeId` (http://json-schema.org/ -> https://, trailing `#`
// stripping, drive letter normalization), `normalizeResourceForMatching`,
// `resolveRelativePath` (RFC 3986 / `vscode-uri` Utils.resolvePath),
// `fileUriToFsPath`, and `toDisplayString`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const std_uri = @import("../../../../../../../base/common/stdUri.zig");

const http_prefix = "http://json-schema.org/";
const https_prefix = "https://json-schema.org/";

pub fn hasScheme(uri: []const u8) bool {
    if (uri.len < 2 or !std.ascii.isAlphabetic(uri[0])) return false;
    var i: usize = 1;
    while (i < uri.len) : (i += 1) {
        const ch = uri[i];
        if (ch == ':') return true;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return false;
}

pub fn hasSchemeWithSlash(uri: []const u8) bool {
    if (uri.len < 3 or !std.ascii.isAlphabetic(uri[0])) return false;
    var i: usize = 1;
    while (i < uri.len) : (i += 1) {
        const ch = uri[i];
        if (ch == ':') {
            return i + 1 < uri.len and uri[i + 1] == '/';
        }
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return false;
}

pub fn schemeOf(uri: []const u8) []const u8 {
    if (uri.len < 2 or !std.ascii.isAlphabetic(uri[0])) return "";
    var i: usize = 1;
    while (i < uri.len) : (i += 1) {
        const ch = uri[i];
        if (ch == ':') return uri[0..i];
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return "";
    }
    return "";
}

/// Port of `normalizeId` in `jsonParser.ts`:
/// - Upgrades `http://json-schema.org/` to `https://json-schema.org/`
/// - Removes empty trailing `#`
/// - Normalizes Windows drive-letter capitalization for non-http(s) URIs
/// - Preserves decoded characters like `URI.parse(id).toString(true)`
pub fn normalizeId(allocator: Allocator, id_in: []const u8) ![]u8 {
    var upgraded_buf: ?[]u8 = null;
    defer if (upgraded_buf) |b| allocator.free(b);
    var id = id_in;
    if (std.mem.startsWith(u8, id, http_prefix)) {
        upgraded_buf = try std.mem.concat(allocator, u8, &.{ https_prefix, id[http_prefix.len..] });
        id = upgraded_buf.?;
    }
    // Strip empty trailing '#'
    if (id.len > 0 and id[id.len - 1] == '#') {
        id = id[0 .. id.len - 1];
    }

    const parsed = std.Uri.parse(id) catch return allocator.dupe(u8, id);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scheme = parsed.scheme;
    const raw_host = if (parsed.host) |h| try h.toRawMaybeAlloc(a) else "";
    const raw_path = try parsed.path.toRawMaybeAlloc(a);
    const raw_query = if (parsed.query) |q| try q.toRawMaybeAlloc(a) else "";
    const raw_fragment = if (parsed.fragment) |f| try f.toRawMaybeAlloc(a) else "";

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, scheme);
    try out.append(allocator, ':');
    const is_file = std.mem.eql(u8, scheme, "file");
    if (parsed.host != null or is_file) {
        try out.appendSlice(allocator, "//");
        if (parsed.user) |u| {
            try out.appendSlice(allocator, try u.toRawMaybeAlloc(a));
            if (parsed.password) |p| {
                try out.append(allocator, ':');
                try out.appendSlice(allocator, try p.toRawMaybeAlloc(a));
            }
            try out.append(allocator, '@');
        }
        try out.appendSlice(allocator, raw_host);
        if (parsed.port) |port| {
            var pbuf: [16]u8 = undefined;
            const pstr = std.fmt.bufPrint(&pbuf, ":{d}", .{port}) catch unreachable;
            try out.appendSlice(allocator, pstr);
        }
    }
    const path_start = out.items.len;
    try out.appendSlice(allocator, raw_path);

    // Normalize drive letter case for non-http(s) URIs (matching vscode-uri).
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
        const path_slice = out.items[path_start..];
        if (path_slice.len >= 3 and path_slice[0] == '/' and std.ascii.isAlphabetic(path_slice[1]) and path_slice[2] == ':') {
            path_slice[1] = std.ascii.toLower(path_slice[1]);
        }
    }
    if (raw_query.len > 0) {
        try out.append(allocator, '?');
        try out.appendSlice(allocator, raw_query);
    }
    if (raw_fragment.len > 0) {
        try out.append(allocator, '#');
        try out.appendSlice(allocator, raw_fragment);
    }
    return out.toOwnedSlice(allocator);
}

/// Port of `normalizeResourceForMatching` in `jsonSchemaService.ts`:
/// strips query and fragment, normalizes drive capitalization.
pub fn normalizeResourceForMatching(allocator: Allocator, resource: []const u8) ![]u8 {
    var trimmed = resource;
    if (std.mem.indexOfAny(u8, trimmed, "?#")) |idx| {
        trimmed = trimmed[0..idx];
    }
    const parsed = std.Uri.parse(trimmed) catch return allocator.dupe(u8, trimmed);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scheme = parsed.scheme;
    const raw_host = if (parsed.host) |h| try h.toRawMaybeAlloc(a) else "";
    const raw_path = try parsed.path.toRawMaybeAlloc(a);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, scheme);
    try out.append(allocator, ':');
    if (parsed.host != null or std.mem.eql(u8, scheme, "file")) {
        try out.appendSlice(allocator, "//");
        try out.appendSlice(allocator, raw_host);
        if (parsed.port) |port| {
            var pbuf: [16]u8 = undefined;
            const pstr = std.fmt.bufPrint(&pbuf, ":{d}", .{port}) catch unreachable;
            try out.appendSlice(allocator, pstr);
        }
    }
    const path_start = out.items.len;
    try out.appendSlice(allocator, raw_path);
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
        const path_slice = out.items[path_start..];
        if (path_slice.len >= 3 and path_slice[0] == '/' and std.ascii.isAlphabetic(path_slice[1]) and path_slice[2] == ':') {
            path_slice[1] = std.ascii.toLower(path_slice[1]);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// RFC 3986 / `url.resolve` / `vscode-uri` relative URI resolution.
pub fn resolveRelativePath(allocator: Allocator, relative_path: []const u8, base_resource: []const u8) Allocator.Error![]u8 {
    if (relative_path.len == 0) return allocator.dupe(u8, base_resource);
    if (hasScheme(relative_path)) return allocator.dupe(u8, relative_path);

    // Strip query/fragment from base for path computation
    const base_no_frag = if (std.mem.indexOfScalar(u8, base_resource, '#')) |i| base_resource[0..i] else base_resource;
    const base_no_query = if (std.mem.indexOfScalar(u8, base_no_frag, '?')) |i| base_no_frag[0..i] else base_no_frag;

    if (relative_path[0] == '#') {
        return std.mem.concat(allocator, u8, &.{ base_no_frag, relative_path });
    }
    if (relative_path[0] == '?') {
        return std.mem.concat(allocator, u8, &.{ base_no_query, relative_path });
    }

    // Split relative_path into path + suffix (?query#frag)
    const rel_split = std.mem.indexOfAny(u8, relative_path, "?#") orelse relative_path.len;
    const rel_path = relative_path[0..rel_split];
    const rel_suffix = relative_path[rel_split..];

    // Find scheme + authority prefix in base_no_query
    var prefix_end: usize = 0;
    if (std.mem.indexOf(u8, base_no_query, "://")) |scheme_end| {
        const auth_start = scheme_end + 3;
        if (std.mem.indexOfScalarPos(u8, base_no_query, auth_start, '/')) |slash| {
            prefix_end = slash;
        } else {
            prefix_end = base_no_query.len;
        }
    } else if (std.mem.indexOfScalar(u8, base_no_query, ':')) |colon| {
        prefix_end = colon + 1;
    }

    const base_prefix = base_no_query[0..prefix_end];
    const base_path = base_no_query[prefix_end..];

    // Protocol-relative `//host/path`
    if (std.mem.startsWith(u8, relative_path, "//")) {
        if (std.mem.indexOfScalar(u8, base_no_query, ':')) |colon| {
            return std.mem.concat(allocator, u8, &.{ base_no_query[0 .. colon + 1], relative_path });
        }
        return allocator.dupe(u8, relative_path);
    }

    var merged: std.ArrayListUnmanaged(u8) = .empty;
    defer merged.deinit(allocator);

    if (rel_path.len > 0 and rel_path[0] == '/') {
        try merged.appendSlice(allocator, rel_path);
    } else {
        // Take dirname of base_path
        if (std.mem.lastIndexOfScalar(u8, base_path, '/')) |last_slash| {
            try merged.appendSlice(allocator, base_path[0 .. last_slash + 1]);
        } else {
            try merged.append(allocator, '/');
        }
        try merged.appendSlice(allocator, rel_path);
    }

    const normalized_path = try removeDotSegments(allocator, merged.items);
    defer allocator.free(normalized_path);

    return std.mem.concat(allocator, u8, &.{ base_prefix, normalized_path, rel_suffix });
}

fn removeDotSegments(allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    var segments: std.ArrayListUnmanaged([]const u8) = .empty;
    defer segments.deinit(allocator);

    const leading_slash = path.len > 0 and path[0] == '/';
    const trailing_slash = path.len > 1 and path[path.len - 1] == '/';

    var it = std.mem.splitScalar(u8, if (leading_slash) path[1..] else path, '/');
    var last_was_dot = false;
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) {
            last_was_dot = true;
            continue;
        }
        if (std.mem.eql(u8, seg, "..")) {
            last_was_dot = true;
            if (segments.items.len > 0) {
                _ = segments.pop();
            }
            continue;
        }
        last_was_dot = false;
        if (seg.len == 0) continue;
        try segments.append(allocator, seg);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (leading_slash) try out.append(allocator, '/');
    for (segments.items, 0..) |seg, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    if ((trailing_slash or last_was_dot) and (out.items.len == 0 or out.items[out.items.len - 1] != '/')) {
        try out.append(allocator, '/');
    }
    return out.toOwnedSlice(allocator);
}

pub fn percentDecode(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexVal(input[i + 1]);
            const lo = hexVal(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub fn percentEncodeComponent(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (input) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '!' or ch == '~' or ch == '*' or ch == '\'' or ch == '(' or ch == ')') {
            try out.append(allocator, ch);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[ch >> 4]);
            try out.append(allocator, hex[ch & 0xF]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexVal(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    return null;
}

/// Decodes a `file:` URI to a native filesystem path using `std.Uri` / `stdUri.zig`
/// (handles percent-decoding, Windows drive letters, UNC paths, dot segments).
pub fn fileUriToFsPath(allocator: Allocator, uri_str: []const u8) ![]u8 {
    const parsed = try std.Uri.parse(uri_str);
    if (!std.ascii.eqlIgnoreCase(parsed.scheme, "file")) return error.UnsupportedScheme;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const raw_fs = try std_uri.fsPath(parsed, arena.allocator());
    return allocator.dupe(u8, raw_fs);
}

/// Port of `toDisplayString` in `jsonSchemaService.ts`.
pub fn toDisplayString(allocator: Allocator, url: []const u8) ![]u8 {
    const parsed = std.Uri.parse(url) catch return allocator.dupe(u8, url);
    if (std.mem.eql(u8, parsed.scheme, "file")) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const fs = std_uri.fsPath(parsed, arena.allocator()) catch return allocator.dupe(u8, url);
        return allocator.dupe(u8, fs);
    }
    return allocator.dupe(u8, url);
}

/// Converts a local filesystem path to a `file://` URI string.
pub fn filePathToUri(allocator: Allocator, fs_path: []const u8) ![]u8 {
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = fs_path } };
    return std_uri.encodedResource(allocator, uri);
}

pub fn defaultWorkspaceContext() @import("jsonLanguageTypes.zig").WorkspaceContextService {
    const S = struct {
        var dummy: u8 = 0;
        fn resolve(_: *anyopaque, allocator: Allocator, relative_path: []const u8, resource: []const u8) Allocator.Error![]u8 {
            return resolveRelativePath(allocator, relative_path, resource);
        }
    };
    return .{
        .context = &S.dummy,
        .resolveRelativePathFn = S.resolve,
    };
}
