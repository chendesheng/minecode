// Port of `vscode-markdown-languageservice/src/languageFeatures/pathCompletions.ts`.
//
// Native adaptations:
// - synchronous API. `provideCompletionItems` returns an owned
//   `CompletionList`; `CompletionList.deinit` releases every owned label,
//   insert/display string and the item array.
// - `markdown.suggest.paths.enabled` and
//   `markdown.suggest.paths.includeWorkspaceHeaderCompletions` are evaluated
//   in the provider (`PathCompletionOptions`) after the workbench resolves
//   their resource-scoped values; this module owns the setting-to-enum mapping.
// - workspace header completions enumerate the workspace folders through
//   `IWorkspace.readDirectory` instead of `getAllMarkdownDocuments` and
//   `MdWorkspaceInfoCache`; the native workspace contract currently exposes
//   directory listing, open and stat only.
// - HTML `id` entries come from the extended native table of contents, whose
//   narrow HTML scanner replaces `node-html-parser`.
// - positions use UTF-8 byte columns. URI paths are stored decoded; link
//   prefixes are percent-decoded when resolved and re-encoded for insert text.
// - `util/mdBuilder.ts` and `util/media.ts` are not ported; the small
//   documentation builders they provide are kept local to this feature.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const document_link = @import("../types/documentLink.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocEntry = toc_mod.TocEntry;
const link_features = @import("documentLinks.zig");
const md_links = @import("../util/mdLinks.zig");
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const Schemes = uri_mod.Schemes;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const parser_adapter = @import("../../../parserAdapter.zig");

/// Controls if header completions for other files in the workspace are
/// returned. Port of the upstream enum of the same name.
pub const IncludeWorkspaceHeaderCompletions = enum {
    /// Never return workspace header completions.
    never,
    /// Return workspace header completions after `##` is typed.
    on_double_hash,
    /// Return workspace header completions after `#` or `##`.
    on_single_or_double_hash,
};

/// Maps the `markdown.suggest.paths.includeWorkspaceHeaderCompletions`
/// setting to the upstream enum. Missing or unknown values keep the upstream
/// default (`onDoubleHash`), mirroring
/// `workspace.getConfiguration(...).get(setting, default)`.
pub fn includeWorkspaceHeaderCompletionsFromSetting(value: ?[]const u8) IncludeWorkspaceHeaderCompletions {
    const text = value orelse return .on_double_hash;
    if (std.mem.eql(u8, text, "never")) return .never;
    if (std.mem.eql(u8, text, "onDoubleHash")) return .on_double_hash;
    if (std.mem.eql(u8, text, "onSingleOrDoubleHash")) return .on_single_or_double_hash;
    return .on_double_hash;
}

/// Native options replacing upstream `PathCompletionOptions` plus the
/// `markdown.suggest.paths.enabled` server setting.
pub const PathCompletionOptions = struct {
    include_workspace_header_completions: IncludeWorkspaceHeaderCompletions = .never,
    /// Native mapping of `markdown.suggest.paths.enabled`.
    enabled: bool = true,
};

pub const CompletionItemKind = enum { reference, value, folder, file };

pub const TextEdit = struct {
    new_text: []u8,
    insert: Range,
    replace: Range,
};

pub const CompletionItem = struct {
    kind: CompletionItemKind,
    label: []u8,
    detail: ?[]u8 = null,
    documentation: ?[]u8 = null,
    filter_text: ?[]u8 = null,
    sort_text: ?[]u8 = null,
    label_description: ?[]u8 = null,
    text_edit: TextEdit,
    trigger_suggest: bool = false,

    pub fn deinit(self: *CompletionItem, allocator: Allocator) void {
        allocator.free(self.label);
        if (self.detail) |value| allocator.free(value);
        if (self.documentation) |value| allocator.free(value);
        if (self.filter_text) |value| allocator.free(value);
        if (self.sort_text) |value| allocator.free(value);
        if (self.label_description) |value| allocator.free(value);
        allocator.free(self.text_edit.new_text);
        self.* = undefined;
    }
};

