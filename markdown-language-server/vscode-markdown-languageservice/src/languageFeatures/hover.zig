// Port of `vscode-markdown-languageservice/src/languageFeatures/hover.ts`.
//
// Native adaptations:
// - upstream's `MdHoverProvider` holds a stateful `MdLinkProvider`; the native
//   service has no link-provider cache, so callers pass the document's computed
//   `MdLink` slice (the same pattern as `definitions.zig`);
// - `util/mdBuilder.ts` and `util/media.ts` are not ported; the image-link and
//   video preview builders plus the media extension lookup from those modules
//   are reproduced here. Image extensions come from `LsConfiguration`, as in
//   `config.zig`; `.mp4` is the sole video extension, matching `media.ts`;
// - cancellation tokens are absent, so the provider is synchronous;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.
//
// Ownership: `Hover.contents.value` is allocated from the allocator passed to
// `provideHover`; release it with `Hover.deinit`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const document_link = @import("../types/documentLink.zig");
const MdLink = document_link.MdLink;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const rangeContains = range_mod.rangeContains;
const md_links = @import("../util/mdLinks.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;

/// Upstream `lsp.MarkupContent` subset produced by the Markdown hover.
pub const MarkupKind = enum { plaintext, markdown };

pub const MarkupContent = struct {
    kind: MarkupKind,
    value: []const u8,
};

pub const Hover = struct {
    allocator: Allocator,
    contents: MarkupContent,
    range: Range,

    pub fn deinit(self: *Hover) void {
        if (self.contents.value.len > 0) self.allocator.free(self.contents.value);
        self.* = undefined;
    }
};

pub const MediaType = enum { image, video };

/// Port of `getMediaPreviewType` from `util/media.ts`.
pub fn getMediaPreviewType(config: *const LsConfiguration, uri: URI) ?MediaType {
    const extension = uri_mod.extname(uri);
    if (config_mod.isImageFileExtension(config, extension)) return .image;
    if (std.ascii.eqlIgnoreCase(extension, ".mp4")) return .video;
    return null;
}

/// Port of `MdHoverProvider`.
pub const MdHoverProvider = struct {
    config: *const LsConfiguration,

    pub fn init(config: *const LsConfiguration) MdHoverProvider {
        return .{ .config = config };
    }

    /// Port of `provideHover`.
    pub fn provideHover(
        self: *const MdHoverProvider,
        allocator: Allocator,
        links: []const MdLink,
        pos: Position,
    ) !?Hover {
        var found: ?*const MdLink = null;
        for (links) |*link| {
            if (rangeContains(link.source().href_range, pos)) {
                found = link;
                break;
            }
        }
        const link = found orelse return null;
        if (std.meta.activeTag(linkHref(link)) == .reference) return null;

        const contents = try self.getHoverContents(allocator, link) orelse return null;
        return .{
            .allocator = allocator,
            .contents = contents,
            .range = link.source().href_range,
        };
    }

    /// Port of `#getHoverContents`.
    fn getHoverContents(self: *const MdHoverProvider, allocator: Allocator, link: *const MdLink) !?MarkupContent {
        const href = linkHref(link);
        if (href == .reference) return null;

        const uri = switch (href) {
            .external => |external| external.uri,
            .internal => |internal| internal.path,
            .reference => unreachable,
        };
        const media_type = getMediaPreviewType(self.config, uri) orelse return null;
        const max_width: usize = 300;

        // Builder intermediates (URIs, width suffix, escaped paths) belong to
        // the scratch arena; only the returned Markdown string is owned by the
        // caller's allocator.
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const value = switch (media_type) {
            .image => try buildImageLink(scratch, uri, "", max_width),
            .video => try buildVideo(scratch, uri, max_width),
        };
        return .{ .kind = .markdown, .value = try allocator.dupe(u8, value) };
    }
};

// ─── Preview builders (util/mdBuilder subset) ───────────────────────────────

fn buildImageLink(allocator: Allocator, uri: URI, alt: []const u8, width: usize) ![]const u8 {
    const path = try uri.toString(allocator);
    const path_with_width = try std.fmt.allocPrint(allocator, "{s}|width={d}", .{ path, width });

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "[![");
    try out.appendSlice(allocator, alt);
    try out.appendSlice(allocator, "](");
    try appendBracketPath(allocator, &out, path_with_width);
    try out.appendSlice(allocator, ")](");
    try appendBracketPath(allocator, &out, path);
    try out.append(allocator, ')');
    return out.toOwnedSlice(allocator);
}

fn buildVideo(allocator: Allocator, uri: URI, width: usize) ![]const u8 {
    const path = try uri.toString(allocator);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<video width=\"");
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d}", .{width}));
    try out.appendSlice(allocator, "\" src=\"");
    for (path) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(allocator, "&quot;"),
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            else => try out.append(allocator, byte),
        }
    }
    try out.appendSlice(allocator, "\" autoplay loop controls muted></video>");
    return out.toOwnedSlice(allocator);
}

fn appendBracketPath(allocator: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    if (md_links.needsAngleBracketLink(path)) {
        try out.append(allocator, '<');
        try out.appendSlice(allocator, try md_links.escapeForAngleBracketLink(allocator, path));
        try out.append(allocator, '>');
    } else {
        try out.appendSlice(allocator, path);
    }
}

/// `link.href` for each native `MdLink` union variant, like upstream's
/// `link.href` property.
fn linkHref(link: *const MdLink) document_link.LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

const testing = @import("std").testing;

test "hover: media preview type uses configuration image extensions and mp4" {
    const config = LsConfiguration{};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(MediaType.image, getMediaPreviewType(&config, try uri_mod.parse(arena, "file:///a/cat.PNG")).?);
    try testing.expectEqual(MediaType.video, getMediaPreviewType(&config, try uri_mod.parse(arena, "file:///a/movie.mp4")).?);
    try testing.expect(getMediaPreviewType(&config, try uri_mod.parse(arena, "file:///a/doc.md")) == null);
}
