// Adapter from the `markdown-zig` CommonMark/GFM AST to the markdown-it-shaped
// token subset consumed by the ported
// `vscode-markdown-languageservice` algorithms.
//
// The upstream service takes an injected parser and never requires a specific
// implementation; this adapter is the native parser used by the in-process
// Markdown language service. It deliberately does not render anything: the
// terminal preview keeps its own `markdownTerminalRenderer.zig` consumer of
// the same AST.
//
// Adaptations recorded for the service README:
// - heading/block line maps are derived from AST positions. Markdown-it maps
//   are half-open `[start, end)` line ranges; AST positions carry one-based
//   inclusive last lines, so `end` is the one-based end line for most blocks.
//   Indented code blocks additionally trim trailing blank lines, matching
//   markdown-it's `code_block` map.
// - setext headings are identified from the multi-line heading position; ATX
//   headings use the `#` depth as markup.
// - link definitions have no AST position in `markdown-zig`; they are
//   recovered by the source scanner in `linkDefinitions.zig`, with the code /
//   HTML / inline-code exclusions computed here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const markdown = @import("markdown");

const parser = @import("vscode-markdown-languageservice/src/parser.zig");
const Token = parser.Token;
const TokenType = parser.TokenType;
const text_document = @import("vscode-markdown-languageservice/src/types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("vscode-markdown-languageservice/src/types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("vscode-markdown-languageservice/src/types/range.zig");
const Range = range_mod.Range;
const no_link = @import("vscode-markdown-languageservice/src/util/noLinkRanges.zig");
const NoLinkRanges = no_link.NoLinkRanges;

pub const ParseError = markdown.ParseError;

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    root: *markdown.Node,
    tokens: []const Token,
    no_link_ranges: NoLinkRanges,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

// ─── Smart-selection token metadata ────────────────────────────────────────
//
// The markdown-it subset above is shaped for folding/TOC: it has no paragraph,
// list-container or table-range tokens, and its inline tokens carry no source
// spans. Smart selection needs the exact block maps and inline boundaries the
// upstream algorithm reads from markdown-it, so this view of the same AST adds
// only that reusable metadata. It is computed on demand and allocated in the
// caller's arena.

/// Block token kinds consumed by the smart-selection block walk. The names
/// mirror the markdown-it token types the upstream algorithm inspects.
pub const SmartSelectTokenKind = enum {
    paragraph,
    bullet_list,
    ordered_list,
    list_item,
    blockquote,
    table,
    thead,
    tbody,
    tr,
    fence,
    code_block,
    html_block,
    hr,
};

pub const SmartSelectToken = struct {
    kind: SmartSelectTokenKind,
    /// markdown-it half-open `[start, end)` line map.
    map: [2]usize,
};

pub const InlineSpanKind = enum { emphasis, strong, code };

/// Source boundaries of an inline emphasis/strong/code span. `start`/`end`
/// include the delimiters; `content_start`/`content_end` are the editable
/// content between them, matching the ranges upstream derives from its
/// per-line regular expressions.
pub const InlineSpan = struct {
    kind: InlineSpanKind,
    start: Position,
    end: Position,
    content_start: Position,
    content_end: Position,
};

/// Cell boundaries derived from one table-row source line, in the same
/// pipe-to-pipe form as upstream `getTableCellBoundaries`.
pub const TableCellSpan = struct {
    line: usize,
    /// Column of the leading pipe.
    start: usize,
    /// Column just past the trailing pipe.
    end: usize,
    /// Editable content between the pipes.
    content_start: usize,
    content_end: usize,
};

pub const SmartSelectTokens = struct {
    blocks: []SmartSelectToken,
    inline_spans: []InlineSpan,
    table_cells: []TableCellSpan,
};

const max_recursion_depth: usize = 512;

const Context = struct {
    arena: Allocator,
    document: *const TextDocument,
    tokens: std.ArrayList(Token),
    inline_code: std.ArrayList(Range),
    depth: usize = 0,
};

/// Parses `document.text` and builds the upstream token subset. The caller
/// owns the returned arena through `Parsed.deinit`.
pub fn parse(allocator: Allocator, document: *const TextDocument) ParseError!Parsed {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try markdown.parse(arena, document.text, .{
        .gfm = true,
        // The renderer uses the same nesting ceiling; adversarial documents
        // become an empty language-service result instead of a crash.
        .max_nesting = 512,
    });

    var context = Context{
        .arena = arena,
        .document = document,
        .tokens = .empty,
        .inline_code = .empty,
    };
    try collectTokens(&context, root);

    const tokens = try context.tokens.toOwnedSlice(context.arena);
    // Compute the no-link ranges before moving `arena_state` into the result.
    // `arena` points at the local `arena_state`; allocating through it after
    // the arena has been copied into the returned struct would push new nodes
    // onto the stale local list and leak them.
    const no_link_ranges = try no_link.compute(arena, tokens, context.inline_code.items);
    return .{
        .arena = arena_state,
        .root = root,
        .tokens = tokens,
        .no_link_ranges = no_link_ranges,
    };
}

/// Compact token/no-link representation without retaining the `markdown-zig` AST.
/// Used by persistent workspace caches that only need tokens and no-link ranges.
pub const CompactParsed = struct {
    tokens: []Token,
    no_link_ranges: NoLinkRanges,
};

pub fn parseCompact(
    out_arena: Allocator,
    scratch_allocator: Allocator,
    document: *const TextDocument,
) ParseError!CompactParsed {
    var ast_arena_state = std.heap.ArenaAllocator.init(scratch_allocator);
    defer ast_arena_state.deinit();
    const ast_arena = ast_arena_state.allocator();

    const root = try markdown.parse(ast_arena, document.text, .{
        .gfm = true,
        .max_nesting = 512,
    });

    var context = Context{
        .arena = ast_arena,
        .document = document,
        .tokens = .empty,
        .inline_code = .empty,
    };
    try collectTokens(&context, root);

    const tokens = try cloneTokens(out_arena, context.tokens.items);
    const no_link_ranges = try no_link.compute(out_arena, tokens, context.inline_code.items);
    return .{
        .tokens = tokens,
        .no_link_ranges = no_link_ranges,
    };
}

fn cloneTokens(arena: Allocator, source: []const Token) Allocator.Error![]Token {
    if (source.len == 0) return &.{};
    const out = try arena.alloc(Token, source.len);
    for (source, 0..) |token, idx| {
        out[idx] = .{
            .type = token.type,
            .markup = if (token.markup.len > 0) try arena.dupe(u8, token.markup) else "",
            .content = if (token.content.len > 0) try arena.dupe(u8, token.content) else "",
            .map = token.map,
            .children = if (token.children.len > 0) try cloneTokens(arena, token.children) else &.{},
        };
    }
    return out;
}

/// Builds the smart-selection view of the parsed AST. The caller owns the
/// returned slices through the arena passed in (they borrow the document and
/// the AST, neither of which is copied).
pub fn collectSmartSelect(
    arena: Allocator,
    root: *markdown.Node,
    document: *const TextDocument,
) ParseError!SmartSelectTokens {
    var context = SmartSelectContext{
        .arena = arena,
        .document = document,
        .blocks = .empty,
        .inline_spans = .empty,
        .table_cells = .empty,
    };
    try collectSmartSelectBlock(&context, root);
    return .{
        .blocks = try context.blocks.toOwnedSlice(context.arena),
        .inline_spans = try context.inline_spans.toOwnedSlice(context.arena),
        .table_cells = try context.table_cells.toOwnedSlice(context.arena),
    };
}

const SmartSelectContext = struct {
    arena: Allocator,
    document: *const TextDocument,
    blocks: std.ArrayList(SmartSelectToken),
    inline_spans: std.ArrayList(InlineSpan),
    table_cells: std.ArrayList(TableCellSpan),
    depth: usize = 0,
};

const RawInlineSpan = struct {
    kind: InlineSpanKind,
    start: usize,
    end: usize,
    content_start: usize,
    content_end: usize,
};

const InlineCollectContext = struct {
    arena: Allocator,
    source: []const u8,
    spans: *std.ArrayList(RawInlineSpan),
    claims: *std.AutoHashMap(usize, usize),
    depth: usize = 0,
};

fn collectSmartSelectBlock(context: *SmartSelectContext, node: *markdown.Node) ParseError!void {
    if (context.depth >= max_recursion_depth) return;
    context.depth += 1;
    defer context.depth -= 1;
    switch (node.data) {
        .heading => {
            // Headings are selected through their table-of-contents section,
            // not as block tokens (`heading_open` is excluded upstream too),
            // but their inline content still produces smart-select spans.
            try collectSmartSelectInlineChildren(context, node);
        },
        .paragraph => {
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{ .kind = .paragraph, .map = map });
            }
            try collectSmartSelectInlineChildren(context, node);
        },
        .list => |list| {
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{
                    .kind = if (list.ordered) .ordered_list else .bullet_list,
                    .map = map,
                });
            }
            try collectSmartSelectChildren(context, node);
        },
        .list_item => {
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{ .kind = .list_item, .map = map });
            }
            try collectSmartSelectChildren(context, node);
        },
        .blockquote => {
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{ .kind = .blockquote, .map = map });
            }
            try collectSmartSelectChildren(context, node);
        },
        .table => try collectSmartSelectTable(context, node),
        .code => {
            if (codeToken(context.document, node)) |token| {
                try context.blocks.append(context.arena, .{ .kind = token.kind, .map = token.map });
            }
        },
        .html => |html| {
            if (!isBlockHtmlNode(node)) return;
            if (isAutolinkHtml(html)) return;
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{ .kind = .html_block, .map = map });
            }
        },
        .thematic_break => {
            if (blockMap(node)) |map| {
                try context.blocks.append(context.arena, .{ .kind = .hr, .map = map });
            }
        },
        else => try collectSmartSelectChildren(context, node),
    }
}