pub const CompletionList = struct {
    arena: std.heap.ArenaAllocator,
    items: []CompletionItem,

    pub fn deinit(self: *CompletionList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const CompletionContextKind = enum {
    /// `[...](|)`
    link,
    /// `[...][|]`
    reference_link,
    /// `[]: |`
    link_definition,
    /// `<img src="|">`
    html_attribute,
};

const AnchorContext = struct {
    /// Link text before the `#`. For `[text](xy#z|abc)` this is `xy`.
    before_anchor: []const u8,
    /// Anchor text before the current position. For `[text](xy#z|abc)` this is `z`.
    anchor_prefix: []const u8,
};

const PathCompletionContext = struct {
    kind: CompletionContextKind,
    /// Text of the link before the current position: `xy#z` in `[text](xy#z|abc)`.
    link_prefix: []const u8,
    /// Position of the start of the link target.
    link_text_start_position: Position,
    /// Text of the link after the current position.
    link_suffix: []const u8,
    anchor_info: ?AnchorContext = null,
    is_angle_bracket_path: bool = false,
    is_image_link: bool = false,
};

const sort_texts = struct {
    const local_header = "1";
    const workspace_header = "2";
};

/// Adds path completions in markdown files. Port of `MdPathCompletionProvider`.
pub const MdPathCompletionProvider = struct {
    allocator: Allocator,
    configuration: *const LsConfiguration,
    workspace: IWorkspace,
    toc_resolver: toc_mod.Resolver = .{},
    cached_document: ?*const TextDocument = null,
    cached_toc: ?*const TableOfContents = null,

    pub fn init(
        allocator: Allocator,
        configuration: *const LsConfiguration,
        workspace: IWorkspace,
        toc_resolver: toc_mod.Resolver,
    ) MdPathCompletionProvider {
        return .{
            .allocator = allocator,
            .configuration = configuration,
            .workspace = workspace,
            .toc_resolver = toc_resolver,
        };
    }

    pub fn provideCompletionItems(
        self: *MdPathCompletionProvider,
        document: *const TextDocument,
        position: Position,
        options: PathCompletionOptions,
    ) !CompletionList {
        const backing = self.allocator;
        var out_arena_state = std.heap.ArenaAllocator.init(backing);
        errdefer out_arena_state.deinit();
        if (!options.enabled) return .{ .arena = out_arena_state, .items = &.{} };

        const context = self.getPathCompletionContext(document, position) orelse
            return .{ .arena = out_arena_state, .items = &.{} };

        var scratch_state = std.heap.ArenaAllocator.init(backing);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const out_alloc = out_arena_state.allocator();
        self.allocator = out_alloc;
        defer self.allocator = backing;

        var items = std.array_list.Managed(CompletionItem).init(out_alloc);
        try self.provideItems(scratch, document, position, &context, options, &items);
        return .{ .arena = out_arena_state, .items = items.items };
    }

    fn provideItems(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        options: PathCompletionOptions,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        switch (context.kind) {
            .reference_link => {
                try self.provideReferenceSuggestions(arena, document, position, context, items);
                return;
            },
            .link_definition, .link, .html_attribute => {
                if (!context.is_image_link) {
                    const include_workspace_single = options.include_workspace_header_completions == .on_single_or_double_hash;
                    const include_workspace_double = options.include_workspace_header_completions == .on_double_hash or
                        options.include_workspace_header_completions == .on_single_or_double_hash;
                    if ((std.mem.startsWith(u8, context.link_prefix, "#") and include_workspace_single) or
                        (std.mem.startsWith(u8, context.link_prefix, "##") and include_workspace_double))
                    {
                        const insertion_range = Range.fromPositions(context.link_text_start_position, position);
                        try self.provideWorkspaceHeaderSuggestions(arena, document, position, context, insertion_range, items);
                        return;
                    }

                    const is_anchor_in_current_doc = if (context.anchor_info) |anchor|
                        anchor.before_anchor.len == 0
                    else
                        false;

                    // Add anchor #links in current doc.
                    if (context.link_prefix.len == 0 or is_anchor_in_current_doc) {
                        const insertion_range = Range.fromPositions(context.link_text_start_position, position);
                        try self.provideHeaderSuggestions(arena, document, position, context, insertion_range, items);
                    }

                    if (!is_anchor_in_current_doc) {
                        if (context.anchor_info) |anchor| {
                            // Anchor to a different document.
                            const raw_uri = try self.resolveReference(arena, document, anchor.before_anchor);
                            if (raw_uri) |resource| {
                                var other_doc = (workspace_mod.openLinkToMarkdownFile(
                                    self.configuration,
                                    self.workspace,
                                    arena,
                                    resource,
                                ) catch null) orelse return;
                                defer other_doc.deinit();
                                const anchor_start = position.translate(
                                    0,
                                    -@as(isize, @intCast(anchor.anchor_prefix.len + 1)),
                                );
                                const range = Range.fromPositions(anchor_start, position);
                                try self.provideHeaderSuggestionsForDocument(
                                    arena,
                                    &other_doc.document,
                                    position,
                                    context,
                                    range,
                                    false,
                                    items,
                                );
                            }
                        } else {
                            // Normal path suggestions.
                            try self.providePathSuggestions(arena, document, position, context, items);
                        }
                    }
                } else {
                    // Image links only get path suggestions, not header/anchor
                    // completions.
                    if (context.anchor_info == null and !std.mem.startsWith(u8, context.link_prefix, "#")) {
                        try self.providePathSuggestions(arena, document, position, context, items);
                    }
                }
            },
        }
    }

    // ─── Context detection ──────────────────────────────────────────────────

    fn getPathCompletionContext(
        self: *MdPathCompletionProvider,
        document: *const TextDocument,
        position: Position,
    ) ?PathCompletionContext {
        _ = self;
        const line = document.getLine(position.line);
        const character = @min(position.character, line.len);
        const line_prefix_text = line[0..character];
        const line_suffix_text = line[character..];

        if (matchHtmlAttribute(line_prefix_text)) |attribute| {
            const valid_attrs = htmlTagPathAttrs(attribute.tag) orelse return null;
            var valid = false;
            for (valid_attrs) |attr| {
                if (std.ascii.eqlIgnoreCase(attr, attribute.attr)) {
                    valid = true;
                    break;
                }
            }
            if (!valid) return null;

            if (refLooksLikeUrl(attribute.link)) return null;
            const suffix = htmlAttributeSuffix(line_suffix_text);
            return createCompletionContext(.html_attribute, position, attribute.link, suffix, false, false);
        }

        if (matchLinkStart(line_prefix_text)) |link| {
            if (refLooksLikeUrl(link.prefix)) return null;
            const is_image_link = link.start_index > 0 and line_prefix_text[link.start_index - 1] == '!';
            const suffix = linkSuffix(line_suffix_text);
            return createCompletionContext(.link, position, link.prefix, suffix, link.is_angle_bracket, is_image_link);
        }

        if (matchDefinition(line_prefix_text)) |destination| {
            const is_angle_bracket_link = destination.len > 0 and destination[0] == '<';
            const prefix = if (is_angle_bracket_link) destination[1..] else destination;
            if (refLooksLikeUrl(prefix)) return null;
            const suffix = definitionSuffix(line_suffix_text);
            return createCompletionContext(.link_definition, position, prefix, suffix, is_angle_bracket_link, false);
        }

        if (matchReferenceLinkStart(line_prefix_text)) |prefix| {
            return createCompletionContext(
                .reference_link,
                position,
                prefix,
                referenceSuffix(line_suffix_text),
                false,
                false,
            );
        }

        if (matchShorthandReference(line_prefix_text)) |prefix| {
            return createCompletionContext(
                .reference_link,
                position,
                prefix,
                referenceSuffix(line_suffix_text),
                false,
                false,
            );
        }

        return null;
    }

    // ─── Reference link completions ─────────────────────────────────────────

    fn provideReferenceSuggestions(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        const insertion_range = Range.fromPositions(context.link_text_start_position, position);
        const replacement_range = Range.fromPositions(
            insertion_range.start,
            position.translate(0, @intCast(context.link_suffix.len)),
        );

        const info = self.computeLinks(arena, document) catch return;

        var seen = std.StringHashMap(void).init(arena);
        for (info.links) |*link| {
            switch (link.*) {
                .definition => |*definition| {
                    const key = try document_link.normalizeReference(arena, definition.ref_text);
                    if (seen.contains(key)) continue;
                    try seen.put(key, {});

                    const detail = try std.fmt.allocPrint(arena, "Reference link '{s}'", .{definition.ref_text});
                    try appendItem(items, self.allocator, try makeItem(
                        self.allocator,
                        .reference,
                        definition.ref_text,
                        detail,
                        definition.ref_text,
                        insertion_range,
                        replacement_range,
                        null,
                        null,
                        null,
                        null,
                        false,
                    ));
                },
                else => {},
            }
        }
    }

    // ─── Header completions ─────────────────────────────────────────────────

    fn provideHeaderSuggestions(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        insertion_range: Range,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        try self.provideHeaderSuggestionsForDocument(
            arena,
            document,
            position,
            context,
            insertion_range,
            true,
            items,
        );
    }

    fn provideHeaderSuggestionsForDocument(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        insertion_range: Range,
        include_html_ids: bool,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        var toc = try self.computeLocalToc(arena, document, include_html_ids);
        defer toc.deinit();

        const replacement_range = Range.fromPositions(
            insertion_range.start,
            position.translate(0, @intCast(context.link_suffix.len)),
        );
        var index: usize = 0;
        while (toc.entryAt(index)) |entry| : (index += 1) {
            try appendItem(items, self.allocator, try self.createTocCompletion(arena, entry, insertion_range, replacement_range, ""));
        }
    }

    /// Suggestions for headers across all markdown files in the workspace.
    fn provideWorkspaceHeaderSuggestions(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        insertion_range: Range,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        var tocs = std.array_list.Managed(WorkspaceToc).init(arena);
        defer for (tocs.items) |*entry| entry.toc.deinit();
        const document_uri = try uri_mod.parse(arena, document.uri);
        try self.collectWorkspaceTocs(arena, document, document_uri, &tocs);

        const replacement_range = Range.fromPositions(
            insertion_range.start,
            position.translate(0, @intCast(context.link_suffix.len)),
        );

        for (tocs.items) |*workspace_toc| {
            const is_header_in_current_document = path_util.isSameResource(workspace_toc.uri, document_uri);
            const effective_toc: *const TableOfContents = &workspace_toc.toc;

            const raw_path: []const u8 = if (is_header_in_current_document)
                ""
            else
                (try path_util.computeRelativePath(arena, document_uri, workspace_toc.uri, false)) orelse continue;

            const normalized_path = try self.normalizeFileNameCompletion(raw_path);
            const path = try self.getPathInsertText(arena, context, normalized_path);

            var index: usize = 0;
            while (effective_toc.entryAt(index)) |entry| : (index += 1) {
                var item = try self.createTocCompletion(arena, entry, insertion_range, replacement_range, path);
                errdefer item.deinit(self.allocator);

                item.filter_text = try self.allocator.dupe(
                    u8,
                    try std.fmt.allocPrint(arena, "#{s}", .{item.label}),
                );
                item.sort_text = try self.allocator.dupe(
                    u8,
                    if (is_header_in_current_document) sort_texts.local_header else sort_texts.workspace_header,
                );

                if (!is_header_in_current_document and path.len > 0) {
                    const detail = switch (entry) {
                        .header => |header| blk: {
                            var declaration: std.ArrayList(u8) = .empty;
                            for (0..header.level) |_| try declaration.append(arena, '#');
                            try declaration.append(arena, ' ');
                            try declaration.appendSlice(arena, header.text);
                            break :blk try std.fmt.allocPrint(arena, "Link to '{s}' in '{s}'", .{ declaration.items, path });
                        },
                        .html_id => |html_id| try std.fmt.allocPrint(arena, "Link to HTML id '{s}' in '{s}'", .{ html_id.text, path }),
                    };
                    try self.replaceOwned(&item.detail, detail);
                    const description = try self.allocator.dupe(u8, path);
                    if (item.label_description) |old| self.allocator.free(old);
                    item.label_description = description;
                }

                try items.append(item);
            }
        }
    }

    fn createTocCompletion(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        entry: TocEntry,
        insertion_range: Range,
        replacement_range: Range,
        file_path: []const u8,
    ) !CompletionItem {
        const decoded_slug = try tryDecodeUriComponent(arena, entry.slug());
        const label = try std.fmt.allocPrint(arena, "#{s}", .{decoded_slug});
        const new_text = try std.fmt.allocPrint(arena, "{s}#{s}", .{ file_path, decoded_slug });

        switch (entry) {
            .header => |header| {
                var declaration: std.ArrayList(u8) = .empty;
                for (0..header.level) |_| try declaration.append(arena, '#');
                try declaration.append(arena, ' ');
                try declaration.appendSlice(arena, header.text);
                const detail = try std.fmt.allocPrint(arena, "Link to '{s}'", .{declaration.items});
                return makeItem(
                    self.allocator,
                    .reference,
                    label,
                    detail,
                    new_text,
                    insertion_range,
                    replacement_range,
                    null,
                    null,
                    null,
                    null,
                    false,
                );
            },
            .html_id => |html_id| {
                const detail = try std.fmt.allocPrint(arena, "Link to HTML id '{s}'", .{html_id.text});
                return makeItem(
                    self.allocator,
                    .value,
                    label,
                    detail,
                    new_text,
                    insertion_range,
                    replacement_range,
                    null,
                    null,
                    null,
                    null,
                    false,
                );
            },
        }
    }

    // ─── Path completions ───────────────────────────────────────────────────

    fn providePathSuggestions(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        position: Position,
        context: *const PathCompletionContext,
        items: *std.array_list.Managed(CompletionItem),
    ) !void {
        const last_slash = std.mem.lastIndexOfAny(u8, context.link_prefix, "/\\");
        const value_before_last_slash = if (last_slash) |index| context.link_prefix[0 .. index + 1] else "";
        const parent_dir_ref = if (value_before_last_slash.len > 0)
            try tryDecodeUriComponent(arena, value_before_last_slash)
        else
            ".";
        const parent_dir = (try self.resolveReference(arena, document, parent_dir_ref)) orelse return;

        const path_segment_delta = @as(isize, @intCast(value_before_last_slash.len)) -
            @as(isize, @intCast(context.link_prefix.len));
        const path_segment_start = position.translate(0, path_segment_delta);
        const insertion_range = Range.fromPositions(path_segment_start, position);
        const replacement_range = Range.fromPositions(
            path_segment_start,
            position.translate(0, @intCast(context.link_suffix.len)),
        );

        const directory_entries = self.workspace.readDirectory(arena, parent_dir) catch return;
        const exclude_matcher = config_mod.ExcludeMatcher.init(arena, self.configuration);

        for (directory_entries) |directory_entry| {
            if (directory_entry.name.len == 0) continue;
            const resource = try uri_mod.joinPath(arena, parent_dir, directory_entry.name);
            if (exclude_matcher.isExcluded(resource)) continue;

            var name = directory_entry.name;
            const is_dir = directory_entry.stat.is_directory;
            if (!is_dir) name = try self.normalizeFileNameCompletion(name);

            const escaped_name = try self.getPathInsertText(arena, context, name);
            const new_text = if (is_dir)
                try std.fmt.allocPrint(arena, "{s}/", .{escaped_name})
            else
                escaped_name;
            const label = if (is_dir)
                try std.fmt.allocPrint(arena, "{s}/", .{name})
            else
                name;
            const detail = try std.fmt.allocPrint(arena, "Link to '{s}'", .{label});
            const documentation = try self.getPathDocumentation(arena, resource, directory_entry.stat);

            try appendItem(items, self.allocator, try makeItem(
                self.allocator,
                if (is_dir) .folder else .file,
                label,
                detail,
                new_text,
                insertion_range,
                replacement_range,
                documentation,
                null,
                null,
                null,
                is_dir,
            ));
        }
    }

    fn getPathDocumentation(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        resource: URI,
        stat: workspace_mod.FileStat,
    ) ![]const u8 {
        var documentation: std.ArrayList(u8) = .empty;
        if (stat.is_directory) {
            const text = try std.fmt.allocPrint(arena, "{s}/", .{resource.path});
            try appendInlineCode(arena, &documentation, text);
        } else {
            try appendCodeLink(arena, &documentation, resource);
            const extension = uri_mod.extname(resource);
            if (config_mod.isImageFileExtension(self.configuration, extension)) {
                try documentation.appendSlice(arena, "\n\n");
                try appendImageLink(arena, &documentation, resource, "Linked image", 300);
            } else if (std.ascii.eqlIgnoreCase(stripExtensionDot(extension), "mp4")) {
                try documentation.appendSlice(arena, "\n\n");
                try appendVideo(arena, &documentation, resource, 300);
            }
        }
        return documentation.toOwnedSlice(arena);
    }

    fn normalizeFileNameCompletion(
        self: *MdPathCompletionProvider,
        name: []const u8,
    ) ![]const u8 {
        if (self.configuration.preferred_md_path_extension_style == .remove_extension) {
            if (path_util.looksLikeMarkdownFilePath(self.configuration, name)) {
                const extension = fileNameExtension(name);
                return name[0 .. name.len - extension.len];
            }
        }
        return name;
    }

    fn getPathInsertText(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        context: *const PathCompletionContext,
        name: []const u8,
    ) ![]const u8 {
        _ = self;
        // If the path has a literal `%` in it, encode it to prevent it being
        // incorrectly decoded.
        var percent_encoded: std.ArrayList(u8) = .empty;
        for (name) |byte| {
            if (byte == '%') {
                try percent_encoded.appendSlice(arena, "%25");
            } else {
                try percent_encoded.append(arena, byte);
            }
        }
        const value = percent_encoded.items;

        if (context.kind == .html_attribute) {
            return replaceAll(arena, value, &.{
                .{ "\"", "&quot;" },
                .{ "'", "&apos;" },
            });
        }

        if (context.is_angle_bracket_path) {
            return md_links.escapeForAngleBracketLink(arena, value);
        }

        var paren_escaped: []const u8 = value;
        if (!md_links.hasBalancedParens(value)) {
            paren_escaped = try replaceAll(arena, value, &.{
                .{ "(", "\\(" },
                .{ ")", "\\)" },
            });
        }

        return replaceAll(arena, paren_escaped, &.{.{ " ", "%20" }});
    }

    // ─── Resolution ─────────────────────────────────────────────────────────

    fn resolveReference(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        ref: []const u8,
    ) !?URI {
        const doc_uri = try self.getFileUriOfTextDocument(arena, document);
        const normalized_ref = if (std.mem.indexOfScalar(u8, ref, '\\') != null) blk: {
            const copy = try arena.dupe(u8, ref);
            for (copy) |*byte| if (byte.* == '\\') {
                byte.* = '/';
            };
            break :blk copy;
        } else ref;

        if (normalized_ref.len > 0 and normalized_ref[0] == '/') {
            if (workspace_mod.getWorkspaceFolder(arena, self.workspace, doc_uri)) |workspace_folder| {
                return try uri_mod.joinPath(arena, workspace_folder, normalized_ref);
            }
            if (uri_mod.schemesEql(doc_uri.scheme, Schemes.untitled)) return null;
            return try self.resolvePath(arena, doc_uri, normalized_ref);
        }

        if (uri_mod.schemesEql(doc_uri.scheme, Schemes.untitled)) {
            const workspace_folder = workspace_mod.getWorkspaceFolder(arena, self.workspace, doc_uri) orelse return null;
            return try uri_mod.joinPath(arena, workspace_folder, normalized_ref);
        }

        return try self.resolvePath(arena, doc_uri, normalized_ref);
    }

    fn resolvePath(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        root: URI,
        ref: []const u8,
    ) !URI {
        _ = self;
        const base_path = if (uri_mod.schemesEql(root.scheme, Schemes.file))
            try uri_mod.fsPath(arena, root)
        else
            root.path;
        var resolved: []const u8 = undefined;
        if (ref.len > 0 and ref[0] == '/') {
            resolved = try uri_mod.normalizePosix(arena, ref);
        } else {
            const base_dir = try uri_mod.posixDirname(arena, base_path);
            const combined = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base_dir, ref });
            resolved = try uri_mod.normalizePosix(arena, combined);
        }
        return root.withPath(resolved);
    }

    fn getFileUriOfTextDocument(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
    ) !URI {
        const document_uri = try uri_mod.parse(arena, document.uri);
        if (self.workspace.containingDocument(document_uri)) |context| {
            return context.uri;
        }
        return document_uri;
    }

    // ─── Local analysis and workspace enumeration ───────────────────────────

    fn computeLocalToc(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
        include_html_ids: bool,
    ) !TableOfContents {
        if (self.cached_toc) |cached| {
            if (self.cached_document == document) {
                var copy = cached.*;
                copy.allocator = arena;
                copy.arena = std.heap.ArenaAllocator.init(arena);
                return copy;
            }
        }
        var parsed = try parser_adapter.parse(arena, document);
        defer parsed.deinit();
        return toc_mod.createWithOptions(arena, parsed.tokens, document, .{
            .include_html_ids = include_html_ids,
            .no_link_ranges = &parsed.no_link_ranges,
        });
    }

    fn computeLinks(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        document: *const TextDocument,
    ) !link_features.LinksInfo {
        var parsed = try parser_adapter.parse(arena, document);
        defer parsed.deinit();
        return link_features.compute(arena, document, &parsed.no_link_ranges, self.workspace);
    }

    const WorkspaceToc = struct {
        uri: URI,
        toc: TableOfContents,
    };

    fn collectWorkspaceTocs(
        self: *MdPathCompletionProvider,
        arena: Allocator,
        current_document: *const TextDocument,
        current_uri: URI,
        tocs: *std.array_list.Managed(WorkspaceToc),
    ) !void {
        var seen = std.StringHashMap(void).init(arena);
        const current_key = try current_uri.resourceKey(arena);
        const exclude_matcher = config_mod.ExcludeMatcher.init(arena, self.configuration);

        const all_docs = if (self.workspace.get_all_markdown_documents != null)
            try self.workspace.getAllMarkdownDocuments(arena)
        else
            try workspace_mod.collectMarkdownDocuments(self.workspace, arena, self.configuration);

        var included_current = false;
        for (all_docs) |doc_uri_text| {
            const resource = uri_mod.parse(arena, doc_uri_text) catch continue;
            const key = resource.resourceKey(arena) catch continue;
            const result = try seen.getOrPut(key);
            if (result.found_existing) continue;

            if (std.mem.eql(u8, key, current_key)) {
                included_current = true;
                try tocs.append(.{ .uri = current_uri, .toc = try self.computeLocalToc(arena, current_document, true) });
                continue;
            }
            if (exclude_matcher.isExcluded(resource)) continue;
            const resolved = self.toc_resolver.resolve(arena, resource) catch null;
            if (resolved) |value| {
                try tocs.append(.{ .uri = resource, .toc = value.toc });
            }
        }
        if (!included_current) {
            try tocs.append(.{ .uri = current_uri, .toc = try self.computeLocalToc(arena, current_document, true) });
        }
    }

    fn replaceOwned(self: *MdPathCompletionProvider, target: *?[]u8, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        if (target.*) |old| self.allocator.free(old);
        target.* = owned;
    }
};

