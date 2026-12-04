// Port of `vscode-markdown-languageservice/src/languageFeatures/smartSelect.ts`.
//
// Native adaptations:
// - selection ranges are an owned, request-aligned slice of parent-linked
//   `SelectionRange` values instead of LSP objects plus `coalesce`. `slots`
//   keeps the upstream `provideSelectionRanges` result order for every
//   requested position; `count()` reports the number of non-empty results,
//   which is what upstream `coalesce` returns;
// - inline emphasis/strong/code ranges are read from the AST-derived metadata
//   in `parserAdapter.zig` instead of the upstream per-line regular
//   expressions. There is no regex engine in the terminal port, and the
//   parser metadata preserves nesting that a line scanner would lose;
// - the document link provider's cached `MdLink` list is passed in directly
//   instead of being queried asynchronously. The same document-local link
//   data is used, in the same order, so the "innermost image link last" rule
//   is preserved;
// - the table of contents is passed in instead of the upstream provider.
//   Native TOC entries are header-only, matching the upstream filter.
//
// Positions are zero-based UTF-8 byte columns (AGENTS.md), not LSP UTF-16
// columns.

const std = @import("std");
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const SmartSelectToken = parser_adapter.SmartSelectToken;
const InlineSpan = parser_adapter.InlineSpan;
const InlineSpanKind = parser_adapter.InlineSpanKind;
const TableCellSpan = parser_adapter.TableCellSpan;

