// Port of `vscode-markdown-languageservice/src/languageFeatures/documentHighlights.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const MdLink = document_link.MdLink;
const InternalHref = document_link.InternalHref;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const modifyRange = range_mod.modifyRange;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const path_util = @import("../util/path.zig");
const workspace_mod = @import("../workspace.zig");
const slugify_mod = @import("language_support").slugify;

pub const HighlightKind = enum { read, write };

pub const Highlight = struct {
    range: Range,
    kind: HighlightKind,
};

pub fn provide(
    allocator: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: []const MdLink,
    position: Position,
    config: *const LsConfiguration,
) ![]Highlight {
    var result: std.ArrayList(Highlight) = .empty;
    errdefer result.deinit(allocator);
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    // Check links before headers so cursor on a link inside a heading
    // highlights the link occurrences rather than the heading.
    if (linkAtPosition(links, position)) |selected| {
        switch (selected.*) {
            .definition => |*definition| {
                if (definition.ref_range.containsPosition(position)) {
                    try referenceHighlights(allocator, &result, definition.ref_text, links);
                    return result.toOwnedSlice(allocator);
                }
                try hrefHighlights(&result, scratch, document, toc, links, selected, position, definition.href, config);
            },
            .link => |*inline_link| {
                try hrefHighlights(&result, scratch, document, toc, links, selected, position, inline_link.href, config);
            },
            .auto_link => |*auto| {
                try hrefHighlights(
                    &result,
                    scratch,
                    document,
                    toc,
                    links,
                    selected,
                    position,
                    .{ .external = auto.href },
                    config,
                );
            },
        }
        return result.toOwnedSlice(allocator);
    }

    const document_uri = try uri_mod.parse(scratch, document.uri);
    const document_resource = document_uri.withoutFragment();
    for (toc.entries) |*entry| {
        if (!entry.declaration_range.containsPosition(position)) continue;
        try result.append(allocator, .{ .range = entry.declaration_range, .kind = .write });
        for (links) |*link| {
            switch (linkHref(link)) {
                .internal => |href| {
                    if (!path_util.looksLikePathToResource(scratch, config, href.path.withoutFragment(), document_resource)) continue;
                    const target = toc.lookupByFragment(href.fragment) orelse
                        (if (link.source().is_angle_bracket_link) toc.lookupByHeading(href.fragment) else null) orelse continue;
                    if (target != entry) continue;
                    if (link.source().href_fragment_range) |fragment_range| {
                        try result.append(allocator, .{
                            .range = modifyRange(
                                fragment_range,
                                Position{ .line = fragment_range.start.line, .character = fragment_range.start.character -| 1 },
                                null,
                            ),
                            .kind = .read,
                        });
                    }
                },
                else => {},
            }
        }
        return result.toOwnedSlice(allocator);
    }
    return result.toOwnedSlice(allocator);
}

/// Upstream reads `link.href` uniformly for inline links, definitions and auto
/// links. The native union stores the href inside each variant; auto links are
/// always external.
fn linkHref(link: *const MdLink) document_link.LinkHref {
    return switch (link.*) {
        .link => |value| value.href,
        .definition => |value| value.href,
        .auto_link => |value| .{ .external = value.href },
    };
}

fn linkAtPosition(links: []const MdLink, position: Position) ?*const MdLink {
    for (links) |*link| {
        if (link.source().href_range.containsPosition(position)) return link;
        switch (link.*) {
            .definition => |definition| if (definition.ref_range.containsPosition(position)) return link,
            else => {},
        }
    }
    return null;
}

fn hrefHighlights(
    result: *std.ArrayList(Highlight),
    allocator: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: []const MdLink,
    selected: *const MdLink,
    position: Position,
    href: document_link.LinkHref,
    config: *const LsConfiguration,
) !void {
    switch (href) {
        .reference => |reference| try referenceHighlights(allocator, result, reference.ref, links),
        .external => |external| try externalHighlights(allocator, result, links, external),
        .internal => |internal| {
            const source = selected.source();
            const in_fragment = if (source.href_fragment_range) |fragment_range|
                modifyRange(
                    fragment_range,
                    Position{ .line = fragment_range.start.line, .character = fragment_range.start.character -| 1 },
                    null,
                ).containsPosition(position)
            else
                false;
            if (in_fragment) {
                try fragmentHighlights(result, allocator, document, toc, links, internal, source.is_angle_bracket_link, config);
            } else {
                try pathHighlights(result, allocator, links, internal.path, config);
            }
        },
    }
}

