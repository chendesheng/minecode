// Port of `vscode-markdown-languageservice/src/tableOfContents.ts`.
//
// Native adaptations:
// - `entries` remains the header-entry slice consumed by the existing
//   document symbols, folding, definitions, highlights and document links
//   ports. HTML `id` entries are a separate `html_id_entries` slice, like
//   upstream's separate `TocHtmlIdEntry` kind; `entryCount`/`entryAt` expose
//   the upstream ordering (headers first, then unique HTML ids).
// - locations lose their URI: the owning document already identifies the
//   resource, and document symbols/folding only need the range.
// - slugs use the shared editor helper
//   `src/vs/editor/common/markdown/slugify.zig`, now with the pinned GitHub
//   punctuation/emoji removal and Unicode lowercase tables.
// - HTML ids are recovered with a narrow tag/attribute scanner over the
//   document text (the terminal has no `node-html-parser`). It covers the
//   same quoted `id="..."`/`id='...'` attributes, ignores comments and
//   excludes code blocks/inline code through `NoLinkRanges.containsExcept`,
//   which omits only the `html_block` range like upstream.
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parser = @import("parser.zig");
const Token = parser.Token;
const text_document = @import("types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Range = @import("types/range.zig").Range;
const no_link_mod = @import("util/noLinkRanges.zig");
const NoLinkRanges = no_link_mod.NoLinkRanges;
const slugify_mod = @import("../../../../../../../editor/common/markdown/slugify.zig");

/// Port of `TocHeaderEntry`.
pub const TocHeaderEntry = struct {
    /// GitHub-style slug, unique within the document.
    slug: []const u8,
    /// Display text of the heading (markup stripped, trimmed).
    text: []const u8,
    level: usize,
    /// Full declaration line, e.g. `# Head #`.
    declaration_range: Range,
    /// Range of the heading text inside the declaration line.
    id_declaration_range: Range,
    /// The full section: declaration through the last line before the next
    /// heading of the same or a higher level.
    section_range: Range,
};

/// Port of `TocHtmlIdEntry`.
pub const TocHtmlIdEntry = struct {
    /// Lowercased `id` attribute value, the same normalization as
    /// `slugifier.fromFragment`.
    slug: []const u8,
    /// The raw `id` attribute value.
    text: []const u8,
    /// Location of the `id` attribute value in the document.
    declaration_range: Range,
};

/// Tagged reference to either entry kind, preserving upstream ordering.
pub const TocEntry = union(enum) {
    header: *const TocHeaderEntry,
    html_id: *const TocHtmlIdEntry,

    pub fn slug(self: TocEntry) []const u8 {
        return switch (self) {
            .header => |entry| entry.slug,
            .html_id => |entry| entry.slug,
        };
    }

    pub fn text(self: TocEntry) []const u8 {
        return switch (self) {
            .header => |entry| entry.text,
            .html_id => |entry| entry.text,
        };
    }

    pub fn declarationRange(self: TocEntry) Range {
        return switch (self) {
            .header => |entry| entry.declaration_range,
            .html_id => |entry| entry.declaration_range,
        };
    }
};

pub const TocCreateOptions = struct {
    /// Include HTML `id` entries after the header entries, like upstream
    /// `TableOfContents.create(..., { includeHtmlIds: true })`.
    include_html_ids: bool = false,
    /// Code/HTML/inline-code exclusion ranges. HTML-block ranges are allowed,
    /// matching upstream `NoLinkRanges.contains(position, 'html_block')`.
    /// When omitted, a block-only range set is derived from the tokens, so
    /// inline code is not excluded.
    no_link_ranges: ?*const NoLinkRanges = null,
};

/// Port of `TableOfContents`.
pub const TableOfContents = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: []TocHeaderEntry,
    html_id_entries: []TocHtmlIdEntry = &.{},
    header_index: std.StringHashMapUnmanaged(usize) = .empty,
    html_id_index: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn deinit(self: *TableOfContents) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Number of entries in upstream order: headers, then unique HTML ids.
    pub fn entryCount(self: *const TableOfContents) usize {
        return self.entries.len + self.html_id_entries.len;
    }

    pub fn entryAt(self: *const TableOfContents, index: usize) ?TocEntry {
        if (index < self.entries.len) return .{ .header = &self.entries[index] };
        const html_index = index - self.entries.len;
        if (html_index < self.html_id_entries.len) {
            return .{ .html_id = &self.html_id_entries[html_index] };
        }
        return null;
    }

    /// Header-only lookup retained for existing callers.
    pub fn lookupByFragment(self: *const TableOfContents, fragment: []const u8) ?*const TocHeaderEntry {
        if (fragment.len == 0 or self.entries.len == 0) return null;
        const value = stripLeadingHash(fragment);
        if (self.header_index.count() > 0) {
            if (asciiLookupKey(value)) |key| {
                const slice = key.slice();
                if (self.header_index.get(slice)) |idx| return &self.entries[idx];
                return null;
            }
        }
        for (self.entries) |*entry| {
            if (slugEquals(entry.slug, value)) return entry;
        }
        return null;
    }

    /// Upstream `lookupByFragment`: header entries take precedence over HTML
    /// id entries because they precede them in the entry list.
    pub fn lookupAnyByFragment(self: *const TableOfContents, fragment: []const u8) ?TocEntry {
        if (fragment.len == 0) return null;
        const value = stripLeadingHash(fragment);
        if (self.header_index.count() > 0 or self.html_id_index.count() > 0) {
            if (asciiLookupKey(value)) |key| {
                const slice = key.slice();
                if (self.header_index.get(slice)) |idx| return .{ .header = &self.entries[idx] };
                if (self.html_id_index.get(slice)) |idx| return .{ .html_id = &self.html_id_entries[idx] };
                return null;
            }
        }
        for (self.entries) |*entry| {
            if (slugEquals(entry.slug, value)) return .{ .header = entry };
        }
        for (self.html_id_entries) |*entry| {
            if (slugEquals(entry.slug, value)) return .{ .html_id = entry };
        }
        return null;
    }

    pub fn lookupByHeading(self: *const TableOfContents, heading: []const u8) ?*const TocHeaderEntry {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const slug = slugify_mod.slugify(arena.allocator(), heading) catch return null;
        return self.lookupByFragment(slug);
    }
};

