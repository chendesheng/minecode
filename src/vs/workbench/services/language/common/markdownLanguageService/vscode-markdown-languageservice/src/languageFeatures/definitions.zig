// Port of `vscode-markdown-languageservice/src/languageFeatures/definitions.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const LinkDefinitionSet = document_link.LinkDefinitionSet;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const Range = @import("../types/range.zig").Range;
const range_mod = @import("../types/range.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub fn provide(
    allocator: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: []const MdLink,
    position: Position,
    config: *const LsConfiguration,
    workspace: IWorkspace,
    toc_resolver: toc_mod.Resolver,
) !?Location {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_alloc = scratch.allocator();
    const document_uri = try uri_mod.parse(scratch_alloc, document.uri);

    // Check links before headers so Go to Definition on a link inside a
    // heading navigates to the link's target rather than the heading itself.
    for (links) |*link| {
        switch (link.*) {
            .definition => |*definition| {
                if (definition.ref_range.containsPosition(position)) {
                    return definitionLocation(allocator, definition);
                }
                if (definition.source.href_range.containsPosition(position)) {
                    return definitionOfHref(allocator, scratch_alloc, definition.href, definition.source.is_angle_bracket_link, links, config, workspace, toc_resolver);
                }
            },
            .link => |*inline_link| {
                if (!inline_link.source.href_range.containsPosition(position)) continue;
                return definitionOfHref(allocator, scratch_alloc, inline_link.href, inline_link.source.is_angle_bracket_link, links, config, workspace, toc_resolver);
            },
            .auto_link => {},
        }
    }

    for (toc.entries) |entry| {
        if (entry.declaration_range.containsPosition(position)) {
            return .{
                .uri = try document_uri.toString(allocator),
                .range = entry.declaration_range,
            };
        }
    }
    return null;
}

fn definitionLocation(allocator: Allocator, definition: *const MdLinkDefinition) !?Location {
    return .{
        .uri = try definition.source.resource.toString(allocator),
        .range = definition.source.range,
    };
}

fn definitionOfHref(
    allocator: Allocator,
    scratch: Allocator,
    href: document_link.LinkHref,
    is_angle_bracket: bool,
    links: []const MdLink,
    config: *const LsConfiguration,
    workspace: IWorkspace,
    toc_resolver: toc_mod.Resolver,
) !?Location {
    switch (href) {
        .reference => |reference| {
            var definitions = LinkDefinitionSet.init(scratch);
            defer definitions.deinit();
            for (links) |*link| {
                switch (link.*) {
                    .definition => |*definition| try definitions.add(definition),
                    else => {},
                }
            }
            const definition = definitions.lookup(reference.ref) orelse return null;
            return .{
                .uri = try definition.source.resource.toString(allocator),
                .range = definition.source.range,
            };
        },
        .external => return null,
        .internal => |internal| {
            if (internal.fragment.len == 0) return null;
            const resolved = (try workspace_mod.statLinkToMarkdownFile(config, workspace, scratch, internal.path)) orelse return null;
            const resolved_toc = (try toc_resolver.resolve(scratch, resolved)) orelse return null;
            defer {
                var owned = resolved_toc;
                owned.toc.deinit();
            }
            if (resolved_toc.toc.lookupAnyByFragment(internal.fragment)) |entry| {
                return .{
                    .uri = try resolved.toString(allocator),
                    .range = entry.declarationRange(),
                };
            }
            if (is_angle_bracket) {
                if (resolved_toc.toc.lookupByHeading(internal.fragment)) |entry| {
                    return .{
                        .uri = try resolved.toString(allocator),
                        .range = entry.declaration_range,
                    };
                }
            }
            return null;
        },
    }
}

const testing = @import("std").testing;

test "definitions: headers and local references" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, "# Head\n\n[ref]: http://example.com\n\n[ref]\n");
    defer document.deinit();
    var parsed = try @import("../../../parserAdapter.zig").parse(allocator, &document);
    defer parsed.deinit();
    var toc = try toc_mod.create(arena, parsed.tokens, &document);
    defer toc.deinit();
    var info = try @import("documentLinks.zig").compute(arena, &document, &parsed.no_link_ranges, workspace_mod.empty_workspace);
    defer info.deinit();
    const config = LsConfiguration{};

    const header = (try provide(arena, &document, &toc, info.links, .{ .line = 0, .character = 2 }, &config, workspace_mod.empty_workspace, .{})).?;
    try testing.expectEqualStrings("file:///test.md", header.uri);
    try testing.expectEqual(@as(usize, 0), header.range.start.line);

    const reference = (try provide(arena, &document, &toc, info.links, .{ .line = 4, .character = 2 }, &config, workspace_mod.empty_workspace, .{})).?;
    try testing.expectEqual(@as(usize, 2), reference.range.start.line);
}