fn collectSmartSelectChildren(context: *SmartSelectContext, node: *markdown.Node) ParseError!void {
    var child = node.first_child;
    while (child) |next| : (child = next.next) try collectSmartSelectBlock(context, next);
}

fn collectSmartSelectInlineChildren(context: *SmartSelectContext, node: *markdown.Node) ParseError!void {
    var raw: std.ArrayList(RawInlineSpan) = .empty;
    var claims = std.AutoHashMap(usize, usize).init(context.arena);
    var inline_context = InlineCollectContext{
        .arena = context.arena,
        .source = context.document.text,
        .spans = &raw,
        .claims = &claims,
    };
    var child = node.first_child;
    while (child) |next| : (child = next.next) try collectInlineNode(&inline_context, next);
    try appendDocumentInlineSpans(context, raw.items);
}

fn appendDocumentInlineSpans(context: *SmartSelectContext, raw_spans: []const RawInlineSpan) ParseError!void {
    for (raw_spans) |span| {
        try context.inline_spans.append(context.arena, .{
            .kind = span.kind,
            .start = context.document.positionAt(span.start),
            .end = context.document.positionAt(span.end),
            .content_start = context.document.positionAt(span.content_start),
            .content_end = context.document.positionAt(span.content_end),
        });
    }
}