fn externalHighlights(allocator: std.mem.Allocator, result: *std.ArrayList(Highlight), links: []const MdLink, external: document_link.ExternalHref) !void {
    for (links) |*link| {
        switch (linkHref(link)) {
            .external => |candidate| if (URI.equals(candidate.uri, external.uri)) {
                try result.append(allocator, .{ .range = link.source().href_range, .kind = .read });
            },
            else => {},
        }
    }
}

fn fragmentHighlights(
    result: *std.ArrayList(Highlight),
    allocator: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: []const MdLink,
    internal: InternalHref,
    is_angle_bracket: bool,
    config: *const LsConfiguration,
) !void {
    const target = (try workspace_mod.tryAppendMarkdownFileExtension(allocator, config, internal.path)) orelse internal.path;
    const document_uri = try uri_mod.parse(allocator, document.uri);
    const normalized_fragment = if (is_angle_bracket)
        try slugify_mod.slugify(allocator, internal.fragment)
    else
        internal.fragment;
    if (URI.equals(target.withoutFragment(), document_uri.withoutFragment())) {
        if (toc.lookupAnyByFragment(internal.fragment)) |entry| {
            try result.append(allocator, .{ .range = entry.declarationRange(), .kind = .write });
        } else if (is_angle_bracket) {
            if (toc.lookupByHeading(internal.fragment)) |entry| {
                try result.append(allocator, .{ .range = entry.declaration_range, .kind = .write });
            }
        }
    }
    for (links) |*link| {
        switch (linkHref(link)) {
            .internal => |candidate| {
                if (!path_util.looksLikePathToResource(allocator, config, candidate.path, target)) continue;
                if (link.source().href_fragment_range) |fragment_range| {
                    const candidate_fragment = if (link.source().is_angle_bracket_link)
                        try slugify_mod.slugify(allocator, candidate.fragment)
                    else
                        candidate.fragment;
                    if (!slugify_mod.eqlIgnoreCase(candidate_fragment, normalized_fragment)) continue;
                    try result.append(allocator, .{
                        .range = modifyRange(
                            fragment_range,
                            Position{ .line = fragment_range.start.line, .character = fragment_range.start.character -| 1 },
                            null,
                        ),
                        .kind = .read,
                    });
                }
            },
            else => {},
        }
    }
}

fn pathHighlights(
    result: *std.ArrayList(Highlight),
    allocator: Allocator,
    links: []const MdLink,
    path: URI,
    config: *const LsConfiguration,
) !void {
    const target = (try workspace_mod.tryAppendMarkdownFileExtension(allocator, config, path)) orelse path;
    for (links) |*link| {
        switch (linkHref(link)) {
            .internal => |candidate| {
                if (link.source().href_path_text.len == 0) continue;
                if (!path_util.looksLikePathToResource(allocator, config, candidate.path, target)) continue;
                try result.append(allocator, .{ .range = filePathRange(link), .kind = .read });
            },
            else => {},
        }
    }
}

fn referenceHighlights(allocator: std.mem.Allocator, result: *std.ArrayList(Highlight), ref: []const u8, links: []const MdLink) !void {
    const trimmed_ref = std.mem.trim(u8, ref, " \t\r\n");
    for (links) |*link| {
        switch (link.*) {
            .definition => |definition| {
                if (slugify_mod.eqlIgnoreCase(std.mem.trim(u8, definition.ref_text, " \t\r\n"), trimmed_ref)) {
                    try result.append(allocator, .{ .range = definition.ref_range, .kind = .write });
                }
            },
            .link => |inline_link| switch (inline_link.href) {
                .reference => |reference| {
                    if (slugify_mod.eqlIgnoreCase(std.mem.trim(u8, reference.ref, " \t\r\n"), trimmed_ref)) {
                        try result.append(allocator, .{ .range = inline_link.source.href_range, .kind = .read });
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

pub fn filePathRange(link: *const MdLink) Range {
    const source = link.source();
    if (source.href_fragment_range) |fragment_range| {
        return modifyRange(
            source.href_range,
            null,
            Position{ .line = fragment_range.start.line, .character = fragment_range.start.character -| 1 },
        );
    }
    return source.href_range;
}