const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const document_link = @import("../types/documentLink.zig");
const LinkHref = document_link.LinkHref;
const MdLink = document_link.MdLink;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const document_links = @import("../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;

pub const SelectionRange = struct {
    range: Range,
    parent: ?*SelectionRange = null,
};

pub const SelectionRanges = struct {
    arena: std.heap.ArenaAllocator,
    /// One slot per requested position, in request order. A null slot matches
    /// an upstream `undefined` entry (dropped by `coalesce`).
    slots: []?*SelectionRange,

    pub fn deinit(self: *SelectionRanges) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Number of non-empty selection ranges, the length upstream returns after
    /// `coalesce`.
    pub fn count(self: *const SelectionRanges) usize {
        var total: usize = 0;
        for (self.slots) |slot| {
            if (slot != null) total += 1;
        }
        return total;
    }

    pub fn at(self: *const SelectionRanges, index: usize) ?*SelectionRange {
        if (index >= self.slots.len) return null;
        return self.slots[index];
    }
};

const Context = struct {
    arena: Allocator,
    document: *const TextDocument,
    toc: *const TableOfContents,
    links: *const LinksInfo,
    tokens: []const SmartSelectToken,
    inline_spans: []const InlineSpan,
    table_cells: []const TableCellSpan,
};

/// Port of `MdSelectionRangeProvider.provideSelectionRanges`. The returned
/// ranges and their parent chains are owned by `SelectionRanges`.
pub fn provideSelectionRanges(
    allocator: Allocator,
    document: *const TextDocument,
    parsed: *const parser_adapter.Parsed,
    toc: *const TableOfContents,
    links: *const LinksInfo,
    positions: []const Position,
) !SelectionRanges {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = try parser_adapter.collectSmartSelect(arena, parsed.root, document);
    const context = Context{
        .arena = arena,
        .document = document,
        .toc = toc,
        .links = links,
        .tokens = tokens.blocks,
        .inline_spans = tokens.inline_spans,
        .table_cells = tokens.table_cells,
    };

    const slots = try arena.alloc(?*SelectionRange, positions.len);
    for (positions, 0..) |position, index| {
        slots[index] = try provideSelectionRange(&context, position);
    }

    return .{ .arena = arena_state, .slots = slots };
}

fn provideSelectionRange(context: *const Context, position: Position) !?*SelectionRange {
    const header_range = try getHeaderSelectionRange(context, position);
    const block_range = try getBlockSelectionRange(context, position, header_range);
    const inline_range = try createInlineRange(context, position, block_range);
    return inline_range orelse block_range orelse header_range;
}

// ─── Header selection ───────────────────────────────────────────────────────

fn getHeaderSelectionRange(context: *const Context, position: Position) !?*SelectionRange {
    var headers = std.array_list.Managed(*const TocHeaderEntry).init(context.arena);
    for (context.toc.entries) |*entry| {
        if (entry.section_range.start.line <= position.line and
            entry.section_range.end.line >= position.line)
        {
            try headers.append(entry);
        }
    }
    if (headers.items.len == 0) return null;

    // Upstream sorts by declaration line difference, i.e. ascending
    // declaration line. Insertion sort keeps the stable order for equal keys.
    std.sort.insertion(*const TocHeaderEntry, headers.items, {}, lessHeaderDeclaration);

    var header_on_this_line = false;
    for (context.toc.entries) |entry| {
        if (entry.declaration_range.start.line == position.line) {
            header_on_this_line = true;
            break;
        }
    }

    var current_range: ?*SelectionRange = null;
    for (headers.items, 0..) |header, index| {
        const is_closest = index == headers.items.len - 1;
        const child_start = try getFirstChildHeader(context, header);
        current_range = try createHeaderRange(
            context,
            header,
            is_closest,
            header_on_this_line,
            current_range,
            child_start,
        );
    }
    return current_range;
}

fn lessHeaderDeclaration(_: void, left: *const TocHeaderEntry, right: *const TocHeaderEntry) bool {
    return left.declaration_range.start.line < right.declaration_range.start.line;
}

fn createHeaderRange(
    context: *const Context,
    header: *const TocHeaderEntry,
    is_closest_header: bool,
    on_header_line: bool,
    parent: ?*SelectionRange,
    start_of_child_range: ?Position,
) !*SelectionRange {
    const range = header.section_range;
    const content_range = Range.fromPositions(
        Position.create(range.start.line + 1, range.start.character),
        range.end,
    );

    if (on_header_line and is_closest_header and start_of_child_range != null) {
        // Selection was made on this header line, so select the header plus
        // its content up to the start of its first child, then all content.
        return makeSelectionRange(
            context,
            range_mod.modifyRange(range, null, start_of_child_range),
            try makeSelectionRange(context, range, parent),
        );
    } else if (on_header_line and is_closest_header) {
        // Selection on the header line with no children expands to the whole
        // section.
        return makeSelectionRange(context, range, parent);
    } else if (is_closest_header and start_of_child_range != null) {
        // Selection within content with children: content up to the first
        // child, then all content, then the header.
        return makeSelectionRange(
            context,
            range_mod.modifyRange(content_range, null, start_of_child_range),
            try makeSelectionRange(
                context,
                content_range,
                try makeSelectionRange(context, range, parent),
            ),
        );
    }
    return makeSelectionRange(
        context,
        content_range,
        try makeSelectionRange(context, range, parent),
    );
}

fn getFirstChildHeader(context: *const Context, header: *const TocHeaderEntry) !?Position {
    var child: ?*const TocHeaderEntry = null;
    for (context.toc.entries) |*candidate| {
        if (!header.section_range.containsRange(candidate.section_range)) continue;
        if (candidate.section_range.start.line <= header.section_range.start.line) continue;
        if (child == null or
            candidate.declaration_range.start.line < child.?.declaration_range.start.line)
        {
            child = candidate;
        }
    }
    const entry = child orelse return null;
    const child_start = entry.section_range.start;
    // Upstream: translate(childRange, { lineDelta: -1,
    // characterDelta: getLine(document, line - 1).length }).
    if (child_start.line == 0) return child_start;
    const line_text = context.document.getLine(child_start.line - 1);
    return Position.create(child_start.line - 1, child_start.character + line_text.len);
}

// ─── Block selection ────────────────────────────────────────────────────────

fn getBlockSelectionRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    var enclosing = std.array_list.Managed(*const SmartSelectToken).init(context.arena);
    for (context.tokens) |*token| {
        const map = token.map;
        if (!(map[0] <= position.line and map[1] > position.line)) continue;
        if (parent) |parent_range| {
            if (!(map[0] >= parent_range.range.start.line and
                map[1] <= parent_range.range.end.line + 1))
            {
                continue;
            }
        }
        try enclosing.append(token);
    }
    if (enclosing.items.len == 0) return null;

    // Upstream sorts by block size, largest first. Stable for equal sizes.
    std.sort.insertion(*const SmartSelectToken, enclosing.items, {}, largerBlockFirst);

    var current_range: ?*SelectionRange = null;
    var next_index: usize = 0;
    if (parent) |parent_range| {
        current_range = parent_range;
    } else {
        current_range = try createBlockRange(context, enclosing.items[0], position.line, null);
        next_index = 1;
    }
    for (enclosing.items[next_index..]) |token| {
        current_range = try createBlockRange(context, token, position.line, current_range);
    }
    return current_range;
}