const AsciiKey = struct {
    borrowed: ?[]const u8 = null,
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const AsciiKey) []const u8 {
        return self.borrowed orelse self.buf[0..self.len];
    }
};

fn asciiLookupKey(value: []const u8) ?AsciiKey {
    var has_upper = false;
    for (value) |byte| {
        if (byte >= 0x80) return null;
        if (byte >= 'A' and byte <= 'Z') has_upper = true;
    }
    if (!has_upper) return .{ .borrowed = value };
    if (value.len > 256) return null;
    var key = AsciiKey{ .len = value.len };
    for (value, 0..) |byte, i| key.buf[i] = std.ascii.toLower(byte);
    return key;
}

fn stripLeadingHash(value: []const u8) []const u8 {
    return if (value.len > 0 and value[0] == '#') value[1..] else value;
}

fn slugEquals(left: []const u8, right: []const u8) bool {
    return slugify_mod.eqlIgnoreCase(left, right);
}

/// A table of contents computed for an arbitrary workspace resource. The
/// caller owns the TOC arena.
pub const Resolved = struct {
    toc: TableOfContents,
};

/// Injected lookup used by cross-file features. `get` opens/parses the
/// resource through the workspace adapter and returns null when it is not a
/// Markdown document.
pub const Resolver = struct {
    context: *anyopaque = undefined,
    get: ?*const fn (*anyopaque, Allocator, URI) anyerror!?Resolved = null,

    pub fn resolve(self: Resolver, allocator: Allocator, uri: URI) !?Resolved {
        const callback = self.get orelse return null;
        return callback(self.context, allocator, uri);
    }
};

const URI = @import("util/uri.zig").URI;

/// Port of `TableOfContents.create`; header entries only.
pub fn create(allocator: Allocator, tokens: []const Token, document: *const TextDocument) !TableOfContents {
    return createWithOptions(allocator, tokens, document, .{});
}