// ─── Completion item allocation ─────────────────────────────────────────────

/// Appends an owned item, releasing it if growth of the item list fails.
fn appendItem(
    items: *std.array_list.Managed(CompletionItem),
    allocator: Allocator,
    item: CompletionItem,
) !void {
    var owned = item;
    errdefer owned.deinit(allocator);
    try items.append(owned);
}

fn makeItem(
    allocator: Allocator,
    kind: CompletionItemKind,
    label: []const u8,
    detail: ?[]const u8,
    new_text: []const u8,
    insert: Range,
    replace: Range,
    documentation: ?[]const u8,
    filter_text: ?[]const u8,
    sort_text: ?[]const u8,
    label_description: ?[]const u8,
    trigger_suggest: bool,
) !CompletionItem {
    const owned_label = try allocator.dupe(u8, label);
    errdefer allocator.free(owned_label);
    const owned_new_text = try allocator.dupe(u8, new_text);
    errdefer allocator.free(owned_new_text);

    const owned_detail = try dupeOptional(allocator, detail);
    errdefer freeOptional(allocator, owned_detail);
    const owned_documentation = try dupeOptional(allocator, documentation);
    errdefer freeOptional(allocator, owned_documentation);
    const owned_filter_text = try dupeOptional(allocator, filter_text);
    errdefer freeOptional(allocator, owned_filter_text);
    const owned_sort_text = try dupeOptional(allocator, sort_text);
    errdefer freeOptional(allocator, owned_sort_text);
    const owned_label_description = try dupeOptional(allocator, label_description);
    errdefer freeOptional(allocator, owned_label_description);

    return .{
        .kind = kind,
        .label = owned_label,
        .detail = owned_detail,
        .documentation = owned_documentation,
        .filter_text = owned_filter_text,
        .sort_text = owned_sort_text,
        .label_description = owned_label_description,
        .text_edit = .{
            .new_text = owned_new_text,
            .insert = insert,
            .replace = replace,
        },
        .trigger_suggest = trigger_suggest,
    };
}

