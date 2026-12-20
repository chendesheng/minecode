// Port of `vscode-markdown-languageservice/src/languageFeatures/references.ts`.
//
// Native adaptations:
// - cancellation tokens and the logger are not part of the native service, so
//   the provider is synchronous and every call returns its owned slice;
// - `WorkspaceLinkCache` is the persistent `MdWorkspaceInfoCache` from
//   `workspaceCache.zig`; the server owns one instance for its lifetime and
//   forwards open-document and watcher events to it. Documents are enumerated
//   through `IWorkspace.getAllMarkdownDocuments` and loaded lazily;
// - `IWorkspace` has no `hasMarkdownDocument`; a resolved target counts as a
//   Markdown document when it looks like a Markdown URI or the workspace can
//   open it;
// - the active document's table of contents is computed here with
//   `includeHtmlIds: true`. Cross-file tables come from the injected
//   `tableOfContents.Resolver`, which must include HTML ids (the upstream
//   `get(..., { includeHtmlIds: true })` contract);
// - `GithubSlug.equals` is `slugify.eqlIgnoreCase`; `fromFragment` is
//   `slugify.lowercase`, and `fromHeading` is `slugify.slugify`;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns;
// - `MdLink` stores its href inside each union variant, so `linkHref` reads it
//   uniformly like upstream `link.href`.
//
// Ownership: every returned slice is allocated from the allocator passed to
// the provider call. References borrow their `MdLink`/`TocHeaderEntry`/
// `TocHtmlIdEntry` payload from the link cache (and from resolver-owned
// tables of contents). Callers must keep the cache and resolver storage alive
// until the returned references are consumed.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocEntry = toc_mod.TocEntry;
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const TocHtmlIdEntry = toc_mod.TocHtmlIdEntry;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const LinkHref = document_link.LinkHref;
const MdLink = document_link.MdLink;
const MdLinkKind = document_link.MdLinkKind;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const modifyRange = range_mod.modifyRange;
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const workspace_cache = @import("../workspaceCache.zig");
const IWorkspace = workspace_mod.IWorkspace;
const slugify_mod = @import("language_support").slugify;

pub const MdReferenceKind = enum { link, header, html_id };

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const ReferenceBase = struct {
    is_trigger_location: bool = false,
    is_definition: bool = false,
    location: Location,
};

/// A link in a Markdown file.
pub const MdLinkReference = struct {
    base: ReferenceBase,
    link: *const MdLink,
};

/// A header in a Markdown file.
pub const MdHeaderReference = struct {
    base: ReferenceBase,
    header: *const TocHeaderEntry,
};

/// An HTML id attribute in a Markdown file.
pub const MdHtmlIdReference = struct {
    base: ReferenceBase,
    html_id: *const TocHtmlIdEntry,
};

pub const MdReference = union(MdReferenceKind) {
    link: MdLinkReference,
    header: MdHeaderReference,
    html_id: MdHtmlIdReference,

    pub fn kind(self: MdReference) MdReferenceKind {
        return std.meta.activeTag(self);
    }

    pub fn base(self: MdReference) ReferenceBase {
        return switch (self) {
            .link => |reference| reference.base,
            .header => |reference| reference.base,
            .html_id => |reference| reference.base,
        };
    }

    pub fn location(self: MdReference) Location {
        return self.base().location;
    }

    pub fn isTriggerLocation(self: MdReference) bool {
        return self.base().is_trigger_location;
    }

    pub fn isDefinition(self: MdReference) bool {
        return self.base().is_definition;
    }
};

/// The document info cache types live in `workspaceCache.zig`. The re-exports
/// keep the existing provider and test imports source-compatible.
pub const CachedDocument = workspace_cache.CachedDocument;
pub const Entry = workspace_cache.Entry;
pub const WorkspaceLinkCache = workspace_cache.WorkspaceLinkCache;