fn largerBlockFirst(_: void, left: *const SmartSelectToken, right: *const SmartSelectToken) bool {
    const left_size = left.map[1] - left.map[0];
    const right_size = right.map[1] - right.map[0];
    return left_size > right_size;
}

fn isListKind(kind: parser_adapter.SmartSelectTokenKind) bool {
    return kind == .list_item or kind == .bullet_list or kind == .ordered_list;
}

fn createBlockRange(
    context: *const Context,
    token: *const SmartSelectToken,
    cursor_line: usize,
    parent: ?*SelectionRange,
) !*SelectionRange {
    if (token.kind == .fence) {
        return createFencedRange(context, token, cursor_line, parent);
    }

    var start_line = if (isEmptyOrWhitespace(context.document.getLine(token.map[0])))
        token.map[0] + 1
    else
        token.map[0];
    var end_line = if (start_line == token.map[1]) token.map[1] else token.map[1] - 1;

    if (token.kind == .paragraph and token.map[1] - token.map[0] == 2) {
        start_line = cursor_line;
        end_line = cursor_line;
    } else if (isListKind(token.kind) and isEmptyOrWhitespace(context.document.getLine(end_line))) {
        end_line -= 1;
    }

    // Table rows and table sections start at the first pipe character instead
    // of column 0.
    var start_character: usize = 0;
    if (token.kind == .tr or token.kind == .tbody or token.kind == .thead) {
        const line_text = context.document.getLine(start_line);
        if (std.mem.indexOfScalar(u8, line_text, '|')) |index| {
            start_character = index;
        }
    }

    const end_text = context.document.getLine(end_line);
    const range = Range.create(start_line, start_character, end_line, end_text.len);
    if (parent) |parent_range| {
        if (rangesEqual(parent_range.range, range)) return parent_range;
        if (rangeContains(parent_range.range, range)) {
            return makeSelectionRange(context, range, parent_range);
        }
    }
    return makeSelectionRange(context, range, null);
}

fn createFencedRange(
    context: *const Context,
    token: *const SmartSelectToken,
    cursor_line: usize,
    parent: ?*SelectionRange,
) !*SelectionRange {
    const start_line = token.map[0];
    const end_line = token.map[1] - 1;
    const on_fence_line = cursor_line == start_line or cursor_line == end_line;
    const fence_range = Range.create(
        start_line,
        0,
        end_line,
        context.document.getLine(end_line).len,
    );

    if (end_line - start_line > 2 and !on_fence_line) {
        const content_range = Range.create(
            start_line + 1,
            0,
            end_line - 1,
            context.document.getLine(end_line - 1).len,
        );
        return makeSelectionRange(
            context,
            content_range,
            try makeSelectionRange(context, fence_range, parent),
        );
    }

    if (parent) |parent_range| {
        if (rangesEqual(parent_range.range, fence_range)) return parent_range;
    }
    return makeSelectionRange(context, fence_range, parent);
}

// ─── Inline selection ───────────────────────────────────────────────────────

fn createInlineRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    const table_cell_selection = try createTableCellRange(context, position, parent);
    const inline_parent = table_cell_selection orelse parent;

    const bold_selection = try createBoldRange(context, position, inline_parent);
    const italic_selection = try createItalicRange(context, position, inline_parent);

    var combo_selection: ?*SelectionRange = null;
    if (bold_selection != null and italic_selection != null and
        !rangesEqual(bold_selection.?.range, italic_selection.?.range))
    {
        if (rangeContains(bold_selection.?.range, italic_selection.?.range)) {
            combo_selection = try createItalicRange(context, position, bold_selection);
        } else if (rangeContains(italic_selection.?.range, bold_selection.?.range)) {
            combo_selection = try createBoldRange(context, position, italic_selection);
        }
    }

    const emphasis_selection = combo_selection orelse bold_selection orelse italic_selection;
    const link_selection = try createLinkRange(
        context,
        position,
        emphasis_selection,
        table_cell_selection orelse parent,
    );
    const code_parent = if (link_selection) |link_sel|
        link_sel
    else if (emphasis_selection) |emph_sel|
        emph_sel
    else
        table_cell_selection orelse parent;
    const code_selection = try createCodeRange(
        context,
        position,
        code_parent,
    );

    // If emphasis is strictly inside the link text (e.g. `[**bold**](url)`),
    // return emphasis nested inside the link rather than shrinking from link
    // to emphasis.
    if (code_selection) |code| return code;
    if (link_selection) |link| {
        if (emphasis_selection) |emph| {
            if (!rangesEqual(emph.range, link.range) and rangeContains(link.range, emph.range)) {
                return try reparentRange(context, emph, link);
            }
        }
        return link;
    }
    return emphasis_selection orelse table_cell_selection;
}