fn collectInlineNode(context: *InlineCollectContext, node: *markdown.Node) ParseError!void {
    if (context.depth >= max_recursion_depth) return;
    context.depth += 1;
    defer context.depth -= 1;
    switch (node.data) {
        .inline_code => {
            const position = node.position orelse return;
            try appendCodeInlineSpan(context, position.start.offset, position.end.offset);
        },
        .emphasis, .strong => {
            // Children are visited first so nested constructs sharing a marker
            // run claim the delimiters closest to the content, leaving the
            // outer delimiters to the enclosing node.
            var child = node.first_child;
            while (child) |next| : (child = next.next) try collectInlineNode(context, next);
            const position = node.position orelse return;
            const is_strong = node.data == .strong;
            try appendEmphasisInlineSpan(
                context,
                is_strong,
                if (is_strong) 2 else 1,
                position.start.offset,
                position.end.offset,
            );
        },
        .image, .image_reference, .html, .break_, .inline_math, .footnote_reference => {},
        else => {
            var child = node.first_child;
            while (child) |next| : (child = next.next) try collectInlineNode(context, next);
        },
    }
}

fn appendEmphasisInlineSpan(
    context: *InlineCollectContext,
    is_strong: bool,
    required: usize,
    content_start: usize,
    content_end: usize,
) ParseError!void {
    const source = context.source;
    if (content_start >= content_end or content_end > source.len) return;

    const claimed_open = context.claims.get(content_start) orelse 0;
    const claimed_close = context.claims.get(content_end) orelse 0;
    if (claimed_open > content_start or content_end + claimed_close > source.len) return;
    const open_pos = content_start - claimed_open;
    const close_pos = content_end + claimed_close;
    const marker = emphasisMarker(source, open_pos, close_pos, required) orelse return;

    var full_start = content_start;
    if (open_pos >= required and countMarkerRunBefore(source, open_pos, marker) >= required) {
        full_start = open_pos - required;
    }

    var full_end = content_end;
    if (close_pos + required <= source.len and countMarkerRunAfter(source, close_pos, marker) >= required) {
        full_end = close_pos + required;
    }

    try context.claims.put(content_start, claimed_open + required);
    try context.claims.put(content_end, claimed_close + required);
    try context.spans.append(context.arena, .{
        .kind = if (is_strong) .strong else .emphasis,
        .start = full_start,
        .end = full_end,
        .content_start = content_start,
        .content_end = content_end,
    });
}

