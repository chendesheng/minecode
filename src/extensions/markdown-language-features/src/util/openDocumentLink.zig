// Port of
// `extensions/markdown-language-features/src/util/openDocumentLink.ts`.
//
// `MdLinkOpener.resolveDocumentLink` and all URI/fragment/position/range
// parsing are portable and live here. Opening the resulting target
// (`vscode.open`, `revealInExplorer`, `vscode.env.openExternal`) and the tab /
// `markdown.links.openLocation` view-column lookup are host concerns; this
// module exposes the resolved target and a pure `OpenRequest` payload for the
// host consumer instead of executing commands.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const schemes = @import("../util/schemes.zig");

pub const TargetKind = enum { file, folder, external };

/// LSP `Position`; kept signed so invalid negative coordinates can be rejected
/// exactly like `getRangeFromPositionOrRange`.
pub const LspPosition = struct {
    line: i64,
    character: i64,
};

pub const LspRange = struct {
    start: LspPosition,
    end: LspPosition,
};

pub const PositionOrRange = union(enum) {
    position: LspPosition,
    range: LspRange,
};

pub const Position = struct {
    line: usize,
    character: usize,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

/// `proto.ResolvedDocumentLinkTarget`.
pub const ResolvedDocumentLinkTarget = struct {
    kind: TargetKind,
    uri: URI,
    position_or_range: ?PositionOrRange = null,
};

pub const ResolveLinkTargetFn = *const fn (
    context: *const anyopaque,
    arena: Allocator,
    link_text: []const u8,
    from_resource: URI,
) anyerror!?ResolvedDocumentLinkTarget;

pub const MdLinkOpener = struct {
    context: *const anyopaque,
    resolve_link_target: ResolveLinkTargetFn,

    pub fn init(context: *const anyopaque, resolve_link_target: ResolveLinkTargetFn) MdLinkOpener {
        return .{ .context = context, .resolve_link_target = resolve_link_target };
    }

    /// Resolves a link without opening it. Absolute non-file URIs bypass the
    /// Markdown language service.
    pub fn resolveDocumentLink(
        self: MdLinkOpener,
        arena: Allocator,
        link_text: []const u8,
        from_resource: URI,
    ) anyerror!?ResolvedDocumentLinkTarget {
        if (try getAbsoluteUri(arena, link_text)) |absolute_uri| {
            if (!std.ascii.eqlIgnoreCase(absolute_uri.scheme, schemes.Schemes.file)) {
                return .{ .kind = .external, .uri = absolute_uri };
            }
        }
        return self.resolve_link_target(self.context, arena, link_text, from_resource);
    }
};

/// `getRangeFromPositionOrRange`.
pub fn getRangeFromPositionOrRange(position_or_range: ?PositionOrRange) ?Range {
    const value = position_or_range orelse return null;
    const lsp_range = switch (value) {
        .position => |position| LspRange{ .start = position, .end = position },
        .range => |range| range,
    };
    if (!isValidPosition(lsp_range.start) or !isValidPosition(lsp_range.end)) return null;
    return .{
        .start = .{ .line = @intCast(lsp_range.start.line), .character = @intCast(lsp_range.start.character) },
        .end = .{ .line = @intCast(lsp_range.end.line), .character = @intCast(lsp_range.end.character) },
    };
}

fn isValidPosition(position: LspPosition) bool {
    return position.line >= 0 and position.character >= 0;
}

/// `getAbsoluteUri`: parses URI-like absolute links while leaving Windows
/// drive paths unresolved.
pub fn getAbsoluteUri(arena: Allocator, link_text: []const u8) !?URI {
    if (isWindowsDrivePath(link_text)) return null;
    if (!hasUriScheme(link_text)) return null;
    return try uri_mod.parse(arena, link_text);
}

fn isWindowsDrivePath(text: []const u8) bool {
    if (text.len < 3) return false;
    if (!std.ascii.isAlphabetic(text[0]) or text[1] != ':') return false;
    return text[2] == '\\' or text[2] == '/';
}

fn hasUriScheme(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    var index: usize = 1;
    while (index < text.len) : (index += 1) {
        const ch = text[index];
        if (ch == ':') return true;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return false;
}

/// `getSelectionFromLocationFragment`.
pub fn getSelectionFromLocationFragment(fragment: []const u8) ?Range {
    var text = fragment;
    if (text.len > 0 and (text[0] == 'L' or text[0] == 'l')) text = text[1..];

    var index: usize = 0;
    const start_line = parseDigits(text, &index) orelse return null;
    if (start_line == 0) return null;

    var start_column: ?usize = null;
    if (index < text.len and text[index] == ',') {
        index += 1;
        start_column = parseDigits(text, &index) orelse return null;
    }

    var end_line: ?usize = null;
    var end_column: ?usize = null;
    if (index < text.len and text[index] == '-') {
        index += 1;
        if (index < text.len and (text[index] == 'L' or text[index] == 'l')) index += 1;
        const parsed_end_line = parseDigits(text, &index) orelse return null;
        if (parsed_end_line == 0) return null;
        if (index < text.len and text[index] == ',') {
            index += 1;
            end_column = parseDigits(text, &index) orelse return null;
        }
        end_line = parsed_end_line;
    }
    if (index != text.len) return null;

    var normalized_start_line = start_line;
    var normalized_start_column = start_column orelse 1;
    var normalized_end_line = end_line;
    var normalized_end_column = end_column orelse 1;

    if (normalized_end_line) |candidate_end_line| {
        if (candidate_end_line < normalized_start_line or
            (candidate_end_line == normalized_start_line and normalized_end_column < normalized_start_column))
        {
            const temporary_line = normalized_start_line;
            const temporary_column = normalized_start_column;
            normalized_start_line = candidate_end_line;
            normalized_start_column = normalized_end_column;
            normalized_end_line = temporary_line;
            normalized_end_column = temporary_column;
        }
    }

    const start = Position{
        .line = normalized_start_line - 1,
        .character = if (normalized_start_column > 0) normalized_start_column - 1 else 0,
    };
    const end = if (normalized_end_line) |line|
        Position{
            .line = line - 1,
            .character = if (normalized_end_column > 0) normalized_end_column - 1 else 0,
        }
    else
        start;
    return .{ .start = start, .end = end };
}

fn parseDigits(text: []const u8, index: *usize) ?usize {
    const start = index.*;
    while (index.* < text.len and std.ascii.isDigit(text[index.*])) index.* += 1;
    if (index.* == start) return null;
    return std.fmt.parseInt(usize, text[start..index.*], 10) catch null;
}

/// `getLocationFragmentFromLinkText`.
pub fn getLocationFragmentFromLinkText(arena: Allocator, link_text: []const u8) !?[]const u8 {
    const fragment_start = std.mem.indexOfScalar(u8, link_text, '#') orelse return null;
    const raw = link_text[fragment_start + 1 ..];
    const fragment = decodeUriComponent(arena, raw) catch return null;
    if (fragment.len == 0) return null;
    if (!isLocationFragment(fragment)) return null;
    return fragment;
}

fn isLocationFragment(fragment: []const u8) bool {
    var text = fragment;
    if (text.len > 0 and (text[0] == 'L' or text[0] == 'l')) text = text[1..];

    var index: usize = 0;
    _ = parseDigits(text, &index) orelse return false;
    if (index < text.len and text[index] == ',') {
        index += 1;
        _ = parseDigits(text, &index) orelse return false;
    }
    if (index < text.len and text[index] == '-') {
        index += 1;
        if (index < text.len and (text[index] == 'L' or text[index] == 'l')) index += 1;
        _ = parseDigits(text, &index) orelse return false;
        if (index < text.len and text[index] == ',') {
            index += 1;
            _ = parseDigits(text, &index) orelse return false;
        }
    }
    return index == text.len;
}

/// Strict `decodeURIComponent`: malformed percent escapes and invalid UTF-8
/// throw, like the JavaScript built-in.
pub fn decodeUriComponent(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '%') {
            if (index + 2 >= text.len) return error.InvalidPercentEncoding;
            const high = std.fmt.charToDigit(text[index + 1], 16) catch return error.InvalidPercentEncoding;
            const low = std.fmt.charToDigit(text[index + 2], 16) catch return error.InvalidPercentEncoding;
            try out.append(arena, high * 16 + low);
            index += 3;
            continue;
        }
        try out.append(arena, text[index]);
        index += 1;
    }
    const decoded = try out.toOwnedSlice(arena);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidPercentEncoding;
    return decoded;
}