/// Port of `TableOfContents.create` with the upstream `includeHtmlIds`
/// option.
pub fn createWithOptions(
    allocator: Allocator,
    tokens: []const Token,
    document: *const TextDocument,
    options: TocCreateOptions,
) !TableOfContents {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var entries = std.array_list.Managed(TocHeaderEntry).init(arena);
    var slug_builder = slugify_mod.SlugBuilder.init(arena);
    defer slug_builder.deinit();

    var body = std.array_list.Managed(Token).init(arena);
    var open_token: ?*const Token = null;
    for (tokens) |*token| {
        switch (token.type) {
            .heading_open => {
                body.clearRetainingCapacity();
                open_token = token;
            },
            .heading_close => {
                const opening = open_token orelse continue;
                open_token = null;
                const map = opening.map orelse continue;
                const line_number = map[0];
                if (line_number >= document.lineCount()) continue;
                const line = document.getLine(line_number);
                const body_text = try headerTitlePlainText(arena, body.items);
                const trimmed = std.mem.trim(u8, body_text, " \t\r\n");
                const slug = try slug_builder.add(trimmed);

                const declaration = Range.create(line_number, 0, line_number, line.len);
                const text_start = headerTextStart(line);
                const text_end = headerTextEnd(line);
                const id_declaration = Range.create(
                    line_number,
                    text_start,
                    line_number,
                    @max(text_start, text_end),
                );
                try entries.append(.{
                    .slug = slug,
                    .text = try arena.dupe(u8, trimmed),
                    .level = headingLevel(opening.markup),
                    .declaration_range = declaration,
                    .id_declaration_range = id_declaration,
                    .section_range = declaration,
                });
            },
            else => {
                if (open_token != null) try body.append(token.*);
            },
        }
    }

    // Upstream fills in each section's full range after collecting all
    // headers: the next header of the same or a higher level ends the section.
    // Reverse pass maintains the earliest following heading line per level in O(H).
    var next_line_at_or_above: [7]?usize = @splat(null);
    const last_doc_line = if (document.lineCount() > 0) document.lineCount() - 1 else 0;
    var rev_index = entries.items.len;
    while (rev_index > 0) {
        rev_index -= 1;
        const entry = &entries.items[rev_index];
        const clamped_level = @min(@max(entry.level, 1), 6);
        var end_line: ?usize = null;
        for (1..clamped_level + 1) |lvl| {
            if (next_line_at_or_above[lvl]) |candidate| {
                end_line = if (end_line) |cur| @min(cur, candidate) else candidate;
            }
        }
        const resolved_end = if (end_line) |next_start| next_start -| 1 else last_doc_line;
        entry.section_range = Range.create(
            entry.section_range.start.line,
            entry.section_range.start.character,
            resolved_end,
            document.getLine(resolved_end).len,
        );
        next_line_at_or_above[clamped_level] = entry.declaration_range.start.line;
    }

    const header_entries = try entries.toOwnedSlice();
    var header_index: std.StringHashMapUnmanaged(usize) = .empty;
    if (header_entries.len > 0) {
        try header_index.ensureTotalCapacity(arena, @intCast(header_entries.len));
        for (header_entries, 0..) |entry, idx| {
            const gop = header_index.getOrPutAssumeCapacity(entry.slug);
            if (!gop.found_existing) gop.value_ptr.* = idx;
        }
    }

    var html_id_entries: []TocHtmlIdEntry = &.{};
    var html_id_index: std.StringHashMapUnmanaged(usize) = .empty;
    if (options.include_html_ids) {
        if (options.no_link_ranges) |ranges| {
            html_id_entries = try collectHtmlIdEntries(arena, document, ranges, &header_index, &html_id_index);
        } else {
            var fallback = try no_link_mod.compute(arena, tokens, &.{});
            html_id_entries = try collectHtmlIdEntries(arena, document, &fallback, &header_index, &html_id_index);
        }
    }

    return .{
        .allocator = allocator,
        .arena = arena_state,
        .entries = header_entries,
        .html_id_entries = html_id_entries,
        .header_index = header_index,
        .html_id_index = html_id_index,
    };
}

fn headingLevel(markup: []const u8) usize {
    if (std.mem.eql(u8, markup, "=")) return 1;
    if (std.mem.eql(u8, markup, "-")) return 2;
    return markup.len;
}

/// Header title plain text across an inline token and its children.
fn headerTitlePlainText(arena: Allocator, body: []const Token) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (body) |*token| try appendTokenText(arena, &out, token);
    return out.toOwnedSlice(arena);
}

fn appendTokenText(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), token: *const Token) !void {
    if (token.children.len > 0) {
        for (token.children) |*child| try appendTokenText(list_allocator, out, child);
        return;
    }
    switch (token.type) {
        .text, .code_inline => try out.appendSlice(list_allocator, token.content),
        else => {},
    }
}

/// JS `/^\s*#+\s*/` prefix length (allows CommonMark 0-3 leading spaces).
fn headerTextStart(line: []const u8) usize {
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    const hash_start = index;
    while (index < line.len and line[index] == '#') index += 1;
    if (index == hash_start) return 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t' or line[index] == '\r')) index += 1;
    return index;
}

/// JS `/\s*#*\s*$/` suffix removed from the end of the heading declaration.
fn headerTextEnd(line: []const u8) usize {
    var end = line.len;
    while (end > 0 and (line[end - 1] == ' ' or line[end - 1] == '\t' or line[end - 1] == '\r')) end -= 1;
    while (end > 0 and line[end - 1] == '#') end -= 1;
    while (end > 0 and (line[end - 1] == ' ' or line[end - 1] == '\t' or line[end - 1] == '\r')) end -= 1;
    return end;
}

// ─── HTML id entries ────────────────────────────────────────────────────────

const HtmlIdAttribute = struct {
    value: []const u8,
    offset: usize,
};

const ParsedTag = struct {
    id: ?HtmlIdAttribute,
    end: usize,
};