fn reparentRange(context: *const Context, node: *SelectionRange, new_root_parent: *SelectionRange) !*SelectionRange {
    const parent = node.parent orelse return makeSelectionRange(context, node.range, new_root_parent);
    if (rangeContains(new_root_parent.range, parent.range) and !rangesEqual(new_root_parent.range, parent.range)) {
        const reparented = try reparentRange(context, parent, new_root_parent);
        return makeSelectionRange(context, node.range, reparented);
    }
    return makeSelectionRange(context, node.range, new_root_parent);
}

fn createBoldRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    const span = findInlineSpan(context, .strong, position) orelse return null;
    const content_and_markers = try makeSelectionRange(context, spanRange(span), parent);
    const content = try makeSelectionRange(context, spanContentRange(span), content_and_markers);

    const cursor = position.character;
    const start = span.start.character;
    const end = span.end.character;
    const on_markers = cursor == start or
        (start + 1 <= end and cursor == start + 1) or
        cursor == end or
        (end > 0 and cursor == end - 1);
    return if (on_markers) content_and_markers else content;
}

fn createItalicRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    return createSingleMarkerRange(context, .emphasis, position, parent);
}

fn createCodeRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    return createSingleMarkerRange(context, .code, position, parent);
}

fn createSingleMarkerRange(
    context: *const Context,
    kind: InlineSpanKind,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    const span = findInlineSpan(context, kind, position) orelse return null;
    const content_and_type = try makeSelectionRange(context, spanRange(span), parent);
    const content = try makeSelectionRange(context, spanContentRange(span), content_and_type);
    const cursor = position.character;
    const on_type = cursor < span.content_start.character or cursor > span.content_end.character or
        cursor == span.start.character or cursor == span.end.character;
    return if (on_type) content_and_type else content;
}

fn findInlineSpan(context: *const Context, kind: InlineSpanKind, position: Position) ?InlineSpan {
    for (context.inline_spans) |span| {
        if (span.kind != kind) continue;
        if (span.start.line != position.line or span.end.line != position.line) continue;
        if (position.character >= span.start.character and
            position.character <= span.end.character)
        {
            return span;
        }
    }
    return null;
}

fn spanRange(span: InlineSpan) Range {
    return Range.fromPositions(span.start, span.end);
}

fn spanContentRange(span: InlineSpan) Range {
    return Range.fromPositions(span.content_start, span.content_end);
}

// ─── Table cell selection ───────────────────────────────────────────────────

fn createTableCellRange(
    context: *const Context,
    position: Position,
    parent: ?*SelectionRange,
) !?*SelectionRange {
    for (context.table_cells) |cell| {
        if (cell.line != position.line) continue;
        if (!(position.character >= cell.start and position.character < cell.end)) continue;

        const cell_range = Range.create(cell.line, cell.start, cell.line, cell.end);
        const cell_selection = try makeSelectionRange(context, cell_range, parent);

        // Inner content range: everything between the pipe characters.
        const content_start = cell.start + 1;
        const content_end = cell.end - 1;
        if (position.character > cell.start and content_start < content_end) {
            const content_range = Range.create(cell.line, content_start, cell.line, content_end);
            if (!rangesEqual(content_range, cell_range)) {
                return makeSelectionRange(context, content_range, cell_selection);
            }
        }
        return cell_selection;
    }
    return null;
}

// ─── Link selection ─────────────────────────────────────────────────────────

fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |value| value.href,
        .definition => |value| value.href,
        .auto_link => |value| .{ .external = value.href },
    };
}