pub const OpenRequest = union(enum) {
    open_external: struct {
        uri: URI,
        allow_contributed_openers: bool,
    },
    open: struct {
        uri: URI,
        selection: ?Range = null,
        view_column: ?i64 = null,
    },
    reveal_in_explorer: URI,
};

/// Host boundary for `openResolvedDocumentLink`: computes the URI/selection
/// and view column payload, but does not execute commands.
///
/// `fallback_view_column` is what the host resolves from an already open tab or
/// from `markdown.links.openLocation` when `view_column` is absent.
pub fn prepareOpenRequest(
    arena: Allocator,
    link_text: []const u8,
    resolved: ?ResolvedDocumentLinkTarget,
    view_column: ?i64,
    fallback_view_column: i64,
) !?OpenRequest {
    const target = resolved orelse return null;

    var uri = target.uri;
    var range_selection: ?Range = null;
    if (target.kind == .file) {
        range_selection = getRangeFromPositionOrRange(target.position_or_range);
        if (range_selection == null) {
            if (uri.fragment.len > 0) {
                const decoded_fragment = decodeUriComponent(arena, uri.fragment) catch uri.fragment;
                range_selection = getSelectionFromLocationFragment(decoded_fragment);
            } else if (try getLocationFragmentFromLinkText(arena, link_text)) |location_fragment| {
                uri = uri.withFragment(location_fragment);
                range_selection = getSelectionFromLocationFragment(location_fragment);
            } else if (std.mem.indexOfScalar(u8, link_text, '#')) |hash_index| {
                const raw_slice = link_text[hash_index + 1 ..];
                if (raw_slice.len > 0) {
                    if (decodeUriComponent(arena, raw_slice)) |raw| {
                        if (raw.len > 0) uri = uri.withFragment(raw);
                    } else |_| {}
                }
            }
        }
    }

    switch (target.kind) {
        .external => {
            if (std.ascii.eqlIgnoreCase(uri.scheme, schemes.Schemes.http) or
                std.ascii.eqlIgnoreCase(uri.scheme, schemes.Schemes.https))
            {
                return .{ .open_external = .{ .uri = uri, .allow_contributed_openers = true } };
            }
            return .{ .open = .{ .uri = uri } };
        },
        .folder => return .{ .reveal_in_explorer = uri },
        .file => return .{ .open = .{
            .uri = uri,
            .selection = range_selection,
            .view_column = view_column orelse fallback_view_column,
        } },
    }
}

const testing = std.testing;

test "open document link: fragment ranges" {
    try testing.expectEqualDeep(Range{
        .start = .{ .line = 11, .character = 2 },
        .end = .{ .line = 13, .character = 4 },
    }, getSelectionFromLocationFragment("L12,3-L14,5").?);
    try testing.expectEqualDeep(Range{
        .start = .{ .line = 4, .character = 0 },
        .end = .{ .line = 4, .character = 0 },
    }, getSelectionFromLocationFragment("5").?);
    try testing.expectEqualDeep(Range{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 3, .character = 0 },
    }, getSelectionFromLocationFragment("1-4").?);
    try testing.expectEqualDeep(Range{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 3, .character = 0 },
    }, getSelectionFromLocationFragment("4-1").?);
    try testing.expect(getSelectionFromLocationFragment("0") == null);
    try testing.expect(getSelectionFromLocationFragment("L") == null);
}

test "open document link: link text location fragment" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("L2,3", (try getLocationFragmentFromLinkText(arena, "readme.md#L2%2C3")).?);
    try testing.expect((try getLocationFragmentFromLinkText(arena, "readme.md#section")) == null);
    try testing.expect((try getLocationFragmentFromLinkText(arena, "readme.md#%ZZ")) == null);
}