fn appendCodeInlineSpan(context: *InlineCollectContext, start: usize, end: usize) ParseError!void {
    const source = context.source;
    if (end <= start or end > source.len) return;
    var open_len: usize = 0;
    while (start + open_len < end and source[start + open_len] == '`') open_len += 1;
    var close_len: usize = 0;
    while (end - close_len > start and source[end - close_len - 1] == '`') close_len += 1;
    if (open_len == 0 or close_len == 0) return;
    const content_start = start + open_len;
    const content_end = end - close_len;
    if (content_start > content_end) return;
    try context.spans.append(context.arena, .{
        .kind = .code,
        .start = start,
        .end = end,
        .content_start = content_start,
        .content_end = content_end,
    });
}

fn emphasisMarker(source: []const u8, open_pos: usize, close_pos: usize, required: usize) ?u8 {
    // Prefer a marker that matches on both sides of the span (fixes `*__a__ b*`
    // where `open_pos` sits next to `_` while `close_pos` sits next to `*`).
    for ([_]u8{ '*', '_' }) |candidate| {
        if (open_pos >= required and close_pos + required <= source.len and
            countMarkerRunBefore(source, open_pos, candidate) >= required and
            countMarkerRunAfter(source, close_pos, candidate) >= required)
        {
            return candidate;
        }
    }
    if (open_pos > 0 and (source[open_pos - 1] == '*' or source[open_pos - 1] == '_')) return source[open_pos - 1];
    if (close_pos < source.len and (source[close_pos] == '*' or source[close_pos] == '_')) return source[close_pos];
    return null;
}

fn countMarkerRunBefore(source: []const u8, offset: usize, marker: u8) usize {
    var count: usize = 0;
    while (offset > count and source[offset - count - 1] == marker) count += 1;
    return count;
}

fn countMarkerRunAfter(source: []const u8, offset: usize, marker: u8) usize {
    var count: usize = 0;
    while (offset + count < source.len and source[offset + count] == marker) count += 1;
    return count;
}

fn collectSmartSelectTable(context: *SmartSelectContext, node: *markdown.Node) ParseError!void {
    const map = blockMap(node) orelse return;
    try context.blocks.append(context.arena, .{ .kind = .table, .map = map });

    const header_line = map[0];
    if (header_line >= context.document.lineCount()) return;
    try context.blocks.append(context.arena, .{ .kind = .thead, .map = .{ header_line, header_line + 1 } });
    try context.blocks.append(context.arena, .{ .kind = .tr, .map = .{ header_line, header_line + 1 } });
    try collectSmartSelectRow(context, header_line);

    // The AST table starts at the header row; the delimiter row is next and is
    // not a markdown-it `tr` token.
    const body_start = header_line + 2;
    const table_end = map[1];
    if (body_start >= table_end) return;
    try context.blocks.append(context.arena, .{ .kind = .tbody, .map = .{ body_start, table_end } });
    var line = body_start;
    while (line < table_end and line < context.document.lineCount()) : (line += 1) {
        try context.blocks.append(context.arena, .{ .kind = .tr, .map = .{ line, line + 1 } });
        try collectSmartSelectRow(context, line);
    }
}

/// Collects the row's cell boundaries and inline spans. Table cells have no
/// source positions in the native AST (the GFM table block parser copies cell
/// text), so the row line is reparsed once as inline content and the resulting
/// offsets are shifted back onto the document. This keeps the metadata
/// AST-derived while matching what upstream reads from the source line.
fn collectSmartSelectRow(context: *SmartSelectContext, line: usize) ParseError!void {
    const text = context.document.getLine(line);
    if (isTableSeparatorRow(text)) return;
    try collectTableCells(context, line, text);
    try collectRowInlineSpans(context, line, text);
}