fn collectHtmlIdEntries(
    arena: Allocator,
    document: *const TextDocument,
    no_link: *const NoLinkRanges,
    header_index: *const std.StringHashMapUnmanaged(usize),
    html_id_index: *std.StringHashMapUnmanaged(usize),
) ![]TocHtmlIdEntry {
    const text = document.text;
    if (!hasHtmlTagStart(text)) return &.{};

    var entries = std.array_list.Managed(TocHtmlIdEntry).init(arena);

    var index: usize = 0;
    while (index < text.len) {
        const tag_start = std.mem.indexOfScalarPos(u8, text, index, '<') orelse break;
        if (tag_start + 1 >= text.len) break;

        // Check code-block / inline-code exclusions BEFORE skipping `<!--` or
        // scanning quoted attributes so an unclosed comment/quote inside code
        // cannot swallow HTML tags in the rest of the document.
        if (no_link.containsExcept(document.positionAt(tag_start), .html_block)) {
            index = tag_start + 1;
            continue;
        }

        if (std.mem.startsWith(u8, text[tag_start..], "<!--")) {
            const comment_end = std.mem.indexOfPos(u8, text, tag_start + 4, "-->");
            index = if (comment_end) |end| end + 3 else text.len;
            continue;
        }
        if (text[tag_start + 1] == '!' or text[tag_start + 1] == '/') {
            const tag_end = std.mem.indexOfScalarPos(u8, text, tag_start + 2, '>');
            index = if (tag_end) |end| end + 1 else text.len;
            continue;
        }
        if (!std.ascii.isAlphabetic(text[tag_start + 1])) {
            index = tag_start + 1;
            continue;
        }

        const parsed = parseTag(text, tag_start) orelse {
            index = tag_start + 1;
            continue;
        };
        index = parsed.end;

        const id = parsed.id orelse continue;
        const position = document.positionAt(id.offset);
        if (no_link.containsExcept(position, .html_block)) continue;

        const slug = try slugify_mod.lowercase(arena, id.value);
        if (header_index.contains(slug)) continue;
        if (html_id_index.contains(slug)) continue;
        try html_id_index.put(arena, slug, entries.items.len);

        const end_position = document.positionAt(id.offset + id.value.len);
        try entries.append(.{
            .slug = slug,
            .text = try arena.dupe(u8, id.value),
            .declaration_range = Range.fromPositions(position, end_position),
        });
    }

    return entries.toOwnedSlice();
}

fn hasHtmlTagStart(text: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, index, '<')) |tag_start| {
        if (tag_start + 1 < text.len and std.ascii.isAlphabetic(text[tag_start + 1])) return true;
        index = tag_start + 1;
    }
    return false;
}

fn parseTag(text: []const u8, start: usize) ?ParsedTag {
    var index = start + 1;
    while (index < text.len and isHtmlNameChar(text[index])) index += 1;
    var id: ?HtmlIdAttribute = null;

    while (index < text.len) {
        while (index < text.len and isHtmlWhitespace(text[index])) index += 1;
        if (index >= text.len) return .{ .id = id, .end = index };
        if (text[index] == '>') return .{ .id = id, .end = index + 1 };
        if (text[index] == '/') {
            index += 1;
            continue;
        }

        const name_start = index;
        while (index < text.len and !isHtmlWhitespace(text[index]) and
            text[index] != '=' and text[index] != '>' and text[index] != '/')
        {
            index += 1;
        }
        const name = text[name_start..index];
        if (name.len == 0) {
            index += 1;
            continue;
        }

        while (index < text.len and isHtmlWhitespace(text[index])) index += 1;
        if (index >= text.len or text[index] != '=') continue;
        index += 1;
        while (index < text.len and isHtmlWhitespace(text[index])) index += 1;
        if (index >= text.len) return .{ .id = id, .end = index };

        if (text[index] == '"' or text[index] == '\'') {
            const quote = text[index];
            index += 1;
            const value_start = index;
            while (index < text.len and text[index] != quote) index += 1;
            if (index >= text.len) return .{ .id = id, .end = text.len };
            const value = text[value_start..index];
            index += 1;
            if (id == null and std.ascii.eqlIgnoreCase(name, "id") and value.len > 0) {
                id = .{ .value = value, .offset = value_start };
            }
        } else {
            // Upstream's attribute-offset regex requires a quoted value, so
            // unquoted ids are parsed but not collected.
            while (index < text.len and !isHtmlWhitespace(text[index]) and
                text[index] != '>' and text[index] != '/')
            {
                index += 1;
            }
        }
    }
    return .{ .id = id, .end = index };
}

fn isHtmlNameChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn isHtmlWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
}

const testing = @import("std").testing;