fn createLinkRange(
    context: *const Context,
    cursor_position: Position,
    emphasis_parent: ?*SelectionRange,
    fallback_parent: ?*SelectionRange,
) !?*SelectionRange {
    var selected: ?*const MdLink = null;
    for (context.links.links) |*link| {
        if (link.source().range.containsPosition(cursor_position)) {
            // Innermost nested image links are appended last, matching the
            // upstream `linksInRange.at(-1)` selection.
            selected = link;
        }
    }
    const link = selected orelse return null;
    const source = link.source();

    // Only use emphasis as parent when emphasis actually encloses the full link.
    const parent = if (emphasis_parent) |emph|
        (if (rangeContains(emph.range, source.range)) emph else fallback_parent)
    else
        fallback_parent;

    if (link.kind() == .auto_link) {
        return makeSelectionRange(
            context,
            source.href_range,
            try makeSelectionRange(context, source.range, parent),
        );
    }

    if (source.is_html_link) {
        return makeSelectionRange(context, source.href_range, parent);
    }

    const href = linkHref(link);
    switch (href) {
        .reference => if (rangesEqual(source.target_range, source.range)) {
            return makeSelectionRange(context, source.target_range, parent);
        },
        else => {},
    }

    const full_link_selection = try makeSelectionRange(context, source.range, parent);

    if (source.target_range.containsPosition(cursor_position)) {
        // Inside the href.
        if (link.kind() == .definition) {
            return makeSelectionRange(context, source.target_range, full_link_selection);
        }

        const dest_content = Range.fromPositions(
            shiftedPosition(source.target_range.start, 1),
            shiftedPosition(source.target_range.end, -1),
        );
        const link_dest_ranges = try makeSelectionRange(
            context,
            dest_content,
            try makeSelectionRange(context, source.target_range, full_link_selection),
        );

        if (source.title_range) |title_range| {
            if (title_range.containsPosition(cursor_position)) {
                return makeSelectionRange(context, title_range, link_dest_ranges);
            }
        }

        if (source.is_angle_bracket_link) {
            if (source.href_range.containsPosition(cursor_position)) {
                const angle_content = Range.fromPositions(
                    shiftedPosition(source.href_range.start, -1),
                    shiftedPosition(source.href_range.end, 1),
                );
                return makeSelectionRange(
                    context,
                    source.href_range,
                    try makeSelectionRange(context, angle_content, link_dest_ranges),
                );
            }
        }

        if (source.title_range != null) {
            return makeSelectionRange(context, source.href_range, link_dest_ranges);
        }

        return link_dest_ranges;
    }

    // Inside the text.
    if (link.* == .definition) {
        return makeSelectionRange(context, link.definition.ref_range, full_link_selection);
    }

    const start_offset = context.document.offsetAt(source.range.start);
    const text_delta: isize = if (start_offset < context.document.text.len and context.document.text[start_offset] == '!') 2 else 1;
    return makeSelectionRange(
        context,
        Range.fromPositions(
            shiftedPosition(source.range.start, text_delta),
            shiftedPosition(source.target_range.start, -1),
        ),
        full_link_selection,
    );
}

/// `Position.translate` with bounded clamping at character 0. Upstream can
/// produce a negative index for malformed links; clamping keeps the native
/// position type unsigned.
fn shiftedPosition(position: Position, character_delta: isize) Position {
    const value = @as(isize, @intCast(position.character)) + character_delta;
    return .{
        .line = position.line,
        .character = if (value < 0) 0 else @intCast(value),
    };
}

// ─── Range helpers ──────────────────────────────────────────────────────────

fn makeSelectionRange(
    context: *const Context,
    range: Range,
    parent: ?*SelectionRange,
) !*SelectionRange {
    if (parent) |parent_range| {
        if (rangesEqual(parent_range.range, range)) return parent_range;
    }
    const node = try context.arena.create(SelectionRange);
    node.* = .{ .range = range, .parent = parent };
    return node;
}

fn rangesEqual(left: Range, right: Range) bool {
    return position_mod.eql(left.start, right.start) and position_mod.eql(left.end, right.end);
}

fn rangeContains(outer: Range, inner: Range) bool {
    return outer.containsRange(inner);
}

fn isEmptyOrWhitespace(value: []const u8) bool {
    return std.mem.trim(u8, value, " \t\r\n\x0b\x0c").len == 0;
}

const testing = std.testing;

test "smart select: range helpers keep upstream containment and equality" {
    const outer = Range.create(0, 0, 3, 5);
    try testing.expect(rangeContains(outer, Range.create(1, 0, 2, 0)));
    try testing.expect(!rangeContains(outer, Range.create(0, 0, 4, 0)));
    try testing.expect(rangesEqual(outer, Range.create(0, 0, 3, 5)));
    try testing.expect(!rangesEqual(outer, Range.create(0, 0, 3, 4)));
    try testing.expect(isEmptyOrWhitespace(" \t\r\n"));
    try testing.expect(!isEmptyOrWhitespace(" x "));
}