fn collectTableCells(context: *SmartSelectContext, line: usize, text: []const u8) ParseError!void {
    const pipes = try findTablePipeOffsets(context.arena, text);
    if (pipes.len < 2) return;
    for (0..pipes.len - 1) |index| {
        const start = pipes[index];
        const end = pipes[index + 1] + 1;
        try context.table_cells.append(context.arena, .{
            .line = line,
            .start = start,
            .end = end,
            .content_start = start + 1,
            .content_end = end - 1,
        });
    }
}

fn findTablePipeOffsets(arena: Allocator, text: []const u8) ParseError![]usize {
    var pipes: std.ArrayList(usize) = .empty;
    var index: usize = 0;
    var backticks: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and backticks == 0 and index + 1 < text.len) {
            index += 2;
            continue;
        }
        if (text[index] == '`') {
            var run: usize = 0;
            while (index + run < text.len and text[index + run] == '`') : (run += 1) {}
            if (backticks == 0) {
                backticks = run;
            } else if (backticks == run) {
                backticks = 0;
            }
            index += run;
            continue;
        }
        if (text[index] == '|' and backticks == 0) {
            try pipes.append(arena, index);
        }
        index += 1;
    }
    return pipes.toOwnedSlice(arena);
}

fn collectRowInlineSpans(context: *SmartSelectContext, line: usize, text: []const u8) ParseError!void {
    const pipes = try findTablePipeOffsets(context.arena, text);
    if (pipes.len >= 2) {
        for (0..pipes.len - 1) |index| {
            const cell_start = pipes[index] + 1;
            const cell_end = pipes[index + 1];
            if (cell_start >= cell_end) continue;
            try collectCellInlineSpans(context, line, cell_start, text[cell_start..cell_end]);
        }
        return;
    }
    try collectCellInlineSpans(context, line, 0, text);
}

fn collectCellInlineSpans(context: *SmartSelectContext, line: usize, base_col: usize, text: []const u8) ParseError!void {
    const prefix = "x ";
    const synthetic = try std.mem.concat(context.arena, u8, &.{ prefix, text });
    const root = try markdown.parse(context.arena, synthetic, .{
        .gfm = true,
        .max_nesting = 512,
    });

    var raw: std.ArrayList(RawInlineSpan) = .empty;
    var claims = std.AutoHashMap(usize, usize).init(context.arena);
    var inline_context = InlineCollectContext{
        .arena = context.arena,
        .source = synthetic,
        .spans = &raw,
        .claims = &claims,
    };
    var child = root.first_child;
    while (child) |next| : (child = next.next) try collectInlineNode(&inline_context, next);

    for (raw.items) |span| {
        if (span.start < prefix.len or span.end < prefix.len or span.content_start < prefix.len or span.content_end < prefix.len) continue;
        const start = span.start - prefix.len;
        const end = span.end - prefix.len;
        const content_start = span.content_start - prefix.len;
        const content_end = span.content_end - prefix.len;
        if (start > text.len or end > text.len or content_start > content_end) continue;
        try context.inline_spans.append(context.arena, .{
            .kind = span.kind,
            .start = .{ .line = line, .character = base_col + start },
            .end = .{ .line = line, .character = base_col + end },
            .content_start = .{ .line = line, .character = base_col + content_start },
            .content_end = .{ .line = line, .character = base_col + content_end },
        });
    }
}

/// Port of `isTableSeparatorRow` from the upstream smart-selection provider:
/// a trimmed line wrapped in pipes whose content is only whitespace, pipes,
/// colons and dashes, with at least one dash.
fn isTableSeparatorRow(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '|' or trimmed[trimmed.len - 1] != '|') return false;
    const content = trimmed[1 .. trimmed.len - 1];
    var has_dash = false;
    for (content) |byte| switch (byte) {
        ' ', '\t', '\r', '\n', '\x0b', '\x0c', '|', ':' => {},
        '-' => has_dash = true,
        else => return false,
    };
    return has_dash;
}