fn dupeOptional(allocator: Allocator, value: ?[]const u8) !?[]u8 {
    if (value) |text| return try allocator.dupe(u8, text);
    return null;
}

fn freeOptional(allocator: Allocator, value: ?[]u8) void {
    if (value) |text| allocator.free(text);
}

// ─── Context matchers ───────────────────────────────────────────────────────

const LinkStartMatch = struct {
    prefix: []const u8,
    start_index: usize,
    is_angle_bracket: bool,
};

/// Port of `#linkStartPattern`:
/// `\[(?:[^\[\]\\]|\\.|\[[^\[\]]*\])*\]\(\s*(<[^\)>]*|[^\s\(\)]*)$`.
fn matchLinkStart(line_prefix_text: []const u8) ?LinkStartMatch {
    var start: usize = 0;
    while (start < line_prefix_text.len) : (start += 1) {
        if (line_prefix_text[start] != '[') continue;
        if (matchLinkStartAt(line_prefix_text, start)) |match| return match;
    }
    return null;
}

fn matchLinkStartAt(text: []const u8, start: usize) ?LinkStartMatch {
    var index = start + 1;
    while (index < text.len) {
        const byte = text[index];
        if (byte == ']') break;
        if (byte == '\\') {
            if (index + 1 >= text.len) return null;
            index += 2;
            continue;
        }
        if (byte == '[') {
            var close = index + 1;
            while (close < text.len and text[close] != '[' and text[close] != ']') close += 1;
            if (close >= text.len or text[close] != ']') return null;
            index = close + 1;
            continue;
        }
        index += 1;
    }
    if (index >= text.len or text[index] != ']') return null;
    index += 1;
    if (index >= text.len or text[index] != '(') return null;
    index += 1;
    while (index < text.len and isJsWhitespace(text[index])) index += 1;

    if (index < text.len and text[index] == '<') {
        const destination = text[index..];
        for (destination) |byte| {
            if (byte == ')' or byte == '>') return null;
        }
        return .{
            .prefix = text[index + 1 ..],
            .start_index = start,
            .is_angle_bracket = true,
        };
    }

    const destination = text[index..];
    for (destination) |byte| {
        if (isJsWhitespace(byte) or byte == '(' or byte == ')') return null;
    }
    return .{ .prefix = destination, .start_index = start, .is_angle_bracket = false };
}

