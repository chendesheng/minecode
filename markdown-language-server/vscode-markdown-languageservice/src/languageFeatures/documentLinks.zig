// Port of `vscode-markdown-languageservice/src/languageFeatures/documentLinks.ts`.
//
// Native adaptations:
// - JavaScript regular expressions are replaced by bounded hand-written
//   scanners over the source text with the same match boundaries;
// - HTML links use a narrow tag/attribute scanner instead of
//   `node-html-parser`; comments are skipped and the upstream tag/attribute
//   table is retained;
// - the workspace abstraction is synchronous (Phase 2 local features use the
//   same interface the workspace index will implement);
// - all returned values borrow from the computation arena. The caller owns the
//   links slice and the definition map.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const document_link = @import("../types/documentLink.zig");
const HrefKind = document_link.HrefKind;
const LinkHref = document_link.LinkHref;
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const MdLinkSource = document_link.MdLinkSource;
const LinkDefinitionSet = document_link.LinkDefinitionSet;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const no_link_ranges = @import("../util/noLinkRanges.zig");
const NoLinkRanges = no_link_ranges.NoLinkRanges;
const link_definitions = @import("../linkDefinitions.zig");
const md_links = @import("../util/mdLinks.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const Schemes = uri_mod.Schemes;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;

pub const LinksInfo = struct {
    allocator: Allocator,
    links: []MdLink,
    links_storage: std.ArrayListUnmanaged(MdLink) = .empty,
    definitions: LinkDefinitionSet,

    pub fn deinit(self: *LinksInfo) void {
        self.definitions.deinit();
        self.links_storage.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn definitionCount(self: *const LinksInfo) usize {
        return self.definitions.map.count();
    }
};

const Context = struct {
    allocator: Allocator,
    document: *const TextDocument,
    document_uri: URI,
    document_dir: URI,
    no_link: *const NoLinkRanges,
    workspace: IWorkspace,
    links: std.array_list.Managed(MdLink),
    inline_ranges: std.array_list.Managed(Range),
    inline_ranges_sorted: bool = false,
    /// True while scanning reference links after the inline-link pass; starts
    /// inside an inline link are then suppressed, matching upstream
    /// `NoLinkRanges.concatInline`.
    reference_phase: bool = false,
};

pub fn compute(
    allocator: Allocator,
    document: *const TextDocument,
    no_link: *const NoLinkRanges,
    workspace: IWorkspace,
) !LinksInfo {
    const doc_uri = try uri_mod.parse(allocator, document.uri);
    const doc_dir = try uri_mod.dirname(allocator, doc_uri);
    var context = Context{
        .allocator = allocator,
        .document = document,
        .document_uri = doc_uri,
        .document_dir = doc_dir,
        .no_link = no_link,
        .workspace = workspace,
        .links = std.array_list.Managed(MdLink).init(allocator),
        .inline_ranges = std.array_list.Managed(Range).init(allocator),
    };
    errdefer context.links.deinit();
    defer context.inline_ranges.deinit();
    const est_links = @min(document.text.len / 64 + 8, 8192);
    try context.links.ensureTotalCapacity(est_links);
    try context.inline_ranges.ensureTotalCapacity(est_links / 2 + 8);

    try scanInlineRange(&context, 0, document.text.len);
    sortAndCompactRanges(&context);
    context.reference_phase = true;
    try scanReferenceRange(&context, 0, document.text.len);
    try scanDefinitions(&context);
    sortAndCompactRanges(&context);
    try scanAutoLinks(&context);
    try scanHtmlLinks(&context);

    var links_storage = context.links.moveToUnmanaged();
    errdefer links_storage.deinit(allocator);
    const links = links_storage.items;
    var def_count: usize = 0;
    for (links) |*link| {
        if (link.* == .definition) def_count += 1;
    }
    var definitions = LinkDefinitionSet.init(allocator);
    errdefer definitions.deinit();
    if (def_count > 0) try definitions.map.ensureTotalCapacity(allocator, @intCast(def_count));
    for (links) |*link| {
        switch (link.*) {
            .definition => |*definition| try definitions.add(definition),
            else => {},
        }
    }
    return .{
        .allocator = allocator,
        .links = links,
        .links_storage = links_storage,
        .definitions = definitions,
    };
}

fn rangeStartLessThan(_: void, a: Range, b: Range) bool {
    if (position_mod.isBefore(a.start, b.start)) return true;
    if (position_mod.isBefore(b.start, a.start)) return false;
    return position_mod.isBefore(a.end, b.end);
}

fn sortAndCompactRanges(context: *Context) void {
    const items = context.inline_ranges.items;
    if (items.len <= 1) {
        context.inline_ranges_sorted = true;
        return;
    }
    support_sort.unstable(Range, items, {}, rangeStartLessThan);
    // Merge overlapping/nested ranges (e.g. an image inside a link) into
    // disjoint sorted intervals so binary search is exact in O(log L).
    var write: usize = 0;
    for (items[1..]) |next| {
        if (!position_mod.isBefore(items[write].end, next.start)) {
            if (position_mod.isBefore(items[write].end, next.end)) {
                items[write].end = next.end;
            }
        } else {
            write += 1;
            items[write] = next;
        }
    }
    context.inline_ranges.items.len = write + 1;
    context.inline_ranges_sorted = true;
}

// ─── Href creation ──────────────────────────────────────────────────────────

fn createHref(context: *Context, link: []const u8) !?LinkHref {
    if (looksLikeUriScheme(link)) {
        const decoded = try md_links.tryDecodeUriPreservingReserved(context.allocator, link);
        const parsed = uri_mod.parse(context.allocator, decoded) catch return null;
        return .{ .external = .{ .uri = parsed } };
    }
    const resolved = (try md_links.resolveInternalDocumentLinkWithDir(
        context.allocator,
        context.document_uri,
        context.document_dir,
        link,
        context.workspace,
    )) orelse return null;
    return .{ .internal = .{ .path = resolved.resource, .fragment = resolved.link_fragment } };
}

fn unescapeAngleBracketHref(allocator: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and (text[index + 1] == '<' or text[index + 1] == '>')) {
            try out.append(allocator, text[index + 1]);
            index += 2;
            continue;
        }
        try out.append(allocator, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Upstream `/^[a-z\-][a-z\-]+:/i`.
fn looksLikeUriScheme(link: []const u8) bool {
    var index: usize = 0;
    while (index < link.len and (std.ascii.isAlphabetic(link[index]) or link[index] == '-')) : (index += 1) {}
    if (index < 2 or index >= link.len or link[index] != ':') return false;
    return true;
}

// ─── Range helpers ──────────────────────────────────────────────────────────

fn rangeAt(document: *const TextDocument, start: usize, end: usize) Range {
    return Range.fromPositions(document.positionAt(start), document.positionAt(end));
}

fn sourceAt(
    context: *Context,
    range: Range,
    target_range: Range,
    href_start: usize,
    href_end: usize,
    raw_href: []const u8,
    href_text: []const u8,
    is_angle: bool,
    title_range: ?Range,
) MdLinkSource {
    const href_range = rangeAt(context.document, href_start, href_end);
    var fragment_range: ?Range = null;
    var path_end = href_end;
    if (std.mem.indexOfScalar(u8, raw_href, '#')) |index| {
        fragment_range = rangeAt(context.document, href_start + index + 1, href_end);
        path_end = href_start + index;
    }
    const href_path_text = context.document.text[href_start..path_end];
    return .{
        .range = range,
        .resource = context.document_uri,
        .target_range = target_range,
        .href_text = href_text,
        .href_path_text = href_path_text,
        .href_range = href_range,
        .href_fragment_range = fragment_range,
        .is_angle_bracket_link = is_angle,
        .title_range = title_range,
    };
}

// ─── Inline links ───────────────────────────────────────────────────────────

const InlineMatch = struct {
    open: usize,
    close: usize,
    href_start: usize,
    href_end: usize,
    raw_start: usize,
    raw_end: usize,
    full_end: usize,
    is_angle: bool,
    title_start: ?usize = null,
    title_end: ?usize = null,
};

fn scanInlineRange(context: *Context, start: usize, end: usize) !void {
    const text = context.document.text;
    const slice = text[0..end];
    var cursor = start;
    while (std.mem.indexOfScalarPos(u8, slice, cursor, '[')) |bracket| {
        const is_image = bracket > start and text[bracket - 1] == '!' and !isEscaped(text, bracket - 1);
        const index = if (is_image) bracket - 1 else bracket;
        if (!is_image and isEscaped(text, bracket)) {
            cursor = bracket + 1;
            continue;
        }
        const open = bracket;
        const close = parseTextBracket(text, bracket, end) orelse {
            cursor = bracket + 1;
            continue;
        };
        const match = parseInlineDestination(text, close + 1, end) orelse {
            cursor = bracket + 1;
            continue;
        };
        const raw_href = text[match.raw_start..match.raw_end];
        const is_angle = raw_href.len > 0 and raw_href[0] == '<';
        const href_text = if (is_angle and raw_href.len >= 2) raw_href[1 .. raw_href.len - 1] else raw_href;
        const href_start = match.href_start;
        if (context.no_link.contains(context.document.positionAt(index)) or
            context.no_link.contains(context.document.positionAt(href_start)))
        {
            cursor = match.full_end;
            continue;
        }
        const resolved_href_input = if (is_angle) try unescapeAngleBracketHref(context.allocator, href_text) else href_text;
        const inner = text[open + 1 .. close];
        const href = try createHref(context, resolved_href_input) orelse {
            if (is_image or std.mem.indexOf(u8, inner, "![") != null or std.mem.indexOf(u8, inner, "!(") != null) {
                try scanInlineRange(context, open + 1, close);
                try scanReferenceRange(context, open + 1, close);
            }
            cursor = match.full_end;
            continue;
        };
        const link_range = rangeAt(context.document, index, match.full_end);
        const target_range = rangeAt(context.document, close + 1, match.full_end);
        const title_range = if (match.title_start) |title_start|
            rangeAt(context.document, title_start, match.title_end.?)
        else
            null;
        const source = sourceAt(
            context,
            link_range,
            target_range,
            href_start,
            match.href_end,
            href_text,
            href_text,
            is_angle,
            title_range,
        );
        try context.links.append(.{ .link = .{ .source = source, .href = href } });
        try context.inline_ranges.append(link_range);

        if (is_image or std.mem.indexOf(u8, inner, "![") != null or std.mem.indexOf(u8, inner, "!(") != null) {
            try scanInlineRange(context, open + 1, close);
            try scanReferenceRange(context, open + 1, close);
        }
        cursor = match.full_end;
    }
}

fn parseTextBracket(text: []const u8, bracket: usize, end: usize) ?usize {
    if (bracket >= end or text[bracket] != '[') return null;
    var index = bracket + 1;
    var depth: usize = 0;
    while (index < end) {
        if (text[index] == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (text[index] == '[') {
            depth += 1;
            index += 1;
            continue;
        }
        if (text[index] == ']') {
            if (depth == 0) return index;
            depth -= 1;
            index += 1;
            continue;
        }
        index += 1;
    }
    return null;
}

fn parseInlineDestination(text: []const u8, open: usize, end: usize) ?InlineMatch {
    if (open >= end or text[open] != '(') return null;
    var index = open + 1;
    while (index < end and isJsWhitespace(text[index])) index += 1;
    const dest_start = index;
    var is_angle = false;
    var href_start: usize = undefined;
    var href_end: usize = undefined;
    if (index < end and text[index] == '<') {
        is_angle = true;
        const close = scanAngleBracket(text, index, end) orelse return null;
        href_start = index + 1;
        href_end = close;
        index = close + 1;
    } else {
        if (index >= end) return null;
        const first = text[index];
        if (isJsWhitespace(first) or first == ')' or first == '<') return null;
        href_start = index;
        while (index < end) {
            const char = text[index];
            if (char == '\\' and index + 1 < end and !isJsWhitespace(text[index + 1])) {
                index += 2;
                continue;
            }
            if (isJsWhitespace(char) or char == ')') break;
            if (char == '(') {
                const close = scanParenGroup(text, index, end) orelse return null;
                index = close + 1;
                continue;
            }
            index += 1;
        }
        href_end = index;
        if (href_end == href_start) return null;
    }
    const ws_start = index;
    while (index < end and isJsWhitespace(text[index])) index += 1;
    const had_whitespace = index > ws_start;

    var title_start: ?usize = null;
    var title_end: ?usize = null;
    if (had_whitespace and index < end and (text[index] == '"' or text[index] == '\'' or text[index] == '(')) {
        const quote = text[index];
        const close_char: u8 = if (quote == '(') ')' else quote;
        const close = scanTitleClose(text, index + 1, end, close_char) orelse return null;
        title_start = index;
        title_end = close + 1;
        index = close + 1;
        while (index < end and isJsWhitespace(text[index])) index += 1;
    }
    if (index >= end or text[index] != ')') return null;
    return .{
        .open = open,
        .close = 0,
        .href_start = href_start,
        .href_end = href_end,
        .raw_start = dest_start,
        .raw_end = if (is_angle) href_end + 1 else href_end,
        .full_end = index + 1,
        .is_angle = is_angle,
        .title_start = title_start,
        .title_end = title_end,
    };
}

fn scanTitleClose(text: []const u8, start: usize, end: usize, close_char: u8) ?usize {
    var index = start;
    while (index < end) {
        if (text[index] == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (text[index] == close_char) return index;
        index += 1;
    }
    return null;
}

fn scanAngleBracket(text: []const u8, open: usize, end: usize) ?usize {
    var index = open + 1;
    var has_content = false;
    while (index < end) {
        if (text[index] == '\n' or text[index] == '\r') return null;
        if (text[index] == '\\' and index + 1 < end and (text[index + 1] == '\\' or text[index + 1] == '<' or text[index + 1] == '>')) {
            index += 2;
            has_content = true;
            continue;
        }
        if (text[index] == '>') return if (has_content) index else null;
        if (text[index] == '<') return null;
        index += 1;
        has_content = true;
    }
    return null;
}

fn scanParenGroup(text: []const u8, open: usize, end: usize) ?usize {
    var index = open + 1;
    var depth: usize = 1;
    while (index < end) {
        if (text[index] == '\\' and index + 1 < end and !isJsWhitespace(text[index + 1])) {
            index += 2;
            continue;
        }
        if (isJsWhitespace(text[index])) return null;
        if (text[index] == '(') {
            depth += 1;
        } else if (text[index] == ')') {
            depth -= 1;
            if (depth == 0) return index;
        }
        index += 1;
    }
    return null;
}

fn isJsWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
}

fn isEscaped(text: []const u8, index: usize) bool {
    var count: usize = 0;
    var cursor = index;
    while (cursor > 0 and text[cursor - 1] == '\\') {
        count += 1;
        cursor -= 1;
    }
    return count % 2 == 1;
}

// ─── Reference links ────────────────────────────────────────────────────────

fn scanReferenceRange(context: *Context, start: usize, end: usize) !void {
    const text = context.document.text;
    const slice = text[0..end];
    var cursor = start;
    while (std.mem.indexOfScalarPos(u8, slice, cursor, '[')) |bracket| {
        const is_image = bracket > start and text[bracket - 1] == '!' and
            !(bracket - 1 > 0 and (text[bracket - 2] == ']' or isEscaped(text, bracket - 1)));
        const link_start = if (is_image) bracket - 1 else bracket;
        if (!is_image and link_start > 0 and (text[link_start - 1] == ']' or isEscaped(text, link_start))) {
            cursor = bracket + 1;
            continue;
        }
        const close = parseTextBracket(text, bracket, end) orelse {
            cursor = bracket + 1;
            continue;
        };
        const inner = text[bracket + 1 .. close];

        if (close + 1 < end and text[close + 1] == '[') {
            const ref_parse = parseReferenceLabel(text, close + 1, end) orelse {
                cursor = close + 1;
                continue;
            };
            if (text[link_start..].len > 0 and context.no_link.contains(context.document.positionAt(link_start))) {
                cursor = ref_parse.close + 1;
                continue;
            }
            var reference = text[ref_parse.start..ref_parse.end];
            var href_start: usize = undefined;
            var href_end: usize = undefined;
            if (ref_parse.start == ref_parse.end) {
                const leading_ws = leadingWhitespaceLen(inner);
                reference = std.mem.trim(u8, inner, " \t\r\n");
                if (reference.len == 0) {
                    cursor = ref_parse.close + 1;
                    continue;
                }
                href_start = bracket + 1 + leading_ws;
                href_end = href_start + reference.len;
            } else {
                if (inner.len == 0 and !is_image) {
                    cursor = ref_parse.close + 1;
                    continue;
                }
                if (!is_image) {
                    try scanReferenceRange(context, bracket + 1, close);
                }
                href_start = ref_parse.start;
                href_end = ref_parse.end;
            }
            try appendReferenceLink(context, link_start, ref_parse.close + 1, href_start, href_end, reference);
            cursor = ref_parse.close + 1;
            continue;
        }

        if (close + 1 < end and text[close + 1] == '(') {
            cursor = close + 1;
            continue;
        }
        const leading_ws = leadingWhitespaceLen(inner);
        const reference = std.mem.trim(u8, inner, " \t\r\n");
        if (reference.len == 0) {
            cursor = close + 1;
            continue;
        }
        if (!isValidReferenceShorthand(text, bracket, close)) {
            cursor = bracket + 1;
            continue;
        }
        const href_start = bracket + 1 + leading_ws;
        const start_pos = context.document.positionAt(link_start);
        const line = context.document.getLine(start_pos.line);
        const after_bracket_col = start_pos.character + (close + 1 - link_start);
        if (!is_image and isOnlyIndent(line[0..start_pos.character]) and
            line.len > after_bracket_col and line[after_bracket_col] == ':')
        {
            cursor = close + 1;
            continue;
        }
        if (!is_image and checkboxMatch(line, context.document.positionAt(href_start).character)) {
            cursor = close + 1;
            continue;
        }
        try appendReferenceLink(context, link_start, close + 1, href_start, href_start + reference.len, reference);
        cursor = close + 1;
    }
}

fn leadingWhitespaceLen(value: []const u8) usize {
    var count: usize = 0;
    while (count < value.len and (value[count] == ' ' or value[count] == '\t' or value[count] == '\r' or value[count] == '\n')) : (count += 1) {}
    return count;
}

fn isOnlyIndent(prefix: []const u8) bool {
    for (prefix) |byte| {
        if (byte != ' ' and byte != '\t') return false;
    }
    return true;
}

const ReferenceLabel = struct { start: usize, end: usize, close: usize };

/// Upstream shorthand alternative: `\[(?!\!)\s*(?:\\.|[^\[\]\n\\])+?\s*\]`.
/// Escaped bracket pairs are content; unescaped brackets, newlines and a
/// leading image marker are not part of a shorthand reference.
fn isValidReferenceShorthand(text: []const u8, bracket: usize, close: usize) bool {
    var index = bracket + 1;
    if (index < close and text[index] == '!') return false;
    while (index < close) {
        const byte = text[index];
        if (byte == '\\') {
            if (index + 1 >= close) return false;
            index += 2;
            continue;
        }
        if (byte == '[' or byte == ']' or byte == '\n') return false;
        index += 1;
    }
    return true;
}

fn parseReferenceLabel(text: []const u8, open: usize, end: usize) ?ReferenceLabel {
    if (open >= end or text[open] != '[') return null;
    if (open + 1 < end and text[open + 1] == ']') {
        return .{ .start = open + 1, .end = open + 1, .close = open + 1 };
    }
    var index = open + 1;
    while (index < end and isJsWhitespace(text[index])) {
        if (text[index] == '\n') return null;
        index += 1;
    }
    const start = index;
    while (index < end) {
        if (text[index] == '\\' and index + 1 < end) {
            index += 2;
            continue;
        }
        if (text[index] == '[' or text[index] == '\n') return null;
        if (text[index] == ']') {
            var label_end = index;
            while (label_end > start and isJsWhitespace(text[label_end - 1])) label_end -= 1;
            if (label_end == start) return null;
            return .{ .start = start, .end = label_end, .close = index };
        }
        index += 1;
    }
    return null;
}

fn appendReferenceLink(
    context: *Context,
    link_start: usize,
    full_end: usize,
    href_start: usize,
    href_end: usize,
    reference: []const u8,
) !void {
    const start_pos = context.document.positionAt(link_start);
    if (context.no_link.contains(start_pos)) return;
    if (context.reference_phase and containsRange(context, start_pos)) return;
    const link_range = rangeAt(context.document, link_start, full_end);
    const target_range = rangeAt(context.document, href_start - 1, href_end + 1);
    const href_range = rangeAt(context.document, href_start, href_end);
    const source = MdLinkSource{
        .range = link_range,
        .resource = context.document_uri,
        .target_range = target_range,
        .href_text = reference,
        .href_path_text = reference,
        .href_range = href_range,
        .href_fragment_range = null,
        .is_angle_bracket_link = false,
        .title_range = null,
    };
    try context.links.append(.{ .link = .{
        .source = source,
        .href = .{ .reference = .{ .ref = reference } },
    } });
}

fn containsRange(context: *const Context, pos: Position) bool {
    const ranges = context.inline_ranges.items;
    if (ranges.len == 0) return false;
    if (context.inline_ranges_sorted) {
        var low: usize = 0;
        var high: usize = ranges.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (!position_mod.isBefore(pos, ranges[mid].start)) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        if (low == 0) return false;
        return ranges[low - 1].containsPosition(pos);
    }
    for (ranges) |range| if (range.containsPosition(pos)) return true;
    return false;
}

fn checkboxMatch(line: []const u8, character: usize) bool {
    var index: usize = 0;
    while (index < line.len and isJsWhitespace(line[index])) index += 1;
    if (index >= line.len or (line[index] != '-' and line[index] != '*' and line[index] != '+')) return false;
    index += 1;
    while (index < line.len and isJsWhitespace(line[index])) index += 1;
    if (index + 2 >= line.len or line[index] != '[') return false;
    if (line[index + 1] != 'x' and line[index + 1] != 'X') return false;
    if (line[index + 2] != ']') return false;
    return character <= index + 3;
}

// ─── Definitions ────────────────────────────────────────────────────────────

fn scanDefinitions(context: *Context) !void {
    for (0..context.document.lineCount()) |line_number| {
        if (context.no_link.contains(.{ .line = line_number, .character = 0 })) continue;
        const line = context.document.getLine(line_number);
        const parsed = link_definitions.parseDefinitionLine(line) orelse continue;
        const href_text = if (parsed.is_angle_bracket)
            line[parsed.content_start..parsed.content_end]
        else
            line[parsed.target_start..parsed.target_end];
        const resolved_href_input = if (parsed.is_angle_bracket)
            try unescapeAngleBracketHref(context.allocator, href_text)
        else
            href_text;
        const href = try createHref(context, resolved_href_input) orelse continue;
        const link_range = Range.create(line_number, 0, line_number, line.len);
        const target_range = Range.create(
            line_number,
            parsed.target_start,
            line_number,
            parsed.target_end,
        );
        const source = sourceAt(
            context,
            link_range,
            target_range,
            context.document.lineStart(line_number) + parsed.content_start,
            context.document.lineStart(line_number) + parsed.content_end,
            href_text,
            href_text,
            parsed.is_angle_bracket,
            null,
        );
        const definition = MdLinkDefinition{
            .source = source,
            .ref_text = line[parsed.label_start..parsed.label_end],
            .ref_range = Range.create(
                line_number,
                parsed.label_start,
                line_number,
                parsed.label_end,
            ),
            .href = href,
        };
        try context.links.append(.{ .definition = definition });
        try context.inline_ranges.append(link_range);
    }
}

// ─── Auto links ─────────────────────────────────────────────────────────────

fn scanAutoLinks(context: *Context) !void {
    const text = context.document.text;
    var cursor: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, cursor, '<')) |index| {
        if (isEscaped(text, index)) {
            cursor = index + 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, text, index + 1, '>') orelse break;
        const content = text[index + 1 .. close];
        if (content.len > 0 and
            std.mem.indexOfScalar(u8, content, '<') == null and
            std.mem.indexOfScalar(u8, content, ':') != null and
            !hasWhitespace(content))
        {
            var word_len: usize = 0;
            while (word_len < content.len and isWordChar(content[word_len])) : (word_len += 1) {}
            if (word_len > 0 and word_len < content.len and content[word_len] == ':') {
                const start_pos = context.document.positionAt(index);
                if (!context.no_link.contains(start_pos) and !containsRange(context, start_pos)) {
                    if (try createHref(context, content)) |href| {
                        if (href == .external) {
                            const range = rangeAt(context.document, index, close + 1);
                            const href_range = rangeAt(context.document, index + 1, close);
                            try context.links.append(.{ .auto_link = .{
                                .source = .{
                                    .range = range,
                                    .resource = context.document_uri,
                                    .target_range = href_range,
                                    .href_text = content,
                                    .href_path_text = content,
                                    .href_range = href_range,
                                    .is_angle_bracket_link = false,
                                },
                                .href = href.external,
                            } });
                            cursor = close + 1;
                            continue;
                        }
                    }
                }
            }
        }
        cursor = index + 1;
    }
}

fn hasWhitespace(value: []const u8) bool {
    for (value) |byte| if (isJsWhitespace(byte)) return true;
    return false;
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

// ─── HTML links ─────────────────────────────────────────────────────────────

const HtmlAttr = struct { tag: []const u8, attr: []const u8 };
const html_attrs = [_]HtmlAttr{
    .{ .tag = "img", .attr = "src" },
    .{ .tag = "video", .attr = "src" },
    .{ .tag = "video", .attr = "poster" },
    .{ .tag = "video", .attr = "placeholder" },
    .{ .tag = "audio", .attr = "src" },
    .{ .tag = "source", .attr = "src" },
    .{ .tag = "a", .attr = "href" },
};

fn scanHtmlLinks(context: *Context) !void {
    const text = context.document.text;
    var cursor_pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, cursor_pos, '<')) |index| {
        if (std.mem.startsWith(u8, text[index..], "<!--")) {
            if (context.no_link.containsExcept(context.document.positionAt(index), .html_block)) {
                cursor_pos = index + 1;
                continue;
            }
            const end = std.mem.indexOfPos(u8, text, index + 4, "-->") orelse break;
            cursor_pos = end + 3;
            continue;
        }
        if (index + 1 >= text.len) break;
        const next_ch = text[index + 1];
        if (next_ch == '!' or next_ch == '?' or next_ch == '/') {
            cursor_pos = index + 1;
            continue;
        }
        var cursor = index + 1;
        const tag_start = cursor;
        while (cursor < text.len and (std.ascii.isAlphanumeric(text[cursor]) or text[cursor] == '-')) cursor += 1;
        if (cursor == tag_start or (cursor < text.len and !isJsWhitespace(text[cursor]) and text[cursor] != '/' and text[cursor] != '>')) {
            cursor_pos = index + 1;
            continue;
        }
        const tag = text[tag_start..cursor];
        var has_attr = false;
        for (html_attrs) |entry| {
            if (std.ascii.eqlIgnoreCase(tag, entry.tag)) {
                has_attr = true;
                break;
            }
        }
        if (!has_attr) {
            cursor_pos = cursor;
            continue;
        }
        if (context.no_link.containsExcept(context.document.positionAt(index), .html_block)) {
            cursor_pos = index + 1;
            continue;
        }
        while (cursor < text.len and text[cursor] != '>') {
            if (isJsWhitespace(text[cursor]) or text[cursor] == '/') {
                cursor += 1;
                continue;
            }
            const name_start = cursor;
            while (cursor < text.len and (std.ascii.isAlphanumeric(text[cursor]) or text[cursor] == '-' or text[cursor] == '_' or text[cursor] == ':')) cursor += 1;
            if (cursor == name_start) {
                cursor += 1;
                continue;
            }
            const name = text[name_start..cursor];
            while (cursor < text.len and isJsWhitespace(text[cursor])) cursor += 1;
            if (cursor >= text.len or text[cursor] != '=') {
                while (cursor < text.len and !isJsWhitespace(text[cursor]) and text[cursor] != '>') cursor += 1;
                continue;
            }
            cursor += 1;
            while (cursor < text.len and isJsWhitespace(text[cursor])) cursor += 1;
            if (cursor >= text.len or (text[cursor] != '"' and text[cursor] != '\'')) {
                while (cursor < text.len and !isJsWhitespace(text[cursor]) and text[cursor] != '>') cursor += 1;
                continue;
            }
            const quote = text[cursor];
            const value_start = cursor + 1;
            const value_close = std.mem.indexOfScalarPos(u8, text, value_start, quote) orelse break;
            if (value_close >= text.len) break;
            const value = text[value_start..value_close];
            if (isLinkAttr(tag, name)) {
                if (!context.no_link.containsExcept(context.document.positionAt(value_start), .html_block)) {
                    if (try createHref(context, value)) |href| {
                        const href_range = rangeAt(context.document, value_start, value_close);
                        var source = sourceAt(
                            context,
                            href_range,
                            href_range,
                            value_start,
                            value_close,
                            value,
                            value,
                            false,
                            null,
                        );
                        source.is_html_link = true;
                        try context.links.append(.{ .link = .{
                            .source = source,
                            .href = href,
                        } });
                    }
                }
            }
            cursor = value_close + 1;
        }
        cursor_pos = if (cursor < text.len) cursor + 1 else text.len;
    }
}

fn isLinkAttr(tag: []const u8, attr: []const u8) bool {
    for (html_attrs) |entry| {
        if (std.ascii.eqlIgnoreCase(tag, entry.tag) and std.ascii.eqlIgnoreCase(attr, entry.attr)) return true;
    }
    return false;
}

const testing = @import("std").testing;

fn testLinks(allocator: Allocator, source: []const u8) !struct {
    document: TextDocument,
    parsed: @import("../../../parserAdapter.zig").Parsed,
    arena: *std.heap.ArenaAllocator,
    info: LinksInfo,
} {
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, source);
    errdefer document.deinit();
    var parsed = try @import("../../../parserAdapter.zig").parse(allocator, &document);
    errdefer parsed.deinit();
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const info = try compute(arena.allocator(), &document, &parsed.no_link_ranges, workspace_mod.empty_workspace);
    return .{ .document = document, .parsed = parsed, .arena = arena, .info = info };
}

