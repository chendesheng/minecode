// Port of `vscode-markdown-languageservice/src/languageFeatures/rename.ts`.
//
// Native adaptations:
// - the upstream provider caches references by document URI, version and
//   position; the native port caches by document URI string, version and
//   position for the same `prepareRename`/`provideRenameEdits` pairing;
// - cancellation tokens and the logger are not part of the native service;
// - `l10n` is not wired, so the upstream English fallback for
//   `RenameNotSupportedAtLocationError` is exposed as an error value and a
//   message constant;
// - `GithubSlugifier` is the shared `editor/common/markdown/slugify.zig`
//   implementation (`fromHeading` = `slugify`, `equals` = `eqlIgnoreCase`);
// - `InMemoryDocument.applyEdits` for the duplicate-header cascade is a single
//   text splice, since upstream applies exactly one replacement there;
// - workspace edits are owned plain data. `WorkspaceEdit.deinit` releases all
//   text edits and file renames; no file operation is performed;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.
//
// The upstream `link.href` property is stored inside each `MdLink` union
// variant natively; `linkHref` reads it uniformly, like `documentHighlights`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const parser_adapter = @import("../../../parserAdapter.zig");
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const TocHtmlIdEntry = toc_mod.TocHtmlIdEntry;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const LinkHref = document_link.LinkHref;
const InternalHref = document_link.InternalHref;
const MdLink = document_link.MdLink;
const MdLinkKind = document_link.MdLinkKind;
const MdLinkSource = document_link.MdLinkSource;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const modifyRange = range_mod.modifyRange;
const edit_builder = @import("../util/editBuilder.zig");
const Builder = edit_builder.Builder;
const TextEdit = edit_builder.TextEdit;
const WorkspaceEdit = edit_builder.WorkspaceEdit;
const md_links = @import("../util/mdLinks.zig");
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const slugify_mod = @import("../../../../../../../../editor/common/markdown/slugify.zig");
const references = @import("references.zig");
const MdReference = references.MdReference;
const MdReferencesProvider = references.MdReferencesProvider;
const ReferenceBase = references.ReferenceBase;

pub const rename_not_supported_message = "Renaming is not supported here. Try renaming a header or link.";

/// Error corresponding to upstream `RenameNotSupportedAtLocationError`.
pub const RenameError = error{RenameNotSupportedAtLocation};

pub const MdReferencesResponse = struct {
    references: []const MdReference,
    trigger_ref: MdReference,
};

pub const PrepareRenameResult = struct {
    range: Range,
    placeholder: []const u8,
};

const CachedRefs = struct {
    resource_uri: []const u8,
    version: i64,
    position: Position,
    response: MdReferencesResponse,
};