/// Port of `#referenceLinkStartPattern`: `/\[([^\]]*?)\]\[\s*([^\s\(\)]*)$/`.
fn matchReferenceLinkStart(line_prefix_text: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < line_prefix_text.len) : (start += 1) {
        if (line_prefix_text[start] != '[') continue;
        const close = std.mem.indexOfScalarPos(u8, line_prefix_text, start + 1, ']') orelse continue;
        if (close + 1 >= line_prefix_text.len or line_prefix_text[close + 1] != '[') continue;
        var index = close + 2;
        while (index < line_prefix_text.len and isJsWhitespace(line_prefix_text[index])) index += 1;
        const prefix = line_prefix_text[index..];
        var valid = true;
        for (prefix) |byte| {
            if (isJsWhitespace(byte) or byte == '(' or byte == ')' or byte == '[' or byte == ']') {
                valid = false;
                break;
            }
        }
        if (valid) return prefix;
    }
    return null;
}

/// Port of `#referenceLinkShortHandPrefix`:
/// `/(?<![\]\)])\[([^\s\(\)]*)$/`.
fn matchShorthandReference(line_prefix_text: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < line_prefix_text.len) : (index += 1) {
        if (line_prefix_text[index] != '[') continue;
        if (index > 0 and (line_prefix_text[index - 1] == ']' or line_prefix_text[index - 1] == ')')) continue;
        const prefix = line_prefix_text[index + 1 ..];
        var valid = true;
        for (prefix) |byte| {
            if (isJsWhitespace(byte) or byte == '(' or byte == ')' or byte == '[' or byte == ']') {
                valid = false;
                break;
            }
        }
        if (valid) return prefix;
    }
    return null;
}

