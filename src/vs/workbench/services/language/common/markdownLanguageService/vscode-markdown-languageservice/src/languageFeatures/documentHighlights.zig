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
    var result = std.array_list.Managed(Highlight).init(allocator);
    errdefer result.deinit();

    for (toc.entries) |*entry| {
        if (!entry.declaration_range.containsPosition(position)) continue;
        try result.append(.{ .range = entry.declaration_range, .kind = .write });
        const document_uri = try uri_mod.parse(allocator, document.uri);
        const document_resource = document_uri.withFragment("");
        for (links) |*link| {
            switch (linkHref(link)) {
                .internal => |href| {
                    const target = toc.lookupByFragment(href.fragment) orelse continue;
                    if (target != entry) continue;
                    if (!URI.equals(href.path.withoutFragment(), document_resource)) continue;
                    if (link.source().href_fragment_range) |fragment_range| {
                        try result.append(.{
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
        return result.toOwnedSlice();
    }

    const selected = linkAtPosition(links, position) orelse return result.toOwnedSlice();
    switch (selected.*) {
        .definition => |*definition| {
            if (definition.ref_range.containsPosition(position)) {
                try referenceHighlights(&result, definition.ref_text, links);
                return result.toOwnedSlice();
            }
            try hrefHighlights(&result, allocator, document, toc, links, selected, position, definition.href, config);
        },
        .link => |*inline_link| {
            try hrefHighlights(&result, allocator, document, toc, links, selected, position, inline_link.href, config);
        },
        .auto_link => |*auto| {
            try hrefHighlights(
                &result,
                allocator,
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
    return result.toOwnedSlice();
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
    result: *std.array_list.Managed(Highlight),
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
        .reference => |reference| try referenceHighlights(result, reference.ref, links),
        .external => |external| try externalHighlights(result, links, external),
        .internal => |internal| {
            const source = selected.source();
            if (source.href_fragment_range != null and source.href_fragment_range.?.containsPosition(position)) {
                try fragmentHighlights(result, allocator, document, toc, links, internal, config);
            } else {
                try pathHighlights(result, allocator, links, internal.path, config);
            }
        },
    }
}

fn externalHighlights(result: *std.array_list.Managed(Highlight), links: []const MdLink, external: document_link.ExternalHref) !void {
    for (links) |*link| {
        switch (linkHref(link)) {
            .external => |candidate| if (URI.equals(candidate.uri, external.uri)) {
                try result.append(.{ .range = filePathRange(link), .kind = .read });
            },
            else => {},
        }
    }
}

fn fragmentHighlights(
    result: *std.array_list.Managed(Highlight),
    allocator: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: []const MdLink,
    internal: InternalHref,
    config: *const LsConfiguration,
) !void {
    const target = (try workspace_mod.tryAppendMarkdownFileExtension(allocator, config, internal.path)) orelse return;
    const document_uri = try uri_mod.parse(allocator, document.uri);
    if (URI.equals(target.withoutFragment(), document_uri.withFragment(""))) {
        if (toc.lookupByFragment(internal.fragment)) |entry| {
            try result.append(.{ .range = entry.declaration_range, .kind = .write });
        }
    }
    for (links) |*link| {
        switch (linkHref(link)) {
            .internal => |candidate| {
                if (!path_util.looksLikePathToResource(allocator, config, candidate.path, target)) continue;
                if (link.source().href_fragment_range) |fragment_range| {
                    if (!std.ascii.eqlIgnoreCase(candidate.fragment, internal.fragment)) continue;
                    try result.append(.{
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
    result: *std.array_list.Managed(Highlight),
    allocator: Allocator,
    links: []const MdLink,
    path: URI,
    config: *const LsConfiguration,
) !void {
    const target = (try workspace_mod.tryAppendMarkdownFileExtension(allocator, config, path)) orelse path;
    for (links) |*link| {
        switch (linkHref(link)) {
            .internal => |candidate| {
                if (!path_util.looksLikePathToResource(allocator, config, candidate.path, target)) continue;
                try result.append(.{ .range = filePathRange(link), .kind = .read });
            },
            else => {},
        }
    }
}

fn referenceHighlights(result: *std.array_list.Managed(Highlight), ref: []const u8, links: []const MdLink) !void {
    for (links) |*link| {
        switch (link.*) {
            .definition => |definition| {
                if (std.mem.eql(u8, definition.ref_text, ref)) {
                    try result.append(.{ .range = definition.ref_range, .kind = .write });
                }
            },
            .link => |inline_link| switch (inline_link.href) {
                .reference => |reference| {
                    if (std.mem.eql(u8, reference.ref, ref)) {
                        try result.append(.{ .range = inline_link.source.href_range, .kind = .read });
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