fn collectTokens(context: *Context, node: *markdown.Node) ParseError!void {
    if (context.depth >= max_recursion_depth) return;
    context.depth += 1;
    defer context.depth -= 1;
    // Inline code spans are needed for the no-link ranges even when they live
    // inside a heading whose inline tokens are built separately.
    if (node.data == .inline_code) {
        if (node.position) |pos| {
            try context.inline_code.append(context.arena, .{
                .start = context.document.positionAt(pos.start.offset),
                .end = context.document.positionAt(pos.end.offset),
            });
        }
    }

    switch (node.data) {
        .heading => |heading| try appendHeading(context, node, heading.depth),
        .code => try appendCode(context, node),
        .html => |html| {
            // markdown-zig uses the same `html` node for inline HTML and HTML
            // blocks. Only block-level nodes become `html_block` tokens for the
            // folding/no-link algorithms.
            if (!isBlockHtmlNode(node)) return;
            if (isAutolinkHtml(html)) return;
            if (blockMap(node)) |map| {
                try context.tokens.append(context.arena, .{
                    .type = .html_block,
                    .content = html,
                    .map = map,
                });
            }
        },
        .list_item => {
            try appendBlockWithChildren(context, node, .list_item_open, .list_item_close);
        },
        .table => {
            if (blockMap(node)) |map| {
                try collectTableInlineCode(context, map);
            }
            try appendBlockWithChildren(context, node, .table_open, .table_close);
        },
        .blockquote => {
            try appendBlockWithChildren(context, node, .blockquote_open, .blockquote_close);
        },
        else => {
            var child = node.first_child;
            while (child) |next| : (child = next.next) try collectTokens(context, next);
        },
    }
}

fn appendBlockWithChildren(
    context: *Context,
    node: *markdown.Node,
    open_type: TokenType,
    close_type: TokenType,
) !void {
    const map = blockMap(node);
    try context.tokens.append(context.arena, .{ .type = open_type, .map = map });
    var child = node.first_child;
    while (child) |next| : (child = next.next) try collectTokens(context, next);
    try context.tokens.append(context.arena, .{ .type = close_type });
}

fn collectTableInlineCode(context: *Context, map: [2]usize) ParseError!void {
    var line = map[0];
    while (line < map[1] and line < context.document.lineCount()) : (line += 1) {
        const text = context.document.getLine(line);
        if (isTableSeparatorRow(text)) continue;
        var index: usize = 0;
        while (index < text.len) {
            if (text[index] == '\\' and index + 1 < text.len) {
                index += 2;
                continue;
            }
            if (text[index] != '`') {
                index += 1;
                continue;
            }
            const open_start = index;
            var run: usize = 0;
            while (index + run < text.len and text[index + run] == '`') : (run += 1) {}
            var scan = open_start + run;
            var found_end: ?usize = null;
            while (scan < text.len) {
                if (text[scan] == '`') {
                    var close_run: usize = 0;
                    while (scan + close_run < text.len and text[scan + close_run] == '`') : (close_run += 1) {}
                    if (close_run == run) {
                        found_end = scan + close_run;
                        break;
                    }
                    scan += close_run;
                    continue;
                }
                scan += 1;
            }
            if (found_end) |end| {
                try context.inline_code.append(context.arena, .{
                    .start = .{ .line = line, .character = open_start },
                    .end = .{ .line = line, .character = end },
                });
                index = end;
            } else {
                index = open_start + run;
            }
        }
    }
}

fn appendHeading(context: *Context, node: *markdown.Node, depth: u8) !void {
    const position = node.position orelse return;
    if (position.start.line == 0) return;
    const map = [2]usize{ position.start.line - 1, position.end.line };
    const markup: []const u8 = if (position.end.line > position.start.line)
        // Setext heading: the AST keeps the underline in the heading range.
        (if (depth == 1) "=" else "-")
    else
        try repeatedHash(context.arena, depth);

    try context.tokens.append(context.arena, .{
        .type = .heading_open,
        .markup = markup,
        .map = map,
    });

    var inline_children: std.ArrayList(Token) = .empty;
    var child = node.first_child;
    while (child) |next| : (child = next.next) try appendInlineToken(context, next, &inline_children);
    try context.tokens.append(context.arena, .{
        .type = .inline_,
        .map = map,
        .children = try inline_children.toOwnedSlice(context.arena),
    });
    try context.tokens.append(context.arena, .{ .type = .heading_close, .markup = markup, .map = map });
}

fn repeatedHash(arena: Allocator, depth: u8) ![]const u8 {
    const value = try arena.alloc(u8, depth);
    @memset(value, '#');
    return value;
}