/// Port of `MdReferencesProvider`.
pub const MdReferencesProvider = struct {
    config: *const LsConfiguration,
    workspace: IWorkspace,
    toc_provider: toc_mod.Resolver,
    link_cache: *WorkspaceLinkCache,

    pub fn init(
        config: *const LsConfiguration,
        workspace: IWorkspace,
        toc_provider: toc_mod.Resolver,
        link_cache: *WorkspaceLinkCache,
    ) MdReferencesProvider {
        return .{
            .config = config,
            .workspace = workspace,
            .toc_provider = toc_provider,
            .link_cache = link_cache,
        };
    }

    /// `provideReferences`: keeps the upstream `includeDeclaration` filter.
    /// Safe with both arena and general-purpose allocators: intermediates live
    /// in a local scratch arena and returned `Location.uri` strings are owned
    /// by `allocator`.
    pub fn provideReferences(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        document: *const TextDocument,
        position: Position,
        include_declaration: bool,
    ) ![]Location {
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const references = try self.getReferencesAtPosition(scratch, document, position);
        var result: std.ArrayList(Location) = .empty;
        errdefer {
            for (result.items) |loc| allocator.free(loc.uri);
            result.deinit(allocator);
        }
        for (references) |reference| {
            if (!include_declaration and reference.isDefinition()) continue;
            const loc = reference.location();
            const uri_copy = try allocator.dupe(u8, loc.uri);
            errdefer allocator.free(uri_copy);
            try result.append(allocator, .{ .uri = uri_copy, .range = loc.range });
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn getReferencesAtPosition(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        document: *const TextDocument,
        position: Position,
    ) ![]MdReference {
        const toc = try self.link_cache.getToc(document, true);
        var index: usize = 0;
        while (index < toc.entryCount()) : (index += 1) {
            const entry = toc.entryAt(index) orelse continue;
            if (!entry.declarationRange().containsPosition(position)) continue;
            return switch (entry) {
                .header => |header| self.getReferencesToFragment(allocator, document, .{ .header = header }),
                .html_id => |html_id| self.getReferencesToFragment(allocator, document, .{ .html_id = html_id }),
            };
        }
        return self.getReferencesToLinkAtPosition(allocator, document, position);
    }

    pub fn getReferencesToFileInWorkspace(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        resource: URI,
    ) ![]MdReference {
        const all_links = try self.getAllLinksInWorkspace(allocator);
        return self.findLinksToFile(allocator, resource, all_links, null);
    }

    /// Exposure used by the rename provider for the duplicate-header cascade.
    pub fn getToc(
        self: *const MdReferencesProvider,
        document: *const TextDocument,
        include_html_ids: bool,
    ) !*const TableOfContents {
        return self.link_cache.getToc(document, include_html_ids);
    }

    pub fn getTocForResource(
        self: *const MdReferencesProvider,
        resource: URI,
        include_html_ids: bool,
    ) !?*const TableOfContents {
        return self.link_cache.getTocForResource(resource, include_html_ids);
    }

    pub fn getTocForCached(
        self: *const MdReferencesProvider,
        cached: *CachedDocument,
        include_html_ids: bool,
    ) !*const TableOfContents {
        return self.link_cache.getTocFor(cached, include_html_ids);
    }

    pub fn getCachedDocumentForResource(
        self: *const MdReferencesProvider,
        resource: URI,
    ) !?*CachedDocument {
        return self.link_cache.getForResource(resource);
    }

    fn getReferencesToFragment(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        document: *const TextDocument,
        definition: FragmentDefinition,
    ) ![]MdReference {
        const document_uri = try uri_mod.parse(allocator, document.uri);
        const all_links = try self.getAllLinksInWorkspace(allocator);

        var references: std.ArrayList(MdReference) = .empty;
        errdefer references.deinit(allocator);

        const slug = switch (definition) {
            .header => |header| header.slug,
            .html_id => |html_id| html_id.slug,
        };
        const declaration_range = switch (definition) {
            .header => |header| header.declaration_range,
            .html_id => |html_id| html_id.declaration_range,
        };
        const base = ReferenceBase{
            .is_trigger_location = true,
            .is_definition = true,
            .location = .{ .uri = try allocator.dupe(u8, document.uri), .range = declaration_range },
        };
        try references.append(allocator, switch (definition) {
            .header => |header| .{ .header = .{ .base = base, .header = header } },
            .html_id => |html_id| .{ .html_id = .{ .base = base, .html_id = html_id } },
        });

        for (all_links) |link| {
            const href = switch (linkHref(link)) {
                .internal => |internal| internal,
                else => continue,
            };
            if (!path_util.looksLikePathToResource(allocator, self.config, href.path, document_uri)) continue;
            if (!try fragmentMatchesSlug(allocator, href.fragment, slug, link.source().is_angle_bracket_link)) continue;
            try references.append(allocator, .{ .link = .{
                .base = .{
                    .location = .{
                        .uri = try link.source().resource.toString(allocator),
                        .range = link.source().href_range,
                    },
                },
                .link = link,
            } });
        }
        return references.toOwnedSlice(allocator);
    }

    fn getReferencesToLinkAtPosition(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        document: *const TextDocument,
        position: Position,
    ) ![]MdReference {
        const cached = try self.link_cache.getForDocument(document);
        const document_uri = try uri_mod.parse(allocator, document.uri);
        for (cached.links.links) |*link| {
            switch (link.*) {
                .definition => |*definition| {
                    if (definition.ref_range.containsPosition(position)) {
                        return self.getReferencesToLinkReference(
                            allocator,
                            cached.links.links,
                            definition.ref_text,
                            document_uri,
                            definition.ref_range,
                        );
                    }
                    if (definition.source.href_range.containsPosition(position)) {
                        return self.getReferencesToLink(allocator, cached.links.links, link, position);
                    }
                },
                else => {
                    if (link.source().href_range.containsPosition(position)) {
                        return self.getReferencesToLink(allocator, cached.links.links, link, position);
                    }
                },
            }
        }
        return allocator.alloc(MdReference, 0);
    }

    fn getReferencesToLink(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        doc_links: []const MdLink,
        source_link: *const MdLink,
        trigger_position: Position,
    ) ![]MdReference {
        const source_href = linkHref(source_link);
        if (source_href == .reference) {
            return self.getReferencesToLinkReference(
                allocator,
                doc_links,
                source_href.reference.ref,
                source_link.source().resource,
                source_link.source().href_range,
            );
        }

        const all_links = try self.getAllLinksInWorkspace(allocator);
        var references: std.ArrayList(MdReference) = .empty;
        errdefer references.deinit(allocator);

        if (source_href == .external) {
            for (all_links) |link| {
                const candidate = switch (linkHref(link)) {
                    .external => |external| external,
                    else => continue,
                };
                if (!URI.equals(candidate.uri, source_href.external.uri)) continue;
                const is_trigger_location =
                    sameFsPath(source_link.source().resource, link.source().resource) and
                    rangesEqual(source_link.source().href_range, link.source().href_range);
                try references.append(allocator, .{ .link = .{
                    .base = .{
                        .is_trigger_location = is_trigger_location,
                        .location = .{
                            .uri = try link.source().resource.toString(allocator),
                            .range = link.source().href_range,
                        },
                    },
                    .link = link,
                } });
            }
            return references.toOwnedSlice(allocator);
        }

        const internal = source_href.internal;
        const resolved = try workspace_mod.statLinkToMarkdownFile(
            self.config,
            self.workspace,
            allocator,
            internal.path,
        );
        if (resolved) |resolved_resource| {
            if (try self.isMarkdownPath(allocator, resolved_resource) and internal.fragment.len > 0) {
                if (linkFragmentRange(source_link)) |fragment_range| {
                    if (fragment_range.containsPosition(trigger_position)) {
                        return self.getReferencesToFragmentAtLink(
                            allocator,
                            resolved_resource,
                            internal.fragment,
                            all_links,
                            source_link,
                            &references,
                        );
                    }
                }
            }
            return self.findLinksToFile(allocator, resolved_resource, all_links, source_link);
        }
        return self.findLinksToFile(allocator, internal.path, all_links, source_link);
    }

    fn getReferencesToFragmentAtLink(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        resolved_resource: URI,
        fragment: []const u8,
        all_links: []const *const MdLink,
        source_link: *const MdLink,
        references: *std.ArrayList(MdReference),
    ) ![]MdReference {
        const resolved_uri = try resolved_resource.toString(allocator);
        var resolved_is_html_id = false;
        var resolved_slug: ?[]const u8 = null;
        if (try self.link_cache.getTocForResource(resolved_resource, true)) |cached_toc| {
            const found_entry = cached_toc.lookupAnyByFragment(fragment) orelse
                (if (source_link.source().is_angle_bracket_link)
                    if (cached_toc.lookupByHeading(fragment)) |h| toc_mod.TocEntry{ .header = h } else null
                else
                    null);
            if (found_entry) |entry| {
                resolved_is_html_id = entry == .html_id;
                resolved_slug = entry.slug();
                const base = ReferenceBase{
                    .is_definition = true,
                    .location = .{ .uri = resolved_uri, .range = entry.declarationRange() },
                };
                try references.append(allocator, switch (entry) {
                    .header => |header| .{ .header = .{ .base = base, .header = header } },
                    .html_id => |html_id| .{ .html_id = .{ .base = base, .html_id = html_id } },
                });
            }
        } else if (try self.toc_provider.resolve(allocator, resolved_resource)) |resolved| {
            const found_entry = resolved.toc.lookupAnyByFragment(fragment) orelse
                (if (source_link.source().is_angle_bracket_link)
                    if (resolved.toc.lookupByHeading(fragment)) |h| toc_mod.TocEntry{ .header = h } else null
                else
                    null);
            if (found_entry) |entry| {
                resolved_is_html_id = entry == .html_id;
                resolved_slug = entry.slug();
                const base = ReferenceBase{
                    .is_definition = true,
                    .location = .{ .uri = resolved_uri, .range = entry.declarationRange() },
                };
                try references.append(allocator, switch (entry) {
                    .header => |header| .{ .header = .{ .base = base, .header = header } },
                    .html_id => |html_id| .{ .html_id = .{ .base = base, .html_id = html_id } },
                });
            }
        }

        const source_fragment = switch (linkHref(source_link)) {
            .internal => |internal| internal.fragment,
            else => "",
        };
        for (all_links) |link| {
            const href = switch (linkHref(link)) {
                .internal => |internal| internal,
                else => continue,
            };
            if (!path_util.looksLikePathToResource(allocator, self.config, href.path, resolved_resource)) continue;
            const matches = if (resolved_is_html_id)
                slugify_mod.eqlIgnoreCase(href.fragment, resolved_slug orelse source_fragment)
            else if (resolved_slug) |slug|
                try fragmentMatchesSlug(allocator, href.fragment, slug, link.source().is_angle_bracket_link)
            else
                try headingFragmentsMatch(allocator, href.fragment, source_fragment, link.source().is_angle_bracket_link, source_link.source().is_angle_bracket_link);
            if (!matches) continue;
            const is_trigger_location =
                sameFsPath(source_link.source().resource, link.source().resource) and
                rangesEqual(source_link.source().href_range, link.source().href_range);
            try references.append(allocator, .{ .link = .{
                .base = .{
                    .is_trigger_location = is_trigger_location,
                    .location = .{
                        .uri = try link.source().resource.toString(allocator),
                        .range = link.source().href_range,
                    },
                },
                .link = link,
            } });
        }
        return references.toOwnedSlice(allocator);
    }

    fn findLinksToFile(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        resource: URI,
        links: []const *const MdLink,
        source_link: ?*const MdLink,
    ) ![]MdReference {
        var references: std.ArrayList(MdReference) = .empty;
        errdefer references.deinit(allocator);
        for (links) |link| {
            const href = switch (linkHref(link)) {
                .internal => |internal| internal,
                else => continue,
            };
            if (!path_util.looksLikePathToResource(allocator, self.config, href.path, resource)) continue;

            // Exclude cases where the file is implicitly referencing itself.
            if (std.mem.startsWith(u8, link.source().href_text, "#") and
                sameFsPath(link.source().resource, resource))
            {
                continue;
            }

            const is_trigger_location = if (source_link) |source|
                sameFsPath(source.source().resource, link.source().resource) and
                    rangesEqual(source.source().href_range, link.source().href_range)
            else
                false;
            try references.append(allocator, .{ .link = .{
                .base = .{
                    .is_trigger_location = is_trigger_location,
                    .location = .{
                        .uri = try link.source().resource.toString(allocator),
                        .range = getPathRange(link),
                    },
                },
                .link = link,
            } });
        }
        return references.toOwnedSlice(allocator);
    }

    fn getReferencesToLinkReference(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        all_links: []const MdLink,
        ref_to_find: []const u8,
        from_resource: URI,
        from_range: Range,
    ) ![]MdReference {
        _ = self;
        var references: std.ArrayList(MdReference) = .empty;
        errdefer references.deinit(allocator);
        for (all_links) |*link| {
            var ref: []const u8 = undefined;
            switch (link.*) {
                .definition => |definition| ref = definition.ref_text,
                .link => |inline_link| switch (inline_link.href) {
                    .reference => |reference| ref = reference.ref,
                    else => continue,
                },
                .auto_link => continue,
            }
            if (!slugify_mod.eqlIgnoreCase(std.mem.trim(u8, ref, " \t\r\n"), std.mem.trim(u8, ref_to_find, " \t\r\n"))) continue;
            if (!sameFsPath(link.source().resource, from_resource)) continue;

            const is_trigger_location = switch (link.*) {
                .definition => |definition| rangesEqual(from_range, definition.ref_range),
                .link => |inline_link| switch (inline_link.href) {
                    .reference => rangesEqual(from_range, inline_link.source.href_range),
                    else => false,
                },
                .auto_link => false,
            };
            const ref_loc_range = switch (link.*) {
                .definition => |definition| definition.ref_range,
                else => getPathRange(link),
            };
            try references.append(allocator, .{ .link = .{
                .base = .{
                    .is_trigger_location = is_trigger_location,
                    .is_definition = link.kind() == .definition,
                    .location = .{
                        .uri = try from_resource.toString(allocator),
                        .range = ref_loc_range,
                    },
                },
                .link = link,
            } });
        }
        return references.toOwnedSlice(allocator);
    }

    fn getAllLinksInWorkspace(
        self: *const MdReferencesProvider,
        allocator: Allocator,
    ) ![]const *const MdLink {
        const entries = try self.link_cache.entries(allocator);
        var count: usize = 0;
        for (entries) |entry| count += entry.cached.links.links.len;
        const links = try allocator.alloc(*const MdLink, count);
        var index: usize = 0;
        for (entries) |entry| {
            for (entry.cached.links.links) |*link| {
                links[index] = link;
                index += 1;
            }
        }
        return links;
    }

    fn isMarkdownPath(
        self: *const MdReferencesProvider,
        allocator: Allocator,
        resolved: URI,
    ) !bool {
        if (path_util.looksLikeMarkdownUri(self.config, resolved)) return true;
        return self.workspace.hasMarkdownDocument(allocator, resolved);
    }
};

const FragmentDefinition = union(enum) {
    header: *const TocHeaderEntry,
    html_id: *const TocHtmlIdEntry,
};

/// Upstream reads `link.href` uniformly; the native union stores it per
/// variant (auto links are always external).
fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

/// Upstream `MdLinkSource.hrefFragmentRange` is populated for every link
/// source by `getLinkSourceFragmentInfo`. The native document-link scanner
/// already stores it for inline links and definitions, but not for HTML links
/// (`documentLinks.zig` builds those sources without it) or autolinks. Recover
/// the same span from the raw href text and the resolved fragment so the
/// references/rename algorithms can read the upstream field uniformly.
///
/// Only a non-empty href fragment produces a range; reference links never do.
pub fn linkFragmentRange(link: *const MdLink) ?Range {
    const source = link.source();
    if (source.href_fragment_range) |fragment_range| return fragment_range;
    const fragment = switch (linkHref(link)) {
        .reference => return null,
        .internal => |internal| internal.fragment,
        .external => |external| external.uri.fragment,
    };
    if (fragment.len == 0) return null;
    const index = std.mem.indexOfScalar(u8, source.href_text, '#') orelse return null;
    return .{
        .start = .{
            .line = source.href_range.start.line,
            .character = source.href_range.start.character + index + 1,
        },
        .end = source.href_range.end,
    };
}

/// `slugifier.fromFragment(fragment).equals(slug)`: angle-bracket fragments
/// slugify heading text, while ordinary fragments compare lowercased.
fn fragmentMatchesSlug(allocator: Allocator, fragment: []const u8, slug: []const u8, is_angle_bracket: bool) !bool {
    if (slugify_mod.eqlIgnoreCase(fragment, slug)) return true;
    if (is_angle_bracket) {
        const slugified = try slugify_mod.slugify(allocator, fragment);
        defer allocator.free(slugified);
        return slugify_mod.eqlIgnoreCase(slugified, slug);
    }
    return false;
}

/// Compare two link fragments when no target TOC declaration was resolved.
fn headingFragmentsMatch(
    allocator: Allocator,
    left: []const u8,
    right: []const u8,
    left_angle: bool,
    right_angle: bool,
) !bool {
    if (slugify_mod.eqlIgnoreCase(left, right)) return true;
    if (!left_angle and !right_angle) return false;
    const left_slug = if (left_angle) try slugify_mod.slugify(allocator, left) else left;
    defer if (left_angle) allocator.free(left_slug);
    const right_slug = if (right_angle) try slugify_mod.slugify(allocator, right) else right;
    defer if (right_angle) allocator.free(right_slug);
    return slugify_mod.eqlIgnoreCase(left_slug, right_slug);
}

fn sameFsPath(left: URI, right: URI) bool {
    return std.ascii.eqlIgnoreCase(left.scheme, right.scheme) and
        uri_mod.authoritiesEql(left.authority, right.authority) and
        uri_mod.pathsEql(left.path, right.path);
}

fn rangesEqual(left: Range, right: Range) bool {
    return left.start.line == right.start.line and
        left.start.character == right.start.character and
        left.end.line == right.end.line and
        left.end.character == right.end.character;
}

/// Get just the range of the file path, dropping the fragment.
fn getPathRange(link: *const MdLink) Range {
    const source = link.source();
    if (linkFragmentRange(link)) |fragment_range| {
        return modifyRange(
            source.href_range,
            null,
            .{
                .line = fragment_range.start.line,
                .character = fragment_range.start.character -| 1,
            },
        );
    }
    return source.href_range;
}

const testing = @import("std").testing;

test "references: path range drops the fragment" {
    const source = document_link.MdLinkSource{
        .range = Range.create(0, 0, 0, 20),
        .resource = .{ .scheme = "file", .path = "/doc.md" },
        .target_range = Range.create(0, 6, 0, 20),
        .href_text = "./a.md#frag",
        .href_path_text = "./a.md",
        .href_range = Range.create(0, 6, 0, 20),
        .href_fragment_range = Range.create(0, 12, 0, 16),
    };
    const link = MdLink{ .link = .{ .source = source, .href = .{ .internal = .{
        .path = .{ .scheme = "file", .path = "/a.md" },
        .fragment = "frag",
    } } } };
    try testing.expectEqual(Range.create(0, 6, 0, 11), getPathRange(&link));
}