/// Port of `#definitionPattern`:
/// `/^\s*\[(?!\^)(?:\\\]|\\\[|[^\]\[\n])+]:\s*([^\s]*)$/m`.
fn matchDefinition(line_prefix_text: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < line_prefix_text.len and isJsWhitespace(line_prefix_text[index])) index += 1;
    if (index >= line_prefix_text.len or line_prefix_text[index] != '[') return null;
    index += 1;
    if (index < line_prefix_text.len and line_prefix_text[index] == '^') return null;

    var label_length: usize = 0;
    while (index < line_prefix_text.len) {
        const byte = line_prefix_text[index];
        if (byte == '\\' and index + 1 < line_prefix_text.len and
            (line_prefix_text[index + 1] == ']' or line_prefix_text[index + 1] == '['))
        {
            index += 2;
            label_length += 1;
            continue;
        }
        if (byte == ']') break;
        if (byte == '[') return null;
        index += 1;
        label_length += 1;
    }
    if (label_length == 0 or index + 1 >= line_prefix_text.len) return null;
    if (line_prefix_text[index] != ']' or line_prefix_text[index + 1] != ':') return null;

    index += 2;
    while (index < line_prefix_text.len and isJsWhitespace(line_prefix_text[index])) index += 1;
    const destination = line_prefix_text[index..];
    if (destination.len > 0 and destination[0] == '<') {
        if (std.mem.indexOfScalar(u8, destination[1..], '>') != null) return null;
        return destination;
    }
    for (destination) |byte| if (isJsWhitespace(byte)) return null;
    return destination;
}