/// Port of `MdRenameProvider`.
pub const MdRenameProvider = struct {
    allocator: Allocator,
    config: *const LsConfiguration,
    workspace: IWorkspace,
    references_provider: *const MdReferencesProvider,
    toc_provider: toc_mod.Resolver,
    cached_refs: ?CachedRefs = null,

    pub fn init(
        allocator: Allocator,
        config: *const LsConfiguration,
        workspace: IWorkspace,
        references_provider: *const MdReferencesProvider,
        toc_provider: toc_mod.Resolver,
    ) MdRenameProvider {
        return .{
            .allocator = allocator,
            .config = config,
            .workspace = workspace,
            .references_provider = references_provider,
            .toc_provider = toc_provider,
        };
    }

    pub fn deinit(self: *MdRenameProvider) void {
        self.clearCachedRefs();
    }

    fn clearCachedRefs(self: *MdRenameProvider) void {
        if (self.cached_refs) |cached| {
            self.allocator.free(cached.resource_uri);
            self.allocator.free(cached.response.references);
            self.cached_refs = null;
        }
    }

    pub fn prepareRename(
        self: *MdRenameProvider,
        document: *const TextDocument,
        position: Position,
    ) !PrepareRenameResult {
        const all_refs_info = (try self.getAllReferences(document, position)) orelse
            return error.RenameNotSupportedAtLocation;
        if (all_refs_info.references.len == 0) return error.RenameNotSupportedAtLocation;

        const trigger_ref = all_refs_info.trigger_ref;
        switch (trigger_ref) {
            .header => |header_ref| return .{
                .range = header_ref.header.id_declaration_range,
                .placeholder = header_ref.header.text,
            },
            .html_id => |html_id_ref| return .{
                .range = html_id_ref.html_id.declaration_range,
                .placeholder = html_id_ref.html_id.text,
            },
            .link => |link_ref| {
                const link = link_ref.link;
                if (link.kind() == .definition) {
                    const definition = link.definition;
                    // We may have been triggered on the ref or the definition itself.
                    if (definition.ref_range.containsPosition(position)) {
                        return .{ .range = definition.ref_range, .placeholder = definition.ref_text };
                    }
                }

                const href = linkHref(link);
                if (href == .external) {
                    return .{
                        .range = link.source().href_range,
                        .placeholder = document.getText(link.source().href_range),
                    };
                }

                if (href == .reference) {
                    return .{
                        .range = link.source().href_range,
                        .placeholder = document.getText(link.source().href_range),
                    };
                }

                // See if we are renaming the fragment or the path.
                if (references.linkFragmentRange(link)) |fragment_range| {
                    if (fragment_range.containsPosition(position)) {
                        if (findHeaderDeclaration(all_refs_info.references)) |header| {
                            return .{ .range = fragment_range, .placeholder = header.header.text };
                        }
                        if (findHtmlIdDeclaration(all_refs_info.references)) |html_id| {
                            return .{ .range = fragment_range, .placeholder = html_id.html_id.text };
                        }
                        return .{ .range = fragment_range, .placeholder = document.getText(fragment_range) };
                    }
                }

                const range = getFilePathRange(link);
                return .{
                    .range = range,
                    .placeholder = try md_links.tryDecodeUri(self.allocator, document.getText(range)),
                };
            },
        }
    }

    pub fn provideRenameEdits(
        self: *MdRenameProvider,
        document: *const TextDocument,
        position: Position,
        new_name: []const u8,
    ) !?WorkspaceEdit {
        const all_refs_info = (try self.getAllReferences(document, position)) orelse return null;
        if (all_refs_info.references.len == 0) return null;

        const trigger_ref = all_refs_info.trigger_ref;
        switch (trigger_ref) {
            .header, .html_id => return try self.renameFragment(all_refs_info, new_name),
            .link => |link_ref| {
                const link = link_ref.link;
                const href = linkHref(link);
                const kind = link.kind();

                const is_reference_definition = kind == .definition and
                    link.definition.ref_range.containsPosition(position);
                if (is_reference_definition or href == .reference) {
                    return try self.renameReferenceLinks(all_refs_info, new_name);
                }
                if (href == .external) {
                    return try self.renameExternalLink(all_refs_info, new_name);
                }

                const in_fragment = if (references.linkFragmentRange(link)) |fragment_range|
                    fragment_range.containsPosition(position)
                else
                    false;
                if (in_fragment and
                    (kind == .definition or (kind == .link and href == .internal)))
                {
                    return try self.renameFragment(all_refs_info, new_name);
                }
                if (!in_fragment and
                    (kind == .link or kind == .definition) and href == .internal)
                {
                    return try self.renameFilePath(link.source().resource, href.internal, all_refs_info, new_name);
                }
                return null;
            },
        }
    }

    fn renameFilePath(
        self: *MdRenameProvider,
        trigger_document: URI,
        trigger_href: InternalHref,
        all_refs_info: MdReferencesResponse,
        new_name: []const u8,
    ) !WorkspaceEdit {
        const allocator = self.allocator;
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var builder = Builder.init(allocator);
        defer builder.deinit();

        const target_uri = (try workspace_mod.statLinkToMarkdownFile(
            self.config,
            self.workspace,
            scratch,
            trigger_href.path,
        )) orelse trigger_href.path;

        const raw_new_file_path = (try md_links.resolveInternalDocumentLink(
            scratch,
            trigger_document,
            new_name,
            self.workspace,
        )) orelse return try builder.finish();

        var resolved_new_file_path = raw_new_file_path.resource;
        if (uri_mod.extname(resolved_new_file_path).len == 0) {
            // If the newly entered path doesn't have a file extension but the
            // original link targeted a Markdown file with an extension, tack
            // on the Markdown file extension (never append `.md` to `.png` etc.).
            if (path_util.looksLikeMarkdownUri(self.config, target_uri)) {
                const extension = if (self.config.markdown_file_extensions.len > 0)
                    self.config.markdown_file_extensions[0]
                else
                    config_mod.default_markdown_file_extension;
                const path = try std.fmt.allocPrint(scratch, "{s}.{s}", .{
                    resolved_new_file_path.path,
                    extension,
                });
                resolved_new_file_path = resolved_new_file_path.withPath(path);
            }
        }

        // First rename the file.
        if (try self.workspace.statResource(scratch, target_uri)) |_| {
            try builder.renameFile(target_uri, resolved_new_file_path);
        }

        // Then update all refs to it.
        for (all_refs_info.references) |reference| {
            switch (reference) {
                .link => |link_ref| {
                    const text_edit = try self.getLinkRenameEditForReference(
                        scratch,
                        link_ref,
                        raw_new_file_path.resource,
                        new_name,
                    );
                    try builder.replace(link_ref.link.source().resource, text_edit.range, text_edit.new_text);
                },
                else => {},
            }
        }
        return try builder.finish();
    }

    fn getLinkRenameEditForReference(
        self: *MdRenameProvider,
        scratch: Allocator,
        reference: references.MdLinkReference,
        raw_new_file_resource: URI,
        new_name: []const u8,
    ) !TextEdit {
        // Try to preserve style of existing links.
        const prefer_dot_slash = std.mem.startsWith(u8, new_name, "./") or
            std.mem.startsWith(u8, new_name, ".\\");
        const new_link_text = (try getLinkRenameText(
            scratch,
            self.workspace,
            reference.link.source().*,
            raw_new_file_resource,
            prefer_dot_slash,
        )) orelse new_name;
        return getLinkRenameEdit(scratch, reference.link, new_link_text);
    }

    fn renameFragment(
        self: *MdRenameProvider,
        all_refs_info: MdReferencesResponse,
        new_header_text: []const u8,
    ) !WorkspaceEdit {
        const allocator = self.allocator;
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var builder = Builder.init(allocator);
        defer builder.deinit();
        const existing_html_id = findHtmlIdDeclaration(all_refs_info.references);
        const existing_header = findHeaderDeclaration(all_refs_info.references);
        var new_slug = if (existing_html_id != null and existing_header == null)
            new_header_text
        else
            try slugify_mod.slugify(scratch, new_header_text);

        if (existing_header) |header_ref| {
            // If there's a real header we're renaming, we need to handle cases
            // where there are duplicate header ids. Renaming one header can
            // cascade to later duplicate headers and their links.
            const header_uri = try uri_mod.parse(scratch, header_ref.base.location.uri);
            if (try self.references_provider.getCachedDocumentForResource(header_uri)) |cached| {
                const old_document = cached.document;
                const old_range = header_ref.base.location.range;
                const edited_text = try applySingleEdit(
                    scratch,
                    old_document,
                    old_range,
                    try std.fmt.allocPrint(scratch, "# {s}", .{new_header_text}),
                );
                const edited_document = try TextDocument.init(
                    scratch,
                    old_document.uri,
                    old_document.language_id,
                    old_document.version,
                    edited_text,
                );
                const edited_parsed = try parser_adapter.parse(scratch, &edited_document);
                const new_toc = try toc_mod.create(scratch, edited_parsed.tokens, &edited_document);
                const old_toc = try self.references_provider.getTocForCached(cached, false);

                const ChangedHeader = struct {
                    old_pos: Position,
                    new_slug: []const u8,
                };
                var changed_headers = std.array_list.Managed(ChangedHeader).init(scratch);

                var index: usize = 0;
                while (index < old_toc.entries.len) : (index += 1) {
                    if (index >= new_toc.entries.len) continue;
                    const old_entry = &old_toc.entries[index];
                    const new_entry = &new_toc.entries[index];
                    if (old_entry.declaration_range.start.line == old_range.start.line) {
                        new_slug = new_entry.slug; // Take the new slug from the edited document.
                        continue;
                    }
                    if (!slugify_mod.eqlIgnoreCase(old_entry.slug, new_entry.slug)) {
                        try changed_headers.append(.{
                            .old_pos = old_entry.declaration_range.start,
                            .new_slug = new_entry.slug,
                        });
                    }
                }

                for (changed_headers.items) |changed_header| {
                    const changed_refs = try self.references_provider.getReferencesAtPosition(
                        scratch,
                        old_document,
                        changed_header.old_pos,
                    );
                    for (changed_refs) |reference| {
                        switch (reference) {
                            .link => |link_ref| {
                                const source = link_ref.link.source();
                                try builder.replace(
                                    source.resource,
                                    references.linkFragmentRange(link_ref.link) orelse link_ref.base.location.range,
                                    changed_header.new_slug,
                                );
                            },
                            else => {},
                        }
                    }
                }
            }
        }

        for (all_refs_info.references) |reference| {
            switch (reference) {
                .header => |header_ref| {
                    try builder.replace(
                        try uri_mod.parse(scratch, header_ref.base.location.uri),
                        header_ref.header.id_declaration_range,
                        new_header_text,
                    );
                },
                .html_id => |html_id_ref| {
                    try builder.replace(
                        try uri_mod.parse(scratch, html_id_ref.base.location.uri),
                        html_id_ref.html_id.declaration_range,
                        new_header_text,
                    );
                },
                .link => |link_ref| {
                    const source = link_ref.link.source();
                    const href = linkHref(link_ref.link);
                    const fragment_range = references.linkFragmentRange(link_ref.link);
                    const replacement = if (fragment_range == null or href == .external)
                        new_header_text
                    else
                        new_slug;
                    try builder.replace(
                        source.resource,
                        fragment_range orelse link_ref.base.location.range,
                        replacement,
                    );
                },
            }
        }
        return try builder.finish();
    }

    fn renameExternalLink(
        self: *MdRenameProvider,
        all_refs_info: MdReferencesResponse,
        new_name: []const u8,
    ) !WorkspaceEdit {
        var builder = Builder.init(self.allocator);
        defer builder.deinit();
        for (all_refs_info.references) |reference| {
            switch (reference) {
                .link => |link_ref| try builder.replace(
                    link_ref.link.source().resource,
                    link_ref.base.location.range,
                    new_name,
                ),
                else => {},
            }
        }
        return try builder.finish();
    }

    fn renameReferenceLinks(
        self: *MdRenameProvider,
        all_refs_info: MdReferencesResponse,
        new_name: []const u8,
    ) !WorkspaceEdit {
        var builder = Builder.init(self.allocator);
        defer builder.deinit();
        for (all_refs_info.references) |reference| {
            switch (reference) {
                .link => |link_ref| {
                    const link = link_ref.link;
                    if (link.kind() == .definition) {
                        try builder.replace(link.source().resource, link.definition.ref_range, new_name);
                    } else {
                        const source = link.source();
                        try builder.replace(
                            source.resource,
                            references.linkFragmentRange(link) orelse link_ref.base.location.range,
                            new_name,
                        );
                    }
                },
                else => {},
            }
        }
        return try builder.finish();
    }

    fn getAllReferences(
        self: *MdRenameProvider,
        document: *const TextDocument,
        position: Position,
    ) !?MdReferencesResponse {
        if (self.cached_refs) |cached| {
            if (std.mem.eql(u8, cached.resource_uri, document.uri) and
                cached.version == document.version and
                position_mod.eql(cached.position, position))
            {
                return cached.response;
            }
        }

        const version = document.version;
        const refs = try self.references_provider.getReferencesAtPosition(
            self.allocator,
            document,
            position,
        );
        errdefer self.allocator.free(refs);

        var trigger_ref: ?MdReference = null;
        for (refs) |reference| {
            if (reference.isTriggerLocation()) {
                trigger_ref = reference;
                break;
            }
        }
        const trigger = trigger_ref orelse {
            self.allocator.free(refs);
            return null;
        };

        const response = MdReferencesResponse{ .references = refs, .trigger_ref = trigger };
        const resource_uri = try self.allocator.dupe(u8, document.uri);
        self.clearCachedRefs();
        self.cached_refs = .{
            .resource_uri = resource_uri,
            .version = version,
            .position = position,
            .response = response,
        };
        return response;
    }
};

