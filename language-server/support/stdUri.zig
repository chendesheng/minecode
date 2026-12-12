// Shared std.Uri adaptation of src/vs/base/common/uri.ts.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Raw authority (host) component. User/password/port are deliberately not
/// part of the authority used for matching; the editor only deals with local
/// resources in this port.
pub fn authority(uri: std.Uri, arena: Allocator) ![]const u8 {
    if (uri.host) |host| return try host.toRawMaybeAlloc(arena);
    return "";
}

/// Decoded filesystem path, as upstream `URI.fsPath` would expose it.
/// The result may point into `arena`; it must not be freed by the caller.
pub fn fsPath(uri: std.Uri, arena: Allocator) ![]const u8 {
    const raw = try uri.path.toRawMaybeAlloc(arena);
    if (!std.mem.eql(u8, uri.scheme, "file") or builtin.os.tag != .windows) return raw;

    // `URI.fsPath` strips the leading slash before a drive letter and uses
    // native separators. Model URIs store the native path already, while a URI
    // parsed from text carries `/C:/...`; both spellings must map back to the
    // same filesystem path.
    const host = try authority(uri, arena);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    if (host.len > 0) {
        try out.appendSlice(arena, "\\\\");
        try out.appendSlice(arena, host);
    }
    var body = raw;
    if (body.len > 0 and body[0] == '/') {
        if (body.len >= 3 and body[2] == ':' and std.ascii.isAlphabetic(body[1])) {
            body = body[1..];
        }
    }
    for (body) |byte| try out.append(arena, if (byte == '/') '\\' else byte);
    return try out.toOwnedSlice(arena);
}

pub fn path(uri: std.Uri, arena: Allocator) ![]const u8 {
    return try uri.path.toRawMaybeAlloc(arena);
}

pub fn query(uri: std.Uri, arena: Allocator) ![]const u8 {
    if (uri.query) |query_component| return try query_component.toRawMaybeAlloc(arena);
    return "";
}

pub fn fragment(uri: std.Uri, arena: Allocator) ![]const u8 {
    if (uri.fragment) |fragment_component| return try fragment_component.toRawMaybeAlloc(arena);
    return "";
}

/// Serializes a model URI without mistaking a native drive path for the
/// authority component. File models use native paths, while serialized URIs
/// use slash-separated absolute paths and percent-encoded components.
pub fn encodedResource(allocator: Allocator, uri: std.Uri) ![]u8 {
    if (!std.mem.eql(u8, uri.scheme, "file")) return std.fmt.allocPrint(allocator, "{f}", .{uri});
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const canonical = try fileUriComponents(scratch.allocator(), uri, .serialized);
    return std.fmt.allocPrint(allocator, "{f}", .{canonical});
}

/// URI.file preserves the drive spelling in its path component. URI.toString
/// lowercases the drive when writing that component to a serialized URI.
pub fn fileUriComponents(a: Allocator, uri: std.Uri, form: enum { components, serialized }) !std.Uri {
    const raw = try path(uri, a);
    var normalized: std.ArrayList(u8) = .empty;
    var host = try authority(uri, a);
    if (raw.len >= 2 and raw[0] == '\\' and raw[1] == '\\' and host.len == 0) {
        const rest = raw[2..];
        const separator = std.mem.indexOfAny(u8, rest, "/\\") orelse rest.len;
        host = rest[0..separator];
        for (rest[separator..]) |byte| try normalized.append(a, if (byte == '\\') '/' else byte);
        if (normalized.items.len == 0) try normalized.append(a, '/');
    } else {
        if (raw.len == 0 or raw[0] != '/') try normalized.append(a, '/');
        for (raw) |byte| try normalized.append(a, if (raw.len > 0 and raw[0] != '/' and byte == '\\') '/' else byte);
    }
    if (form == .serialized) normalizeDriveLetter(normalized.items);
    return .{
        .scheme = uri.scheme,
        .host = .{ .raw = host },
        .path = .{ .raw = normalized.items },
        .query = if (uri.query != null) .{ .raw = try query(uri, a) } else null,
        .fragment = if (uri.fragment != null) .{ .raw = try fragment(uri, a) } else null,
    };
}

pub fn normalizeDriveLetter(raw_path: []u8) void {
    const body = if (std.mem.startsWith(u8, raw_path, "/")) raw_path[1..] else raw_path;
    if (body.len >= 2 and body[1] == ':' and std.ascii.isUpper(body[0])) {
        body[0] = std.ascii.toLower(body[0]);
    }
}