const HtmlAttributeMatch = struct {
    tag: []const u8,
    attr: []const u8,
    link: []const u8,
};

/// Port of `#htmlAttributeStartPattern`:
/// `/\<(?<tag>\w+)([^>]*)\s(?<attr>\w+)=['"](?<link>[^'"]*)$/m`.
fn matchHtmlAttribute(line_prefix_text: []const u8) ?HtmlAttributeMatch {
    var search_index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line_prefix_text, search_index, '<')) |tag_start| {
        search_index = tag_start + 1;

        var tag_end = tag_start + 1;
        while (tag_end < line_prefix_text.len and isWordChar(line_prefix_text[tag_end])) tag_end += 1;
        if (tag_end == tag_start + 1) continue;
        const tag = line_prefix_text[tag_start + 1 .. tag_end];

        // The regex's `[^>]*` cannot cross `>`. Scan candidate separators from
        // the end so the greedy prefix is emulated.
        var whitespace_index = line_prefix_text.len;
        while (whitespace_index > tag_end) {
            whitespace_index -= 1;
            if (!isJsWhitespace(line_prefix_text[whitespace_index])) continue;
            if (std.mem.indexOfScalar(u8, line_prefix_text[tag_end..whitespace_index], '>') != null) {
                // An earlier whitespace may still be usable.
                var earlier = whitespace_index;
                var found = false;
                while (earlier > tag_end) {
                    earlier -= 1;
                    if (isJsWhitespace(line_prefix_text[earlier])) {
                        if (std.mem.indexOfScalar(u8, line_prefix_text[tag_end..earlier], '>') == null) {
                            whitespace_index = earlier;
                            found = true;
                            break;
                        }
                    }
                }
                if (!found) break;
            }

            const attr_start = whitespace_index + 1;
            var attr_end = attr_start;
            while (attr_end < line_prefix_text.len and isWordChar(line_prefix_text[attr_end])) attr_end += 1;
            if (attr_end == attr_start) continue;
            if (attr_end + 1 >= line_prefix_text.len) continue;
            if (line_prefix_text[attr_end] != '=') continue;
            const quote = line_prefix_text[attr_end + 1];
            if (quote != '\'' and quote != '"') continue;
            const value = line_prefix_text[attr_end + 2 ..];
            var has_quote = false;
            for (value) |byte| {
                if (byte == '\'' or byte == '"') {
                    has_quote = true;
                    break;
                }
            }
            if (has_quote) continue;

            return .{
                .tag = tag,
                .attr = line_prefix_text[attr_start..attr_end],
                .link = value,
            };
        }
    }
    return null;
}

fn htmlTagPathAttrs(tag: []const u8) ?[]const []const u8 {
    const image_src = [_][]const u8{"src"};
    const video_src = [_][]const u8{ "src", "placeholder" };
    const anchor_href = [_][]const u8{"href"};
    if (std.ascii.eqlIgnoreCase(tag, "IMG")) return &image_src;
    if (std.ascii.eqlIgnoreCase(tag, "VIDEO")) return &video_src;
    if (std.ascii.eqlIgnoreCase(tag, "SOURCE")) return &image_src;
    if (std.ascii.eqlIgnoreCase(tag, "A")) return &anchor_href;
    return null;
}

fn linkSuffix(line_suffix_text: []const u8) []const u8 {
    // `/^[^\)\s][^\)\s\>]*/`
    if (line_suffix_text.len == 0) return line_suffix_text;
    if (line_suffix_text[0] == ')' or isJsWhitespace(line_suffix_text[0])) return line_suffix_text[0..0];
    var index: usize = 1;
    while (index < line_suffix_text.len) : (index += 1) {
        const byte = line_suffix_text[index];
        if (byte == ')' or byte == '>' or isJsWhitespace(byte)) break;
    }
    return line_suffix_text[0..index];
}

fn definitionSuffix(line_suffix_text: []const u8) []const u8 {
    // `/^[^\s]*/`
    var index: usize = 0;
    while (index < line_suffix_text.len and !isJsWhitespace(line_suffix_text[index])) index += 1;
    return line_suffix_text[0..index];
}

fn referenceSuffix(line_suffix_text: []const u8) []const u8 {
    // `/^[^\]\s]*/`
    var index: usize = 0;
    while (index < line_suffix_text.len and line_suffix_text[index] != ']' and !isJsWhitespace(line_suffix_text[index])) index += 1;
    return line_suffix_text[0..index];
}

fn htmlAttributeSuffix(line_suffix_text: []const u8) []const u8 {
    // `/^[^\s'"]*/`
    var index: usize = 0;
    while (index < line_suffix_text.len) : (index += 1) {
        const byte = line_suffix_text[index];
        if (isJsWhitespace(byte) or byte == '\'' or byte == '"') break;
    }
    return line_suffix_text[0..index];
}

fn createCompletionContext(
    kind: CompletionContextKind,
    position: Position,
    prefix: []const u8,
    suffix: []const u8,
    is_angle_bracket_path: bool,
    is_image_link: bool,
) PathCompletionContext {
    return .{
        .kind = kind,
        .link_prefix = prefix,
        .link_text_start_position = position.translate(0, -@as(isize, @intCast(prefix.len))),
        .link_suffix = suffix,
        .anchor_info = getAnchorContext(prefix),
        .is_angle_bracket_path = is_angle_bracket_path,
        .is_image_link = is_image_link,
    };
}

fn getAnchorContext(prefix: []const u8) ?AnchorContext {
    const hash = std.mem.indexOfScalar(u8, prefix, '#') orelse return null;
    if (std.mem.indexOfScalarPos(u8, prefix, hash + 1, '#') != null) return null;
    return .{
        .before_anchor = prefix[0..hash],
        .anchor_prefix = prefix[hash + 1 ..],
    };
}

