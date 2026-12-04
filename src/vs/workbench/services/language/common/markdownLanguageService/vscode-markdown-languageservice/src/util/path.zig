// Port of `vscode-markdown-languageservice/src/util/path.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const uri_mod = @import("uri.zig");
const URI = uri_mod.URI;
const Position = @import("../types/position.zig").Position;
const Range = @import("../types/range.zig").Range;
const Schemes = uri_mod.Schemes;

pub fn isSameResource(a: URI, b: URI) bool {
    return URI.equals(a, b);
}

pub fn isParentDir(arena: Allocator, parent: URI, maybeChild: URI) bool {
    return uri_mod.isParentDir(arena, parent, maybeChild);
}

pub fn computeRelativePath(arena: Allocator, from_doc: URI, to_doc: URI, prefer_dot_slash: bool) !?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(from_doc.scheme, to_doc.scheme) or
        !uri_mod.authoritiesEql(from_doc.authority, to_doc.authority) or
        std.ascii.eqlIgnoreCase(from_doc.scheme, Schemes.untitled))
    {
        return null;
    }
    if (uri_mod.hasWindowsDrive(from_doc.path)) |from_drive| {
        if (uri_mod.hasWindowsDrive(to_doc.path)) |to_drive| {
            if (from_drive != to_drive) return null;
        }
    }
    const root_dir = try uri_mod.dirname(arena, from_doc);
    var new_link = try uri_mod.posixRelative(arena, root_dir.path, to_doc.path);
    if (std.mem.eql(u8, new_link, ".")) new_link = "";
    if (prefer_dot_slash and
        !std.mem.eql(u8, new_link, "..") and
        !std.mem.startsWith(u8, new_link, "../") and
        !std.mem.startsWith(u8, new_link, "..\\"))
    {
        new_link = try std.fmt.allocPrint(arena, "./{s}", .{new_link});
    }
    return new_link;
}

/// Check if `path` looks like it points to `target`, tolerating a missing
/// Markdown extension on `path`. Zero-allocation comparison.
pub fn looksLikePathToResource(arena: Allocator, configuration: *const LsConfiguration, path_uri: URI, target: URI) bool {
    _ = arena;
    if (!uri_mod.schemesEql(path_uri.scheme, target.scheme)) return false;
    if (!uri_mod.authoritiesEql(path_uri.authority, target.authority)) return false;
    if (uri_mod.pathsEql(path_uri.path, target.path)) return true;
    for (config_mod.markdownFileExtensions(configuration)) |extension| {
        if (target.path.len == path_uri.path.len + 1 + extension.len and
            uri_mod.pathsEql(target.path[0..path_uri.path.len], path_uri.path) and
            target.path[path_uri.path.len] == '.' and
            std.ascii.eqlIgnoreCase(target.path[path_uri.path.len + 1 ..], extension))
        {
            return true;
        }
    }
    return false;
}

pub fn looksLikeMarkdownUri(configuration: *const LsConfiguration, resolved_href_path: URI) bool {
    return config_mod.looksLikeMarkdownExtension(configuration, uri_mod.extname(resolved_href_path));
}

pub fn looksLikeMarkdownFilePath(configuration: *const LsConfiguration, file_name: []const u8) bool {
    const base = uri_mod.basename(file_name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    // `path.extname` treats a leading dot as a dotfile, not an extension.
    if (dot == 0) return false;
    return config_mod.looksLikeMarkdownExtension(configuration, base[dot..]);
}

/// Parse `#73`, `#L73,84`, `#73-83`, `#L73,84-L83,52` into a zero-based range.
pub fn parseLocationInfoFromFragment(fragment: []const u8) ?Range {
    var text = fragment;
    if (text.len > 0 and (text[0] == 'L' or text[0] == 'l')) text = text[1..];
    var end_line: ?usize = null;
    var end_col: ?usize = null;

    const dash = std.mem.indexOfScalar(u8, text, '-');
    const start_part = if (dash) |index| text[0..index] else text;
    var rest: ?[]const u8 = null;
    if (dash) |index| rest = text[index + 1 ..];

    const start = parseLineCol(start_part) orelse return null;
    if (rest) |value| {
        var value_text = value;
        if (value_text.len > 0 and (value_text[0] == 'L' or value_text[0] == 'l')) value_text = value_text[1..];
        const end = parseLineCol(value_text) orelse return null;
        end_line = end.line;
        end_col = end.col;
    }
    const start_pos = Position{ .line = start.line, .character = start.col orelse 0 };
    if (end_line) |line| {
        return Range.fromPositions(start_pos, .{ .line = line, .character = end_col orelse 0 });
    }
    return Range.fromPositions(start_pos, start_pos);
}

const LineCol = struct { line: usize, col: ?usize };

fn parseLineCol(text: []const u8) ?LineCol {
    if (text.len == 0) return null;
    const comma = std.mem.indexOfScalar(u8, text, ',');
    const line_text = if (comma) |index| text[0..index] else text;
    if (line_text.len == 0) return null;
    for (line_text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const line = std.fmt.parseInt(usize, line_text, 10) catch return null;
    if (line == 0) return null;
    var col: ?usize = null;
    if (comma) |index| {
        const col_text = text[index + 1 ..];
        if (col_text.len == 0) return null;
        for (col_text) |byte| if (!std.ascii.isDigit(byte)) return null;
        const parsed = std.fmt.parseInt(usize, col_text, 10) catch return null;
        if (parsed == 0) return null;
        col = parsed - 1;
    }
    return .{ .line = line - 1, .col = col };
}

const testing = @import("std").testing;

test "path: location fragments" {
    const range = parseLocationInfoFromFragment("L12,3-L14,5").?;
    try testing.expectEqual(@as(usize, 11), range.start.line);
    try testing.expectEqual(@as(usize, 2), range.start.character);
    try testing.expectEqual(@as(usize, 13), range.end.line);
    try testing.expectEqual(@as(usize, 4), range.end.character);
    try testing.expect(parseLocationInfoFromFragment("nope") == null);
}