fn findHeaderDeclaration(refs: []const MdReference) ?references.MdHeaderReference {
    for (refs) |reference| {
        switch (reference) {
            .header => |header_ref| if (header_ref.base.is_definition) return header_ref,
            else => {},
        }
    }
    return null;
}

fn findHtmlIdDeclaration(refs: []const MdReference) ?references.MdHtmlIdReference {
    for (refs) |reference| {
        switch (reference) {
            .html_id => |html_id_ref| if (html_id_ref.base.is_definition) return html_id_ref,
            else => {},
        }
    }
    return null;
}

/// Upstream reads `link.href` uniformly; the native union stores it per
/// variant (auto links are always external).
fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

fn applySingleEdit(
    allocator: Allocator,
    document: *const TextDocument,
    range: Range,
    new_text: []const u8,
) ![]const u8 {
    const start = document.offsetAt(range.start);
    const end = document.offsetAt(range.end);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, document.text[0..start]);
    try out.appendSlice(allocator, new_text);
    try out.appendSlice(allocator, document.text[end..]);
    return out.toOwnedSlice(allocator);
}

/// Node `path.posix.relative` returns an empty string for equal paths, while
/// `uri.posixRelative` returns `.`. Replacement path text needs the Node form
/// so links normalize to `./` and not `./.`.
pub fn posixRelativePath(allocator: Allocator, from: []const u8, to: []const u8) ![]const u8 {
    const relative = try uri_mod.posixRelative(allocator, from, to);
    if (std.mem.eql(u8, relative, ".")) return "";
    return relative;
}