/// Check if `prefix` looks like a `http:` style url. JS `/^\s*[\w\d\-]+:/`.
fn refLooksLikeUrl(prefix: []const u8) bool {
    var index: usize = 0;
    while (index < prefix.len and isJsWhitespace(prefix[index])) index += 1;
    var scheme_length: usize = 0;
    // `[\w\d\-]` allows word characters and hyphens.
    while (index < prefix.len and (isWordChar(prefix[index]) or prefix[index] == '-')) : (scheme_length += 1) {
        index += 1;
    }
    return scheme_length > 0 and index < prefix.len and prefix[index] == ':';
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn isJsWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
}

// ─── String helpers ─────────────────────────────────────────────────────────

/// Strict `decodeURIComponent`: a malformed escape makes the whole decode fail,
/// in which case the original string is returned like the upstream try/catch.
fn tryDecodeUriComponent(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '%') {
            if (index + 2 >= text.len) return arena.dupe(u8, text);
            const high = std.fmt.charToDigit(text[index + 1], 16) catch return arena.dupe(u8, text);
            const low = std.fmt.charToDigit(text[index + 2], 16) catch return arena.dupe(u8, text);
            try out.append(arena, @intCast(high * 16 + low));
            index += 3;
            continue;
        }
        try out.append(arena, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(arena);
}

fn replaceAll(
    arena: Allocator,
    text: []const u8,
    replacements: []const [2][]const u8,
) ![]const u8 {
    var current: []const u8 = text;
    for (replacements) |replacement| {
        var out: std.ArrayList(u8) = .empty;
        var index: usize = 0;
        while (index < current.len) {
            if (std.mem.startsWith(u8, current[index..], replacement[0])) {
                try out.appendSlice(arena, replacement[1]);
                index += replacement[0].len;
            } else {
                try out.append(arena, current[index]);
                index += 1;
            }
        }
        current = try out.toOwnedSlice(arena);
    }
    return current;
}

fn stripExtensionDot(extension: []const u8) []const u8 {
    return if (extension.len > 0 and extension[0] == '.') extension[1..] else extension;
}

/// `node:path.extname` over a bare file name (dotfiles have no extension).
fn fileNameExtension(name: []const u8) []const u8 {
    const base = uri_mod.basename(name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    return base[dot..];
}

// ─── Documentation builders (util/mdBuilder + util/media subset) ────────────

fn appendInlineCode(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var longest: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] != '`') {
            index += 1;
            continue;
        }
        var run: usize = 0;
        while (index + run < text.len and text[index + run] == '`') run += 1;
        if (run > longest) longest = run;
        index += run;
    }
    const backticks = longest + 1;
    for (0..backticks) |_| try out.append(list_allocator, '`');
    try out.appendSlice(list_allocator, text);
    for (0..backticks) |_| try out.append(list_allocator, '`');
}

fn appendCodeLink(arena: Allocator, out: *std.ArrayList(u8), uri: URI) !void {
    const path = try uri.toString(arena);
    try out.append(arena, '[');
    try appendInlineCode(arena, out, uri.path);
    try out.appendSlice(arena, "](");
    try appendBracketPath(arena, out, path);
    try out.append(arena, ')');
}

fn appendImageLink(
    arena: Allocator,
    out: *std.ArrayList(u8),
    uri: URI,
    alt: []const u8,
    width: usize,
) !void {
    const path = try uri.toString(arena);
    try out.appendSlice(arena, "[![");
    try out.appendSlice(arena, alt);
    try out.appendSlice(arena, "](");
    try appendBracketPath(arena, out, path);
    try out.appendSlice(arena, "|width=");
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{width}));
    try out.appendSlice(arena, ")](");
    try appendBracketPath(arena, out, path);
    try out.append(arena, ')');
}

fn appendVideo(
    arena: Allocator,
    out: *std.ArrayList(u8),
    uri: URI,
    width: usize,
) !void {
    const path = try uri.toString(arena);
    try out.appendSlice(arena, "<video width=\"");
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{d}", .{width}));
    try out.appendSlice(arena, "\" src=\"");
    for (path) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(arena, "&quot;"),
            '&' => try out.appendSlice(arena, "&amp;"),
            '<' => try out.appendSlice(arena, "&lt;"),
            '>' => try out.appendSlice(arena, "&gt;"),
            else => try out.append(arena, byte),
        }
    }
    try out.appendSlice(arena, "\" autoplay loop controls muted></video>");
}

fn appendBracketPath(arena: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    if (md_links.needsAngleBracketLink(path)) {
        try out.append(arena, '<');
        try out.appendSlice(arena, try md_links.escapeForAngleBracketLink(arena, path));
        try out.append(arena, '>');
    } else {
        try out.appendSlice(arena, path);
    }
}

test "path completions: includeWorkspaceHeaderCompletions setting mapping" {
    const testing = std.testing;
    try testing.expectEqual(IncludeWorkspaceHeaderCompletions.on_double_hash, includeWorkspaceHeaderCompletionsFromSetting(null));
    try testing.expectEqual(IncludeWorkspaceHeaderCompletions.never, includeWorkspaceHeaderCompletionsFromSetting("never"));
    try testing.expectEqual(IncludeWorkspaceHeaderCompletions.on_double_hash, includeWorkspaceHeaderCompletionsFromSetting("onDoubleHash"));
    try testing.expectEqual(IncludeWorkspaceHeaderCompletions.on_single_or_double_hash, includeWorkspaceHeaderCompletionsFromSetting("onSingleOrDoubleHash"));
    // Unknown values keep the default, like `getConfiguration(...).get(key, default)`.
    try testing.expectEqual(IncludeWorkspaceHeaderCompletions.on_double_hash, includeWorkspaceHeaderCompletionsFromSetting("unknown"));
}