/// Port of `TableOfContents.#tokenToPlainText` shape for the token types the
/// native AST exposes. Emphasis/link wrappers contribute their children; raw
/// HTML and image text are intentionally excluded, like the upstream switch.
fn appendInlineToken(context: *Context, node: *markdown.Node, out: *std.ArrayList(Token)) !void {
    if (context.depth >= max_recursion_depth) return;
    context.depth += 1;
    defer context.depth -= 1;
    switch (node.data) {
        .text => |text| try out.append(context.arena, .{ .type = .text, .content = text }),
        .inline_code => |code| {
            if (node.position) |pos| {
                try context.inline_code.append(context.arena, .{
                    .start = context.document.positionAt(pos.start.offset),
                    .end = context.document.positionAt(pos.end.offset),
                });
            }
            try out.append(context.arena, .{ .type = .code_inline, .content = code });
        },
        .image, .image_reference, .html, .break_ => {},
        else => {
            var child = node.first_child;
            while (child) |next| : (child = next.next) try appendInlineToken(context, next, out);
        },
    }
}

const CodeToken = struct {
    kind: SmartSelectTokenKind,
    map: [2]usize,
};

/// Shared fenced/indented code map derivation. `fence` and `code_block` are
/// the only kinds returned.
fn codeToken(document: *const TextDocument, node: *markdown.Node) ?CodeToken {
    const position = node.position orelse return null;
    if (position.start.line == 0) return null;
    const fenced = isFencedCode(document, position.start.offset);
    var map = [2]usize{ position.start.line - 1, position.end.line };
    if (!fenced) {
        // Indented code positions may include trailing blank (or blockquote-
        // blank `>`) lines, which markdown-it's `code_block` map omits.
        while (map[1] > position.start.line and isBlankOrBlockquoteBlank(document.getLine(map[1] - 1))) {
            map[1] -= 1;
        }
    }
    return .{
        .kind = if (fenced) .fence else .code_block,
        .map = map,
    };
}

fn appendCode(context: *Context, node: *markdown.Node) !void {
    const token = codeToken(context.document, node) orelse return;
    try context.tokens.append(context.arena, .{
        .type = if (token.kind == .fence) .fence else .code_block,
        .content = node.data.code.value,
        .map = token.map,
    });
}

fn blockMap(node: *markdown.Node) ?[2]usize {
    const position = node.position orelse return null;
    if (position.start.line == 0) return null;
    return .{ position.start.line - 1, position.end.line };
}

fn isBlockHtmlNode(node: *markdown.Node) bool {
    const parent = node.parent orelse return true;
    return switch (parent.data) {
        .root, .blockquote, .list_item, .footnote_definition => true,
        else => false,
    };
}

fn isAutolinkHtml(html: []const u8) bool {
    const trimmed = std.mem.trim(u8, html, " \t\r\n");
    if (trimmed.len < 4 or trimmed[0] != '<' or trimmed[trimmed.len - 1] != '>') return false;
    const content = trimmed[1 .. trimmed.len - 1];
    const colon = std.mem.indexOfScalar(u8, content, ':') orelse return false;
    if (colon < 2) return false;
    for (content[0..colon]) |byte| {
        if (!std.ascii.isAlphabetic(byte) and byte != '-' and byte != '+') return false;
    }
    if (std.mem.indexOfAny(u8, content[colon + 1 ..], " \t\r\n<>") != null) return false;
    return true;
}

fn isBlankOrBlockquoteBlank(line: []const u8) bool {
    for (line) |char| {
        if (char != ' ' and char != '\t' and char != '>') return false;
    }
    return true;
}

/// A fenced block's AST start offset points at the fence marker after any
/// container prefixes (`> `, list indentation). Up to three spaces are allowed
/// before three or more backticks/tildes, unless a tab already contributed
/// indentation before those spaces (indented code in a list item).
fn isFencedCode(document: *const TextDocument, offset: usize) bool {
    if (offset >= document.text.len) return false;
    const rest = document.text[offset..];
    const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const line = rest[0..line_end];
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    if (index > 0 and offset > 0 and document.text[offset - 1] == '\t') return false;
    if (index >= line.len) return false;
    const marker = line[index];
    if (marker != '`' and marker != '~') return false;
    var count: usize = 0;
    while (index + count < line.len and line[index + count] == marker) count += 1;
    return count >= 3;
}