/// Port of the exported `getLinkRenameText`.
pub fn getLinkRenameText(
    allocator: Allocator,
    workspace: IWorkspace,
    source: MdLinkSource,
    new_path: URI,
    prefer_dot_slash: bool,
) !?[]const u8 {
    if (std.mem.startsWith(u8, source.href_text, "/")) {
        const root = (try md_links.resolveInternalDocumentLink(
            allocator,
            source.resource,
            "/",
            workspace,
        )) orelse return null;
        if (path_util.isParentDir(allocator, root.resource, new_path)) {
            const relative = try posixRelativePath(allocator, root.resource.path, new_path.path);
            return try std.fmt.allocPrint(allocator, "/{s}", .{relative});
        }
    }

    const relative = try path_util.computeRelativePath(allocator, source.resource, new_path, prefer_dot_slash);
    // `uri.posixRelative` returns `.` for equal paths while Node returns an
    // empty string. Normalize the two shapes `computeRelativePath` can produce.
    if (relative) |value| {
        if (std.mem.eql(u8, value, "./.")) return "./";
        if (std.mem.eql(u8, value, ".")) return "";
    }
    return relative;
}

/// Port of the exported `getFilePathRange`: just the path range, without the
/// fragment.
pub fn getFilePathRange(link: *const MdLink) Range {
    const source = link.source();
    if (references.linkFragmentRange(link)) |fragment_range| {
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

fn newPathWithFragmentIfNeeded(
    allocator: Allocator,
    new_path: []const u8,
    link: *const MdLink,
) ![]const u8 {
    const href = linkHref(link);
    if (href == .internal and href.internal.fragment.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}#{s}", .{ new_path, href.internal.fragment });
    }
    return new_path;
}

fn replaceBackslashes(allocator: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    const out = try allocator.alloc(u8, text.len);
    for (text, 0..) |byte, index| out[index] = if (byte == '\\') '/' else byte;
    return out;
}

/// Port of the exported `getLinkRenameEdit`.
pub fn getLinkRenameEdit(
    allocator: Allocator,
    link: *const MdLink,
    new_path_text: []const u8,
) !TextEdit {
    const link_range = link.source().href_range;

    const replaced = try replaceBackslashes(allocator, new_path_text);
    const new_path = try newPathWithFragmentIfNeeded(allocator, replaced, link);

    if (link.source().is_angle_bracket_link) {
        if (!md_links.needsAngleBracketLink(new_path)) {
            // Remove the angle brackets.
            return .{
                .range = .{
                    .start = .{ .line = link_range.start.line, .character = link_range.start.character -| 1 },
                    .end = .{ .line = link_range.end.line, .character = link_range.end.character + 1 },
                },
                .new_text = new_path,
            };
        }
        return .{
            .range = link_range,
            .new_text = try md_links.escapeForAngleBracketLink(allocator, new_path),
        };
    }

    // HTML attribute values (`<img src="...">`, `<a href="...">`) must not be
    // wrapped in Markdown `<...>` angle brackets.
    if (link.source().is_html_link) {
        return .{ .range = link_range, .new_text = new_path };
    }

    // We might need to use angle brackets for the link.
    if (md_links.needsAngleBracketLink(new_path)) {
        const escaped = try md_links.escapeForAngleBracketLink(allocator, new_path);
        return .{
            .range = link_range,
            .new_text = try std.fmt.allocPrint(allocator, "<{s}>", .{escaped}),
        };
    }

    return .{ .range = link_range, .new_text = new_path };
}

const testing = @import("std").testing;

test "rename: file path range excludes the fragment" {
    const source = MdLinkSource{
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
    try testing.expectEqual(Range.create(0, 6, 0, 11), getFilePathRange(&link));
}
