// Port of `vscode-markdown-languageservice/src/languageFeatures/updatePastedLinks.ts`.
//
// Native adaptations:
// - upstream's `MdUpdatePastedLinksProvider` holds a stateful `MdLinkProvider`
//   with per-document caches and `getLinksWithoutCaching`; the native service
//   computes links from the parsed document instead, so the provider performs
//   the parse/link computation for the source, the pasted-into document and the
//   target document itself;
// - cancellation tokens are absent, so the provider is synchronous. Upstream
//   returns `''`/`undefined` when the token is cancelled; those branches have no
//   native equivalent;
// - the copy metadata is the same JSON payload model as upstream
//   (`PasteLinksCopyMetadata` with `source` and the source document's link
//   definitions). `toJSON`/`fromJSON` keep the upstream field names and the
//   `$mid` URI envelope; unknown fields are ignored so URIs produced by
//   `vscode-uri` (including `external`/`fsPath`) parse correctly;
// - `InMemoryDocument` is not part of the native types. `previewEdits` applies
//   the edits through `TextDocument` offsets and produces a temporary document
//   with version `-1`, which is the upstream `tempDocVersion`;
// - JavaScript string `.length` is replaced by UTF-8 byte length, matching the
//   native document columns and text ranges;
// - all returned edits are pure owned data: `new_text` is allocated from the
//   caller's allocator, and the caller releases the slice and every `new_text`.
//   No editor or clipboard state is mutated.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const parser_adapter = @import("../../../parserAdapter.zig");
const document_link = @import("../types/documentLink.zig");
const LinkHref = document_link.LinkHref;
const LinkDefinitionSet = document_link.LinkDefinitionSet;
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const MdLinkSource = document_link.MdLinkSource;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const isBefore = position_mod.isBefore;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const edit_builder = @import("../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const md_links = @import("../util/mdLinks.zig");
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const document_links = @import("documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const extract_link_def = @import("codeActions/extractLinkDef.zig");
const createAddDefinitionEdit = extract_link_def.createAddDefinitionEdit;
const NewDefinition = extract_link_def.NewDefinition;
const numbers = @import("language_support").numbers;

/// Upstream `tempDocVersion`: temporary documents are never cached.
pub const temp_doc_version: i64 = -1;

const js_whitespace = " \t\r\n";

// ─── Copy metadata JSON model ───────────────────────────────────────────────

const JsonPosition = struct { line: usize = 0, character: usize = 0 };
const JsonRange = struct { start: JsonPosition = .{}, end: JsonPosition = .{} };
const JsonUri = struct {
    @"$mid": u8 = 1,
    scheme: []const u8 = "",
    authority: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    fragment: []const u8 = "",
};
const JsonRef = struct { range: JsonRange = .{}, text: []const u8 = "" };
const JsonHref = struct {
    kind: u8 = 0,
    uri: ?JsonUri = null,
    path: ?JsonUri = null,
    fragment: ?[]const u8 = null,
    ref: ?[]const u8 = null,
};
const JsonSource = struct {
    range: JsonRange = .{},
    resource: JsonUri = .{},
    targetRange: JsonRange = .{},
    hrefText: []const u8 = "",
    hrefPathText: []const u8 = "",
    hrefRange: JsonRange = .{},
    hrefFragmentRange: ?JsonRange = null,
    isAngleBracketLink: bool = false,
    titleRange: ?JsonRange = null,
};
const JsonDefinition = struct {
    kind: u8 = 2,
    source: JsonSource = .{},
    ref: JsonRef = .{},
    href: JsonHref = .{},
};
const JsonMetadata = struct {
    source: []const u8 = "",
    links: ?[]const JsonDefinition = null,
};

fn jsonRange(range: Range) JsonRange {
    return .{
        .start = .{ .line = range.start.line, .character = range.start.character },
        .end = .{ .line = range.end.line, .character = range.end.character },
    };
}

fn rangeFromJson(json: JsonRange) Range {
    return Range.create(
        json.start.line,
        json.start.character,
        json.end.line,
        json.end.character,
    );
}

fn jsonUri(uri: URI) JsonUri {
    return .{
        .scheme = uri.scheme,
        .authority = uri.authority,
        .path = uri.path,
        .query = uri.query,
        .fragment = uri.fragment,
    };
}

fn uriFromJson(json: JsonUri) URI {
    return .{
        .scheme = json.scheme,
        .authority = json.authority,
        .path = json.path,
        .query = json.query,
        .fragment = json.fragment,
    };
}

fn jsonHref(href: LinkHref) JsonHref {
    return switch (href) {
        .external => |external| .{ .kind = 0, .uri = jsonUri(external.uri) },
        .internal => |internal| .{ .kind = 1, .path = jsonUri(internal.path), .fragment = internal.fragment },
        .reference => |reference| .{ .kind = 2, .ref = reference.ref },
    };
}

fn hrefFromJson(json: JsonHref) !LinkHref {
    return switch (json.kind) {
        0 => .{ .external = .{ .uri = uriFromJson(json.uri orelse JsonUri{}) } },
        1 => .{ .internal = .{
            .path = uriFromJson(json.path orelse JsonUri{}),
            .fragment = json.fragment orelse "",
        } },
        2 => .{ .reference = .{ .ref = json.ref orelse "" } },
        else => error.InvalidCopyMetadata,
    };
}

fn jsonDefinition(definition: *const MdLinkDefinition) JsonDefinition {
    return .{
        .kind = 2,
        .source = .{
            .range = jsonRange(definition.source.range),
            .resource = jsonUri(definition.source.resource),
            .targetRange = jsonRange(definition.source.target_range),
            .hrefText = definition.source.href_text,
            .hrefPathText = definition.source.href_path_text,
            .hrefRange = jsonRange(definition.source.href_range),
            .hrefFragmentRange = if (definition.source.href_fragment_range) |range| jsonRange(range) else null,
            .isAngleBracketLink = definition.source.is_angle_bracket_link,
            .titleRange = if (definition.source.title_range) |range| jsonRange(range) else null,
        },
        .ref = .{ .range = jsonRange(definition.ref_range), .text = definition.ref_text },
        .href = jsonHref(definition.href),
    };
}

fn sourceFromJson(json: JsonSource) MdLinkSource {
    return .{
        .range = rangeFromJson(json.range),
        .resource = uriFromJson(json.resource),
        .target_range = rangeFromJson(json.targetRange),
        .href_text = json.hrefText,
        .href_path_text = json.hrefPathText,
        .href_range = rangeFromJson(json.hrefRange),
        .href_fragment_range = if (json.hrefFragmentRange) |range| rangeFromJson(range) else null,
        .is_angle_bracket_link = json.isAngleBracketLink,
        .title_range = if (json.titleRange) |range| rangeFromJson(range) else null,
    };
}

/// Port of upstream `PasteLinksCopyMetadata`. Owns its definitions through an
/// internal arena; `deinit` releases the arena and the definition index.
pub const PasteLinksCopyMetadata = struct {
    allocator: Allocator,
    arena: *std.heap.ArenaAllocator,
    source: URI,
    links: []const *const MdLinkDefinition,
    definitions: LinkDefinitionSet,

    /// Build the metadata from a source document, like upstream
    /// `new PasteLinksCopyMetadata(getDocUri(document), linkInfo.definitions)`.
    pub fn fromDocument(
        allocator: Allocator,
        workspace: IWorkspace,
        document: *const TextDocument,
    ) !PasteLinksCopyMetadata {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        const source = try uri_mod.parse(arena_allocator, document.uri);
        const links_info = try computeLinks(arena_allocator, document, workspace);

        var definitions = LinkDefinitionSet.init(arena_allocator);
        errdefer definitions.deinit();
        var ordered: std.ArrayList(*const MdLinkDefinition) = .empty;
        errdefer ordered.deinit(arena_allocator);
        for (links_info.links) |*link| {
            switch (link.*) {
                .definition => |*definition| {
                    // `LinkDefinitionSet` keeps the first definition per
                    // normalized reference, in document order.
                    if (definitions.lookup(definition.ref_text) != null) continue;
                    try definitions.add(definition);
                    try ordered.append(arena_allocator, definition);
                },
                else => {},
            }
        }

        return .{
            .allocator = allocator,
            .arena = arena,
            .source = source,
            .links = try ordered.toOwnedSlice(arena_allocator),
            .definitions = definitions,
        };
    }

    /// Port of `PasteLinksCopyMetadata.fromJSON`.
    pub fn fromJSON(allocator: Allocator, json: []const u8) !PasteLinksCopyMetadata {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        const parsed = try std.json.parseFromSliceLeaky(JsonMetadata, arena_allocator, json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        const source = try uri_mod.parse(arena_allocator, parsed.source);

        var definitions = LinkDefinitionSet.init(arena_allocator);
        errdefer definitions.deinit();
        var ordered: std.ArrayList(*const MdLinkDefinition) = .empty;
        errdefer ordered.deinit(arena_allocator);
        if (parsed.links) |json_links| {
            for (json_links) |json_definition_value| {
                const definition = try arena_allocator.create(MdLinkDefinition);
                definition.* = .{
                    .source = sourceFromJson(json_definition_value.source),
                    .ref_text = json_definition_value.ref.text,
                    .ref_range = rangeFromJson(json_definition_value.ref.range),
                    .href = try hrefFromJson(json_definition_value.href),
                };
                try definitions.add(definition);
                try ordered.append(arena_allocator, definition);
            }
        }

        return .{
            .allocator = allocator,
            .arena = arena,
            .source = source,
            .links = try ordered.toOwnedSlice(arena_allocator),
            .definitions = definitions,
        };
    }

    /// Port of `PasteLinksCopyMetadata.toJSON`.
    pub fn toJSON(self: *const PasteLinksCopyMetadata, allocator: Allocator) ![]u8 {
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const json_links = try scratch.alloc(JsonDefinition, self.links.len);
        for (self.links, 0..) |definition, index| json_links[index] = jsonDefinition(definition);

        const value = JsonMetadata{
            .source = try self.source.toString(scratch),
            .links = json_links,
        };
        return std.json.Stringify.valueAlloc(allocator, value, .{
            .emit_null_optional_fields = false,
        });
    }

    pub fn deinit(self: *PasteLinksCopyMetadata) void {
        self.definitions.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    /// Port of `metadata.links?.lookup(ref)`.
    pub fn lookup(self: *const PasteLinksCopyMetadata, ref: []const u8) ?*const MdLinkDefinition {
        return self.definitions.lookup(ref);
    }
};

// ─── Provider ───────────────────────────────────────────────────────────────

pub const MdUpdatePastedLinksProvider = struct {
    config: *const LsConfiguration,
    workspace: IWorkspace,

    pub fn init(config: *const LsConfiguration, workspace: IWorkspace) MdUpdatePastedLinksProvider {
        return .{ .config = config, .workspace = workspace };
    }

    /// Port of `prepareDocumentPaste`. Returns the JSON copy metadata owned by
    /// `allocator`.
    pub fn prepareDocumentPaste(
        self: *const MdUpdatePastedLinksProvider,
        allocator: Allocator,
        document: *const TextDocument,
    ) ![]u8 {
        var metadata = try PasteLinksCopyMetadata.fromDocument(allocator, self.workspace, document);
        defer metadata.deinit();
        return metadata.toJSON(allocator);
    }

    /// Port of `provideDocumentPasteEdits`. Returns owned replacement edits, or
    /// `null` when a normal text paste is sufficient.
    pub fn provideDocumentPasteEdits(
        self: *const MdUpdatePastedLinksProvider,
        allocator: Allocator,
        target_document: *const TextDocument,
        pastes: []const TextEdit,
        raw_copy_metadata: []const u8,
    ) !?[]TextEdit {
        var metadata = PasteLinksCopyMetadata.fromJSON(allocator, raw_copy_metadata) catch return null;
        defer metadata.deinit();

        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        // If pasting into same doc copied from, there's no need to rewrite
        // anything.
        const target_uri = try uri_mod.parse(scratch, target_document.uri);
        if (path_util.isSameResource(target_uri, metadata.source)) return null;

        // Bail early if there's nothing that looks like it could be a link in
        // the pasted text.
        var has_possible_link = false;
        for (pastes) |paste| {
            if (std.mem.indexOfScalar(u8, paste.new_text, ']') != null or
                std.mem.indexOfScalar(u8, paste.new_text, '<') != null)
            {
                has_possible_link = true;
                break;
            }
        }
        if (!has_possible_link) return null;

        const sorted_pastes = try sortPastes(scratch, target_document, pastes);

        // Find the links in the pasted text by applying the paste edits to an
        // in-memory document. Use `source` as the document URI to make sure
        // links are resolved in its context.
        const edited_text = try previewEdits(scratch, target_document, sorted_pastes);
        const edited_document = try TextDocument.init(
            scratch,
            try metadata.source.toString(scratch),
            "markdown",
            temp_doc_version,
            edited_text,
        );

        const all_links = try computeLinks(scratch, &edited_document, self.workspace);
        const pasted_ranges = try computedPastedRanges(scratch, sorted_pastes, target_document, &edited_document);

        var links_to_rewrite = std.array_list.Managed(*const MdLink).init(scratch);
        for (all_links.links) |*link| {
            if (!shouldRewriteLink(link, metadata.source)) continue;
            var in_pasted_range = false;
            for (pasted_ranges) |range| {
                if (range.containsRange(link.source().range)) {
                    in_pasted_range = true;
                    break;
                }
            }
            if (!in_pasted_range) continue;
            try links_to_rewrite.append(link);
        }
        support_sort.stable(*const MdLink, links_to_rewrite.items, {}, linkStartLessThan);

        // Generate edits.
        var new_definitions: std.ArrayList(*const MdLinkDefinition) = .empty;
        var rewrite_edits = std.array_list.Managed(TextEdit).init(scratch);
        for (links_to_rewrite.items) |link| {
            const href = linkHref(link);
            const source = link.source();
            switch (href) {
                .reference => |reference| {
                    // See if we've already added the definition.
                    if (findDefinition(new_definitions.items, reference.ref) != null) continue;

                    const original_ref = metadata.lookup(reference.ref) orelse continue;

                    // If there's an existing definition with the same exact
                    // ref, we don't need to add it again.
                    if (all_links.definitions.lookup(reference.ref)) |existing| {
                        if (std.mem.eql(u8, existing.source.href_text, original_ref.source.href_text)) continue;
                    }
                    try new_definitions.append(scratch, original_ref);
                },
                .internal => |internal| {
                    const has_fragment = source.href_fragment_range != null or internal.fragment.len > 0;
                    var new_path_text: []const u8 = "";
                    if (!path_util.isSameResource(target_uri, internal.path) or !has_fragment) {
                        const new_uri = try md_links.removeNewUriExtIfNeeded(
                            scratch,
                            self.config,
                            internal,
                            internal.path,
                        );
                        new_path_text = (try path_util.computeRelativePath(
                            scratch,
                            target_uri,
                            new_uri,
                            false,
                        )) orelse continue;
                    }

                    const new_href_text = if (has_fragment)
                        try std.fmt.allocPrint(scratch, "{s}#{s}", .{ new_path_text, internal.fragment })
                    else
                        new_path_text;

                    if (!std.mem.eql(u8, source.href_text, new_href_text)) {
                        if (!source.is_html_link and !source.is_angle_bracket_link and md_links.needsAngleBracketLink(new_href_text)) {
                            const escaped = try md_links.escapeForAngleBracketLink(scratch, new_href_text);
                            try rewrite_edits.append(.{
                                .range = source.href_range,
                                .new_text = try std.fmt.allocPrint(scratch, "<{s}>", .{escaped}),
                            });
                        } else {
                            try rewrite_edits.append(.{ .range = source.href_range, .new_text = new_href_text });
                        }
                    }
                },
                .external => {},
            }
        }

        // If nothing was rewritten we can just use normal text paste.
        if (rewrite_edits.items.len == 0 and new_definitions.items.len == 0) return null;

        // Sort rewrite edits by href range start so nested links (e.g.
        // `[![alt](img)](page)`) apply in monotonically increasing offset order.
        support_sort.stable(TextEdit, rewrite_edits.items, {}, editStartLessThan);

        // Generate a minimal set of edits for the pastes.
        var out_edits = std.array_list.Managed(TextEdit).init(scratch);
        const final_text = try previewEdits(scratch, &edited_document, rewrite_edits.items);
        const final_document = try TextDocument.init(
            scratch,
            edited_document.uri,
            "markdown",
            temp_doc_version,
            final_text,
        );

        var offset_adjustment: isize = 0;
        var rewrite_index: usize = 0;
        for (pasted_ranges, 0..) |paste_range, index| {
            // Adjust the range to account for the `rewrite_edits` that start
            // before this paste.
            while (rewrite_index < rewrite_edits.items.len and
                isBefore(rewrite_edits.items[rewrite_index].range.start, paste_range.start))
            {
                offset_adjustment += computeEditLengthChange(rewrite_edits.items[rewrite_index], &edited_document);
                rewrite_index += 1;
            }
            const start_offset = numbers.offsetClamped(
                edited_document.offsetAt(paste_range.start),
                offset_adjustment,
                final_document.text.len,
            );

            while (rewrite_index < rewrite_edits.items.len and
                isBeforeOrEqual(rewrite_edits.items[rewrite_index].range.end, paste_range.end))
            {
                offset_adjustment += computeEditLengthChange(rewrite_edits.items[rewrite_index], &edited_document);
                rewrite_index += 1;
            }
            const end_offset = numbers.offsetClamped(
                edited_document.offsetAt(paste_range.end),
                offset_adjustment,
                final_document.text.len,
            );

            const range = Range.fromPositions(
                final_document.positionAt(start_offset),
                final_document.positionAt(end_offset),
            );
            try out_edits.append(.{
                .range = sorted_pastes[index].range,
                .new_text = final_document.getText(range),
            });
        }

        // Add an edit that inserts new definitions.
        if (new_definitions.items.len > 0) {
            const target_links = try computeLinks(scratch, target_document, self.workspace);
            const existing_definitions = try collectDefinitions(scratch, target_links.links);
            const new_defs = try scratch.alloc(NewDefinition, new_definitions.items.len);
            for (new_definitions.items, 0..) |definition, index| {
                new_defs[index] = .{
                    .placeholder = definition.ref_text,
                    .definition_text = definition.source.href_text,
                };
            }
            try out_edits.append(try createAddDefinitionEdit(
                scratch,
                target_document,
                existing_definitions,
                new_defs,
            ));
        }

        return try cloneEdits(allocator, out_edits.items);
    }
};

// ─── Helpers ────────────────────────────────────────────────────────────────

fn computeLinks(allocator: Allocator, document: *const TextDocument, workspace: IWorkspace) !LinksInfo {
    var parsed = try parser_adapter.parse(allocator, document);
    defer parsed.deinit();
    return document_links.compute(allocator, document, &parsed.no_link_ranges, workspace);
}

fn editStartLessThan(_: void, left: TextEdit, right: TextEdit) bool {
    return isBefore(left.range.start, right.range.start);
}

fn shouldRewriteLink(link: *const MdLink, source_uri: URI) bool {
    const source = link.source();
    return switch (linkHref(link)) {
        // We only rewrite relative links and references.
        .reference => true,
        .internal => |internal| !std.mem.startsWith(u8, source.href_text, "/") and
            std.ascii.eqlIgnoreCase(internal.path.scheme, source_uri.scheme) and
            uri_mod.authoritiesEql(internal.path.authority, source_uri.authority),
        .external => false,
    };
}

fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |inline_link| inline_link.href,
        .definition => |definition| definition.href,
        .auto_link => |auto_link| .{ .external = auto_link.href },
    };
}

fn linkStartLessThan(_: void, left: *const MdLink, right: *const MdLink) bool {
    return isBefore(left.source().range.start, right.source().range.start);
}

fn findDefinition(
    definitions: []const *const MdLinkDefinition,
    ref: []const u8,
) ?*const MdLinkDefinition {
    const trimmed = std.mem.trim(u8, ref, js_whitespace);
    for (definitions) |definition| {
        if (std.ascii.eqlIgnoreCase(
            std.mem.trim(u8, definition.ref_text, js_whitespace),
            trimmed,
        )) return definition;
    }
    return null;
}

/// `Array.from(linkInfo.definitions)`: first definition per normalized ref, in
/// document order.
fn collectDefinitions(allocator: Allocator, links: []const MdLink) ![]const *const MdLinkDefinition {
    var definitions = LinkDefinitionSet.init(allocator);
    defer definitions.deinit();
    var ordered: std.ArrayList(*const MdLinkDefinition) = .empty;
    for (links) |*link| {
        switch (link.*) {
            .definition => |*definition| {
                if (definitions.lookup(definition.ref_text) != null) continue;
                try definitions.add(definition);
                try ordered.append(allocator, definition);
            },
            else => {},
        }
    }
    return ordered.toOwnedSlice(allocator);
}

fn isBeforeOrEqual(pos: Position, other: Position) bool {
    return !isBefore(other, pos);
}

fn computeEditLengthChange(edit: TextEdit, document: *const TextDocument) isize {
    const start = document.offsetAt(edit.range.start);
    const end = document.offsetAt(edit.range.end);
    return @as(isize, @intCast(edit.new_text.len)) - @as(isize, @intCast(end - start));
}

/// Upstream `Array.from(pastes).sort(...)`: stable order by target offset.
const SortPastesContext = struct {
    document: *const TextDocument,
    pastes: []const TextEdit,
};

fn pasteLessThan(context: SortPastesContext, left: usize, right: usize) bool {
    const left_offset = context.document.offsetAt(context.pastes[left].range.start);
    const right_offset = context.document.offsetAt(context.pastes[right].range.start);
    if (left_offset != right_offset) return left_offset < right_offset;
    return left < right;
}

fn sortPastes(allocator: Allocator, document: *const TextDocument, pastes: []const TextEdit) ![]TextEdit {
    const order = try allocator.alloc(usize, pastes.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    support_sort.unstable(usize, order, SortPastesContext{ .document = document, .pastes = pastes }, pasteLessThan);

    const sorted = try allocator.alloc(TextEdit, pastes.len);
    for (order, 0..) |paste_index, index| sorted[index] = pastes[paste_index];
    return sorted;
}

/// Port of `TextDocument.applyEdits` / `InMemoryDocument.previewEdits`.
fn previewEdits(allocator: Allocator, document: *const TextDocument, edits: []const TextEdit) ![]u8 {
    const order = try allocator.alloc(usize, edits.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    support_sort.unstable(usize, order, edits, editLessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var last_modified_offset: usize = 0;
    for (order) |index| {
        const edit = edits[index];
        var start = document.offsetAt(edit.range.start);
        var end = document.offsetAt(edit.range.end);
        if (end < start) std.mem.swap(usize, &start, &end);
        if (start < last_modified_offset) return error.OverlappingEdit;
        try out.appendSlice(allocator, document.text[last_modified_offset..start]);
        try out.appendSlice(allocator, edit.new_text);
        last_modified_offset = end;
    }
    try out.appendSlice(allocator, document.text[last_modified_offset..]);
    return out.toOwnedSlice(allocator);
}

fn editLessThan(edits: []const TextEdit, left: usize, right: usize) bool {
    const left_start = edits[left].range.start;
    const right_start = edits[right].range.start;
    if (left_start.line != right_start.line) return left_start.line < right_start.line;
    if (left_start.character != right_start.character) return left_start.character < right_start.character;
    return left < right;
}

/// Port of `#computedPastedRanges`.
fn computedPastedRanges(
    allocator: Allocator,
    sorted_pastes: []const TextEdit,
    target_document: *const TextDocument,
    edited_document: *const TextDocument,
) ![]Range {
    const ranges = try allocator.alloc(Range, sorted_pastes.len);
    var offset_adjustment: isize = 0;
    for (sorted_pastes, 0..) |paste, index| {
        const original_start_offset = target_document.offsetAt(paste.range.start);
        const original_end_offset = target_document.offsetAt(paste.range.end);

        const start_offset = numbers.offsetClamped(
            original_start_offset,
            offset_adjustment,
            edited_document.text.len,
        );
        const end_offset = numbers.offsetClamped(
            start_offset,
            @intCast(paste.new_text.len),
            edited_document.text.len,
        );
        ranges[index] = Range.fromPositions(
            edited_document.positionAt(start_offset),
            edited_document.positionAt(end_offset),
        );

        offset_adjustment += @as(isize, @intCast(paste.new_text.len)) -
            @as(isize, @intCast(original_end_offset - original_start_offset));
    }
    return ranges;
}

fn cloneEdits(allocator: Allocator, edits: []const TextEdit) ![]TextEdit {
    const result = try allocator.alloc(TextEdit, edits.len);
    errdefer allocator.free(result);
    var written: usize = 0;
    errdefer {
        for (result[0..written]) |edit| {
            if (edit.new_text.len > 0) allocator.free(edit.new_text);
        }
    }
    for (edits, 0..) |edit, index| {
        result[index] = .{
            .range = edit.range,
            .new_text = try allocator.dupe(u8, edit.new_text),
        };
        written += 1;
    }
    return result;
}

/// Convenience for callers: release every edit and the enclosing slice.
pub fn deinitEdits(allocator: Allocator, edits: []TextEdit) void {
    for (edits) |edit| {
        if (edit.new_text.len > 0) allocator.free(edit.new_text);
    }
    if (edits.len > 0) allocator.free(edits);
}

const testing = @import("std").testing;

test "update pasted links: insertions at the same offset keep input order" {
    const allocator = testing.allocator;
    var document = try TextDocument.init(allocator, "file:///workspace/doc.md", "markdown", 1, "-");
    defer document.deinit();

    const letters = "aAbBcCdDeEfFgGhHiIjJkKlLmMnNoOpP";
    var edits: [letters.len]TextEdit = undefined;
    for (&edits, 0..) |*edit, i| {
        const column = i % 2;
        edit.* = .{ .range = Range.create(0, column, 0, column), .new_text = letters[i..][0..1] };
    }

    const sorted = try sortPastes(allocator, &document, &edits);
    defer allocator.free(sorted);
    for (sorted, "abcdefghijklmnopABCDEFGHIJKLMNOP") |edit, letter| {
        try testing.expectEqual(letter, edit.new_text[0]);
    }
    const preview = try previewEdits(allocator, &document, &edits);
    defer allocator.free(preview);
    try testing.expectEqualStrings("abcdefghijklmnop-ABCDEFGHIJKLMNOP", preview);
}

test "update pasted links: metadata JSON round trips source and definitions" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var document = try TextDocument.init(arena, "file:///workspace/sub/other.md", "markdown", 1, "[ref]: ./file.md\n");
    var parsed = try parser_adapter.parse(arena, &document);
    defer parsed.deinit();
    var info = try document_links.compute(arena, &document, &parsed.no_link_ranges, workspace_mod.empty_workspace);
    defer info.deinit();
    var links = std.array_list.Managed(*const MdLinkDefinition).init(arena);
    for (info.links) |*link| {
        switch (link.*) {
            .definition => |*definition| try links.append(definition),
            else => {},
        }
    }

    var metadata = try PasteLinksCopyMetadata.fromDocument(allocator, workspace_mod.empty_workspace, &document);
    defer metadata.deinit();
    try testing.expect(metadata.lookup(" REF ") != null);

    const json = try metadata.toJSON(allocator);
    defer allocator.free(json);

    var restored = try PasteLinksCopyMetadata.fromJSON(allocator, json);
    defer restored.deinit();
    try testing.expectEqualStrings("file:///workspace/sub/other.md", try restored.source.toString(arena));
    const definition = restored.lookup("ref") orelse return error.TestExpectedDefinition;
    try testing.expectEqualStrings("./file.md", definition.source.href_text);
    try testing.expectEqualStrings("ref", document.getText(definition.ref_range));
}

test "update pasted links: wrong metadata is rejected by the provider" {
    const allocator = testing.allocator;
    var document = try TextDocument.init(allocator, "file:///workspace/doc.md", "markdown", 1, "");
    defer document.deinit();
    const config = LsConfiguration{};
    const provider = MdUpdatePastedLinksProvider.init(&config, workspace_mod.empty_workspace);
    try testing.expect((try provider.provideDocumentPasteEdits(allocator, &document, &.{}, "not json")) == null);
}