fn rangesFor(info: LinksInfo, allocator: Allocator) ![]Range {
    const ranges = try allocator.alloc(Range, info.links.len);
    for (info.links, 0..) |*link, index| ranges[index] = link.source().range;
    return ranges;
}

test "document links: inline links, images and angle destinations" {
    const allocator = testing.allocator;
    var fixture = try testLinks(
        allocator,
        "[a](http://example.com) ![img](./cat.png)\n" ++
            "[b](<./a b.md#frag>)\n",
    );
    defer {
        fixture.info.deinit();
        fixture.arena.deinit();
        std.testing.allocator.destroy(fixture.arena);
        fixture.parsed.deinit();
        fixture.document.deinit();
    }
    try testing.expectEqual(@as(usize, 3), fixture.info.links.len);
    const ranges = try rangesFor(fixture.info, allocator);
    defer allocator.free(ranges);
    try testing.expectEqual(Range.create(0, 0, 0, 23), ranges[0]);
    try testing.expectEqual(Range.create(0, 24, 0, 41), ranges[1]);
    try testing.expectEqual(Range.create(1, 0, 1, 20), ranges[2]);
    try testing.expect(fixture.info.links[2].link.source.href_fragment_range != null);
    try testing.expectEqualStrings("./a b.md", fixture.info.links[2].link.source.href_path_text);
}

test "document links: reference links, definitions and checkboxes" {
    const allocator = testing.allocator;
    var fixture = try testLinks(
        allocator,
        "[text][ref] [short] [x] [empty][]\n" ++
            "- [x] task\n" ++
            "[ref]: http://example.com\n",
    );
    defer {
        fixture.info.deinit();
        fixture.arena.deinit();
        std.testing.allocator.destroy(fixture.arena);
        fixture.parsed.deinit();
        fixture.document.deinit();
    }
    try testing.expectEqual(@as(usize, 5), fixture.info.links.len);
    try testing.expect(fixture.info.definitions.lookup("REF") != null);
}

test "document links: autolinks and html links" {
    const allocator = testing.allocator;
    var fixture = try testLinks(
        allocator,
        "<https://example.com> text <img src=\"cat.png\">\n\n" ++
            "<a href='dog.png'>dog</a>\n",
    );
    defer {
        fixture.info.deinit();
        fixture.arena.deinit();
        std.testing.allocator.destroy(fixture.arena);
        fixture.parsed.deinit();
        fixture.document.deinit();
    }
    try testing.expectEqual(@as(usize, 3), fixture.info.links.len);
}
