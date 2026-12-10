//! Terminal renderer for hover and document-preview markdown.
//!
//! Hover contents are rendered with `IMarkdownRendererService`
//! (`src/vs/platform/markdown/browser/markdownRenderer.ts`), which is a
//! VS Code-owned wrapper around the vendored marked parser: it applies custom
//! renderers, converts the result to HTML, sanitizes it and inserts it into the
//! DOM. The terminal has no HTML or CSS engine, so this file parses with the
//! pinned third-party `markdown-zig` CommonMark + GFM library (`mdast`) and
//! renders the same structure to styled cells. The observable structure of
//! hover markdown is kept: paragraphs, headings, nested and task lists, block
//! quotes, fenced and indented code blocks, tables, thematic breaks, emphasis,
//! strikethrough, inline code and links. Fenced code blocks are tokenized with
//! the tokenizers registered by the host when the fence language is known.
//!
//! Terminal substitutions, documented in `README.md` and
//! `docs/terminal-ui.md`:
//!  * editor-hover links render their label and keep destinations as metadata;
//!    file and web links are actionable. Other consumers can retain a URL
//!    suffix when they cannot activate the destination;
//!  * hover images render their alt text; the document preview keeps the alt
//!    text as its fallback and publishes displayable images as `img` elements;
//!  * tables render as box-drawing grids; a cell wraps within its column at
//!    browser break opportunities, and a word that cannot fit ends in the
//!    shared text-overflow marker. The hover caps columns because it does not
//!    know its width; the preview re-lays every table at the pane width from
//!    the columns' min-content/max-content widths;
//!  * raw HTML is dropped (there is no sanitizer/HTML renderer), except
//!    `<img>` tags, whose source and alt text keep the preview picture, and
//!    an `align="center"` wrapper, which centers image blocks in the preview;
//!  * a soft line break is preserved instead of being joined into the
//!    paragraph, because hover contents in the TUI are already line-oriented;
//!  * a tab is expanded to four spaces so cell width and painted width agree;
//!  * one blank line separates sibling blocks, substituting for the margins of
//!    the browser's block elements.
//!
//! `Mode.document` additionally stamps `data-line`-style block metadata and
//! heading anchors and joins soft line breaks, mirroring the Markdown preview's
//! `code-line` output. The metadata is ignored by hover. Strings are copied
//! into the renderer's arena, so callers may drop the markdown string after
//! `parse` returns.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("ui");
const markdown = @import("markdown");
const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;
const IState = @import("../languages.zig").IState;
const languages = @import("../languages.zig");
const NullState = @import("../languages/nullTokenize.zig").NullState;
const LineTokens = @import("../tokens/lineTokens.zig").LineTokens;
const TokenPacked = @import("../tokens/lineTokens.zig").TokenPacked;
const TokenMetadata = @import("../encodedTokenAttributes.zig").TokenMetadata;
const TokenizationRegistry = @import("../tokenizationRegistry.zig").TokenizationRegistry;
const slugify = @import("slugify.zig");

const Node = markdown.Node;
const NodeData = markdown.NodeData;
const Align = markdown.node.Align;

const tab_width: usize = 4;
const text_color = ui.Color{ .r = 204, .g = 204, .b = 204 };
const code_color = ui.Color{ .r = 215, .g = 186, .b = 125 };
/// Test fixture only; production code resolves `textCodeBlock.background` from
/// the active theme (see `ParseOptions.code_background`).
const test_code_background = ui.Color{ .r = 30, .g = 30, .b = 30 };
const code_block_color = ui.Color{ .r = 212, .g = 212, .b = 212 };
const link_color = ui.Color{ .r = 55, .g = 148, .b = 255 };
const heading_color = ui.Color{ .r = 235, .g = 235, .b = 235 };
const rule_color = ui.Color{ .r = 90, .g = 90, .b = 90 };

/// Nesting guards. `markdown-zig` already bounds block nesting at 512; the
/// renderer caps its own recursion so a hostile document cannot exhaust the
/// terminal stack while painting.
const max_block_depth: usize = 64;
const max_inline_depth: usize = 64;

/// The hover lays tables out without knowing its width. Columns are capped so
/// a single long cell cannot make the natural width unbounded; the participant
/// clips a table that is still wider than the hover box. The preview knows its
/// content width: `resolveTableWidths` starts from every column's max-content,
/// shrinks toward min-content when the table is too wide, and spreads the
/// surplus so the table fills the pane. A cell wraps within its column with the
/// UAX #14 break opportunities a browser table cell uses, and only a word with
/// no break opportunity overflows, where it ends in the same `…` marker the
/// shared text overflow uses.
const max_table_column_width: usize = 24;
const max_table_width: usize = 96;

const RenderError = Allocator.Error;

/// A document-mode image reference. The text of the span is the alt text so a
/// renderer without image support still shows readable content.
pub const Image = struct {
    url: []const u8,
    alt: []const u8,
    title: ?[]const u8 = null,
};

pub const Span = struct {
    text: []const u8,
    style: ui.Style = .{},
    /// Fenced/indented code. Wrapping keeps leading spaces for code spans even
    /// when the theme leaves their background transparent.
    is_code: bool = false,
    /// Destination metadata for document and interactive hover links.
    link: ?[]const u8 = null,
    /// Present on document-mode image spans. The preview document layout
    /// replaces the alt text with an image block when the file is displayable.
    image: ?Image = null,
};

pub const Mode = enum { hover, document };

/// HTML-like block kinds used by the terminal document preview. Upstream
/// attaches `class="code-line" data-line="..."` to the corresponding tokens.
pub const BlockKind = enum(u8) {
    none,
    heading1,
    heading2,
    heading3,
    heading4,
    heading5,
    heading6,
    paragraph,
    block_quote,
    list_item,
    code_block,
    table,
    table_row,
    thematic_break,
    footnote,
};

pub const BlockInfo = struct {
    /// Zero means no block (blank separator rows).
    id: u32 = 0,
    source_line: usize = 0,
    source_end_line: ?usize = null,
    kind: BlockKind = .none,
    depth: u16 = 0,
    anchor: ?[]const u8 = null,
};

pub const Line = struct {
    spans: []Span = &.{},
    /// Prefix spans repeated on wrapped continuation rows (block-quote bars,
    /// list indentation). Empty for unindented prose.
    continuation: []Span = &.{},
    /// Cells kept for the continuation of a wrapped line. For a rule line this
    /// is the width of `spans`; the widget draws the rule after the prefix.
    indent: usize = 0,
    /// A horizontal rule; the widget draws it to the available width.
    rule: bool = false,
    /// A table row line: already wrapped by the table renderer, so the widget
    /// keeps it on one physical row instead of wrapping it again.
    no_wrap: bool = false,
    /// Document-mode source/block metadata. Hover leaves this at the default.
    block: BlockInfo = .{},
    /// Inside an `<div align="center">` (raw HTML layout is otherwise
    /// dropped); the preview centers image placements on these lines.
    center: bool = false,

    pub fn width(self: Line) usize {
        var cells: usize = 0;
        for (self.spans) |span| cells += textWidth(span.text);
        return cells;
    }
};

pub const Content = struct {
    arena: std.heap.ArenaAllocator,
    lines: []Line,
    fence_languages: std.StringHashMapUnmanaged(void) = .empty,
    /// Parsed tables in document order. `start_line`/`line_count` name the
    /// parse-time layout in `lines`, which the preview re-lays at its width.
    tables: []Table = &.{},

    pub fn deinit(self: *Content) void {
        self.arena.deinit();
    }

    pub fn maxLineWidth(self: *const Content) usize {
        var width: usize = 0;
        for (self.lines) |line| width = @max(width, line.width());
        return width;
    }
};

const Definition = struct {
    url: []const u8,
    title: ?[]const u8,
};

const ParseState = struct {
    next_block_id: u32 = 1,
    slugs: slugify.SlugBuilder,
    fence_languages: std.StringHashMapUnmanaged(void) = .empty,
    tables: std.ArrayList(Table) = .empty,
    /// Nesting depth of raw HTML `<div align="center">` wrappers.
    html_center: usize = 0,
};

pub const TextRenderer = struct {
    context: *anyopaque,
    lookup: *const fn (*anyopaque, []const u8) ?[]const u8,
};

const Context = struct {
    io: std.Io,
    request_tokenizer: ?*const fn (std.Io, []const u8) void = null,
    mermaid: ?TextRenderer = null,
    math: ?TextRenderer = null,
    prefix: []const u8 = "",
    prefix_style: ui.Style = .{},
    /// Language used for a fenced code block without an info string.
    code_fence_fallback_language: []const u8 = "plaintext",
    /// Theme-resolved `textCodeBlock.background`; null keeps the surface
    /// background (hover popup, preview row) visible.
    code_background: ?ui.Color = null,
    mode: Mode = .hover,
    hover_link_labels_only: bool = false,
    /// Upstream `markdown.preview.breaks`: render soft line breaks as rows.
    preview_breaks: bool = false,
    block: BlockInfo = .{},
    state: ?*ParseState = null,

    fn withoutBlock(self: Context) Context {
        var result = self;
        result.block = .{};
        return result;
    }

    fn withBlock(self: Context, block: BlockInfo) Context {
        var result = self;
        result.block = block;
        return result;
    }

    fn withPrefix(self: Context, prefix: []const u8, style: ui.Style) Context {
        var result = self;
        result.prefix = prefix;
        result.prefix_style = style;
        return result;
    }
};

pub const ParseOptions = struct {
    /// Request the host grammar on first use of each fenced language.
    request_tokenizer: ?*const fn (std.Io, []const u8) void = null,
    mermaid: ?TextRenderer = null,
    math: ?TextRenderer = null,
    /// Upstream falls back to the editor's language when a fence has no info
    /// string. The participant supplies the model language here.
    code_fence_fallback_language: []const u8 = "plaintext",
    /// Theme-resolved `textCodeBlock.background`. Null leaves code spans
    /// transparent so the hover widget background shows through.
    code_background: ?ui.Color = null,
    mode: Mode = .hover,
    /// Editor hover renders labels without a destination suffix.
    hover_link_labels_only: bool = false,
    /// Document mode only: render source soft breaks as hard rows.
    preview_breaks: bool = false,
    /// Recolors the renderer's default prose color so callers can inherit a
    /// host theme foreground. Structured colors (code, links, headings) stay.
    text_color: ?ui.Color = null,
};

pub fn parse(parent: Allocator, io: std.Io, source: []const u8) !Content {
    return parseWithOptions(parent, io, source, .{});
}

/// Parses with the document metadata used by the Markdown preview.
pub fn parseDocument(parent: Allocator, io: std.Io, source: []const u8, options: ParseOptions) !Content {
    var document_options = options;
    document_options.mode = .document;
    return parseWithOptions(parent, io, source, document_options);
}

pub fn parseWithOptions(parent: Allocator, io: std.Io, source: []const u8, options: ParseOptions) !Content {
    var arena = std.heap.ArenaAllocator.init(parent);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    const root = markdown.parse(allocator, source, .{ .gfm = true, .math = options.mode == .document and options.math != null }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Invalid UTF-8 and pathological nesting are not worth failing a
        // hover over; keep the text readable instead.
        else => {
            const fallback_lines = try plainText(allocator, source);
            return .{ .arena = arena, .lines = fallback_lines };
        },
    };

    var definitions = std.StringHashMap(Definition).init(allocator);
    try collectDefinitions(&definitions, root);

    var state = ParseState{ .slugs = slugify.SlugBuilder.init(allocator) };
    var lines: std.ArrayList(Line) = .empty;
    try renderBlocks(allocator, &lines, &definitions, root, .{
        .request_tokenizer = options.request_tokenizer,
        .mermaid = options.mermaid,
        .math = options.math,
        .code_fence_fallback_language = options.code_fence_fallback_language,
        .code_background = options.code_background,
        .io = io,
        .mode = options.mode,
        .hover_link_labels_only = options.hover_link_labels_only,
        .preview_breaks = options.preview_breaks,
        .state = &state,
    }, true, 0);
    const owned_lines = try lines.toOwnedSlice(allocator);
    if (options.text_color) |color| {
        for (owned_lines) |*line| {
            recolorDefaultText(line.spans, color);
            recolorDefaultText(line.continuation, color);
        }
    }
    const tables = try state.tables.toOwnedSlice(allocator);
    // Tables nested in blockquotes/lists were rendered into a local line list,
    // so the index captured during rendering is relative to that list. Locate
    // each table in the final line array by its unique table block id.
    for (tables) |*table| {
        table.start_line = findTableStart(owned_lines, table) orelse 0;
        table.line_count = tableLineCount(owned_lines, table.start_line, table);
    }
    return .{
        .arena = arena,
        .lines = owned_lines,
        .fence_languages = state.fence_languages,
        .tables = tables,
    };
}

fn findTableStart(lines: []const Line, table: *const Table) ?usize {
    for (lines, 0..) |line, index| {
        if (line.block.id == table.table_block.id) return index;
    }
    return null;
}

fn tableLineCount(lines: []const Line, start: usize, table: *const Table) usize {
    var count: usize = 0;
    for (lines[start..]) |line| {
        var belongs = line.block.id == table.table_block.id;
        if (!belongs) {
            for (table.row_blocks) |block| {
                if (line.block.id == block.id) {
                    belongs = true;
                    break;
                }
            }
        }
        if (!belongs) break;
        count += 1;
    }
    return count;
}

fn recolorDefaultText(spans: []Span, color: ui.Color) void {
    for (spans) |*span| {
        const current = span.style.color orelse continue;
        if (std.meta.eql(current, text_color)) span.style.color = color;
    }
}

fn plainText(allocator: Allocator, source: []const u8) ![]Line {
    var lines: std.ArrayList(Line) = .empty;
    var iterator = std.mem.splitScalar(u8, source, '\n');
    while (iterator.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const expanded = try expandTabs(allocator, line);
        var spans: std.ArrayList(Span) = .empty;
        if (expanded.len > 0) {
            try spans.append(allocator, .{ .text = expanded, .style = .{ .color = text_color } });
        }
        try lines.append(allocator, .{ .spans = spans.items });
    }
    return lines.items;
}

fn collectDefinitions(definitions: *std.StringHashMap(Definition), node: *const Node) RenderError!void {
    if (node.data == .definition) {
        const definition = node.data.definition;
        const entry = try definitions.getOrPut(definition.identifier);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .url = definition.url, .title = definition.title };
        }
    }
    var child = node.first_child;
    while (child) |current| : (child = current.next) {
        try collectDefinitions(definitions, current);
    }
}

fn nextBlock(ctx: Context, node: *const Node, kind: BlockKind, depth: usize) BlockInfo {
    if (ctx.mode != .document) return .{};
    const state = ctx.state orelse return .{};
    const id = state.next_block_id;
    state.next_block_id += 1;
    const position = node.position orelse return .{
        .id = id,
        .kind = kind,
        .depth = @intCast(@min(depth, std.math.maxInt(u16))),
    };
    const start: usize = position.start.line -| 1;
    const end: usize = @max(start, position.end.line -| 1);
    return .{
        .id = id,
        .source_line = start,
        .source_end_line = end,
        .kind = kind,
        .depth = @intCast(@min(depth, std.math.maxInt(u16))),
    };
}

fn headingKind(depth: u8) BlockKind {
    return switch (depth) {
        1 => .heading1,
        2 => .heading2,
        3 => .heading3,
        4 => .heading4,
        5 => .heading5,
        else => .heading6,
    };
}

fn headingStyle(kind: BlockKind) ui.Style {
    var style = ui.Style{ .bold = true, .color = heading_color };
    if (kind == .heading1) style.underline = true;
    if (kind == .heading5 or kind == .heading6) style.dim = true;
    return style;
}

fn headingAnchor(ctx: Context, node: *const Node) !?[]const u8 {
    if (ctx.mode != .document) return null;
    const state = ctx.state orelse return null;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(state.slugs.allocator);
    try flattenText(state.slugs.allocator, &text, node);
    const trimmed = std.mem.trim(u8, text.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try state.slugs.add(trimmed);
}

fn isDocument(ctx: Context) bool {
    return ctx.mode == .document;
}

fn makeLine(
    allocator: Allocator,
    ctx: Context,
    spans: []const Span,
    extra_indent: usize,
    rule: bool,
    no_wrap: bool,
) !Line {
    var all: std.ArrayList(Span) = .empty;
    var continuation: std.ArrayList(Span) = .empty;
    if (ctx.prefix.len > 0) {
        const prefix = Span{ .text = ctx.prefix, .style = ctx.prefix_style };
        try all.append(allocator, prefix);
        try continuation.append(allocator, prefix);
    }
    try all.appendSlice(allocator, spans);
    return .{
        .spans = try all.toOwnedSlice(allocator),
        .continuation = try continuation.toOwnedSlice(allocator),
        .indent = textWidth(ctx.prefix) + extra_indent,
        .rule = rule,
        .no_wrap = no_wrap,
        .block = ctx.block,
        .center = if (ctx.state) |state| state.html_center > 0 else false,
    };
}

fn prependSpan(allocator: Allocator, line: *Line, text: []const u8, style: ui.Style) !void {
    if (text.len == 0) return;
    const spans = try allocator.alloc(Span, line.spans.len + 1);
    spans[0] = .{ .text = text, .style = style };
    @memcpy(spans[1..], line.spans);
    line.spans = spans;
}

fn prependContinuation(allocator: Allocator, line: *Line, text: []const u8, style: ui.Style) !void {
    if (text.len == 0) return;
    const spans = try allocator.alloc(Span, line.continuation.len + 1);
    spans[0] = .{ .text = text, .style = style };
    @memcpy(spans[1..], line.continuation);
    line.continuation = spans;
}

fn spaces(allocator: Allocator, count: usize) ![]const u8 {
    const result = try allocator.alloc(u8, count);
    @memset(result, ' ');
    return result;
}

fn expandTabs(allocator: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) {
        return try allocator.dupe(u8, text);
    }
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (ch == '\t') {
            try out.appendNTimes(allocator, ' ', tab_width);
        } else {
            try out.append(allocator, ch);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn renderBlocks(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    parent: *const Node,
    ctx: Context,
    separate_blocks: bool,
    depth: usize,
) RenderError!void {
    if (depth > max_block_depth) return;
    var emitted: usize = 0;
    var child = parent.first_child;
    while (child) |node| : (child = node.next) {
        var block_lines: std.ArrayList(Line) = .empty;
        try renderBlock(allocator, &block_lines, definitions, node, ctx, depth);
        if (block_lines.items.len == 0) continue;
        if (emitted > 0 and separate_blocks) {
            try out.append(allocator, try makeLine(allocator, ctx, &.{}, 0, false, false));
        }
        try out.appendSlice(allocator, block_lines.items);
        emitted += 1;
    }
}

fn renderBlock(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    if (depth > max_block_depth) return;
    switch (node.data) {
        .paragraph => try renderParagraph(allocator, out, definitions, node, ctx, depth),
        .heading => try renderHeading(allocator, out, definitions, node, ctx, depth),
        .code => try renderCode(allocator, out, node, ctx, depth),
        .thematic_break => {
            const block = nextBlock(ctx, node, .thematic_break, depth);
            try out.append(allocator, try makeLine(allocator, ctx.withBlock(block), &.{}, 0, true, false));
        },
        .blockquote => try renderQuote(allocator, out, definitions, node, ctx, depth),
        .list => try renderList(allocator, out, definitions, node, ctx, depth),
        .table => try renderTable(allocator, out, definitions, node, ctx, depth),
        .footnote_definition => try renderFootnoteDefinition(allocator, out, definitions, node, ctx, depth),
        .math => |source| {
            const block = nextBlock(ctx, node, .paragraph, depth);
            const text = if (ctx.math) |renderer| renderer.lookup(renderer.context, source) orelse source else source;
            var rows = std.mem.splitScalar(u8, text, '\n');
            while (rows.next()) |row| {
                const copy = try allocator.dupe(u8, row);
                try out.append(allocator, try makeLine(allocator, ctx.withBlock(block), &.{.{ .text = copy, .style = .{ .color = code_color } }}, 0, false, false));
            }
        },
        .html => |html| {
            updateHtmlCenter(ctx, html);
            var builder = InlineBuilder.init(allocator, ctx.withBlock(nextBlock(ctx, node, .paragraph, depth)), out);
            try builder.appendHtmlImages(html);
            if (builder.spans.items.len > 0) try builder.finish();
        },
        .definition, .yaml, .toml => {},
        .mdx_flow_expression, .mdx_text_expression, .mdx_jsx_flow_element, .mdx_jsx_text_element => {},
        else => {},
    }
}

fn renderParagraph(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) !void {
    const block_ctx = ctx.withBlock(nextBlock(ctx, node, .paragraph, depth));
    var builder = InlineBuilder.init(allocator, block_ctx, out);
    try renderInlineChildren(allocator, &builder, node, .{ .color = text_color }, definitions, depth);
    try builder.finish();
}

fn renderHeading(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) !void {
    const kind = headingKind(node.data.heading.depth);
    var block = nextBlock(ctx, node, kind, depth);
    block.anchor = try headingAnchor(ctx, node);
    const block_ctx = ctx.withBlock(block);
    var builder = InlineBuilder.init(allocator, block_ctx, out);
    try renderInlineChildren(allocator, &builder, node, headingStyle(kind), definitions, depth);
    try builder.finish();
    if (isDocument(ctx) and (kind == .heading1 or kind == .heading2)) {
        try out.append(allocator, try makeLine(allocator, block_ctx, &.{}, 0, true, false));
    }
}

fn renderCode(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    const code = node.data.code;
    var value = code.value;
    if (std.mem.endsWith(u8, value, "\n")) value = value[0 .. value.len - 1];
    if (value.len == 0) return;

    var block = nextBlock(ctx, node, .code_block, depth);
    if (block.id != 0) {
        var line_count: usize = 1;
        for (value) |byte| {
            if (byte == '\n') line_count += 1;
        }
        block.source_end_line = block.source_line + line_count - 1;
    }
    const block_ctx = ctx.withBlock(block);

    const language = resolveCodeFenceLanguage(code.lang, ctx.code_fence_fallback_language);
    const fence = code.lang orelse "";
    const specialized = if (std.ascii.eqlIgnoreCase(fence, "mermaid")) ctx.mermaid else if (std.ascii.eqlIgnoreCase(fence, "math")) ctx.math else null;
    if (ctx.mode == .document) {
        if (specialized) |renderer| {
            if (renderer.lookup(renderer.context, value)) |diagram| {
                var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, diagram, "\r\n"), '\n');
                while (rows.next()) |row| try appendPlainCodeLine(allocator, out, block_ctx, row);
                return;
            }
        }
    }
    if (ctx.request_tokenizer) |request| {
        const entry = try ctx.state.?.fence_languages.getOrPut(allocator, language);
        if (!entry.found_existing) {
            entry.key_ptr.* = try allocator.dupe(u8, language);
            request(ctx.io, language);
        }
    }
    const support_opt = TokenizationRegistry.instance.get(language);

    var state: ?IState = null;
    if (support_opt) |support| {
        state = support.getInitialState(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    var use_highlight = state != null;

    var iterator = std.mem.splitScalar(u8, value, '\n');
    while (iterator.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const expanded = try expandTabs(allocator, line);
        if (use_highlight) {
            const support = support_opt.?;
            const result = support.tokenizeEncoded(ctx.io, allocator, expanded, true, state.?) catch {
                use_highlight = false;
                try appendPlainCodeLine(allocator, out, block_ctx, expanded);
                continue;
            };
            state = result.endState;
            LineTokens.convertToEndOffset(result.tokens, expanded.len);
            try appendHighlightedCodeLine(allocator, out, block_ctx, expanded, result.tokens);
        } else {
            try appendPlainCodeLine(allocator, out, block_ctx, expanded);
        }
    }
}

fn appendPlainCodeLine(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    expanded: []const u8,
) !void {
    const text = try std.mem.concat(allocator, u8, &.{ "  ", expanded });
    const spans = try allocator.alloc(Span, 1);
    spans[0] = .{ .text = text, .style = codeBlockStyle(ctx), .is_code = true };
    try out.append(allocator, try makeLine(allocator, ctx, spans, 0, false, false));
}

fn appendHighlightedCodeLine(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    expanded: []const u8,
    tokens: []const TokenPacked,
) !void {
    var spans: std.ArrayList(Span) = .empty;
    try spans.append(allocator, .{ .text = "  ", .style = codeBlockStyle(ctx), .is_code = true });

    var start: usize = 0;
    for (tokens) |token| {
        const end = @min(@max(start, token.endOffset), expanded.len);
        if (end > start) {
            try spans.append(allocator, .{
                .text = expanded[start..end],
                .style = tokenStyle(ctx, token.metadata),
                .is_code = true,
            });
        }
        start = end;
    }
    if (start < expanded.len) {
        try spans.append(allocator, .{ .text = expanded[start..], .style = codeBlockStyle(ctx), .is_code = true });
    }

    try out.append(allocator, try makeLine(allocator, ctx, try spans.toOwnedSlice(allocator), 0, false, false));
}

fn codeBlockStyle(ctx: Context) ui.Style {
    return .{ .color = code_block_color, .background = ctx.code_background };
}

fn tokenStyle(ctx: Context, metadata: TokenMetadata) ui.Style {
    return .{
        .color = tokenColor(metadata.foreground) orelse code_block_color,
        .background = ctx.code_background,
        .bold = metadata.fontStyle.bold,
        .italic = metadata.fontStyle.italic,
        .underline = metadata.fontStyle.underline,
        .strikethrough = metadata.fontStyle.strikethrough,
    };
}

/// Resolves a token color through the active theme's color map. The fixed
/// palette is only a fallback for tools that run without a theme.
fn tokenColor(foreground: u9) ?ui.Color {
    if (TokenizationRegistry.instance.getColorMap()) |color_map| {
        if (foreground >= color_map.len) return null;
        const color = color_map[foreground];
        return .{ .r = color.r, .g = color.g, .b = color.b };
    }
    const rgb = switch (foreground) {
        5 => [3]u8{ 106, 153, 85 }, // comment
        6 => [3]u8{ 206, 145, 120 }, // string
        7 => [3]u8{ 209, 105, 105 }, // regexp/invalid
        8 => [3]u8{ 197, 134, 192 }, // keyword/storage
        9 => [3]u8{ 181, 206, 168 }, // constant
        10 => [3]u8{ 220, 220, 170 }, // function
        11 => [3]u8{ 78, 201, 176 }, // type
        12 => [3]u8{ 156, 220, 254 }, // variable
        else => return null,
    };
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

fn resolveCodeFenceLanguage(raw: ?[]const u8, fallback: []const u8) []const u8 {
    const raw_trimmed = if (raw) |value| std.mem.trim(u8, value, " \t\r\n") else "";
    const source = if (raw_trimmed.len == 0) fallback else raw_trimmed;
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0) return "plaintext";
    var end: usize = 0;
    while (end < trimmed.len and trimmed[end] != ' ' and trimmed[end] != '\t') : (end += 1) {}
    const name = trimmed[0..end];

    const aliases = .{
        .{ "zig", "zig" },
        .{ "json", "json" },
        .{ "jsonc", "jsonc" },
        .{ "javascript", "javascript" },
        .{ "js", "javascript" },
        .{ "mjs", "javascript" },
        .{ "cjs", "javascript" },
        .{ "jsx", "javascriptreact" },
        .{ "javascriptreact", "javascriptreact" },
        .{ "typescript", "typescript" },
        .{ "ts", "typescript" },
        .{ "mts", "typescript" },
        .{ "cts", "typescript" },
        .{ "tsx", "typescriptreact" },
        .{ "typescriptreact", "typescriptreact" },
        .{ "python", "python" },
        .{ "py", "python" },
        .{ "python3", "python" },
        .{ "rust", "rust" },
        .{ "rs", "rust" },
        .{ "go", "go" },
        .{ "golang", "go" },
        .{ "c", "c" },
        .{ "h", "c" },
        .{ "cpp", "cpp" },
        .{ "c++", "cpp" },
        .{ "cc", "cpp" },
        .{ "cxx", "cpp" },
        .{ "hpp", "cpp" },
        .{ "java", "java" },
        .{ "html", "html" },
        .{ "htm", "html" },
        .{ "css", "css" },
        .{ "scss", "scss" },
        .{ "markdown", "markdown" },
        .{ "md", "markdown" },
        .{ "mdown", "markdown" },
        .{ "yaml", "yaml" },
        .{ "yml", "yaml" },
        .{ "toml", "toml" },
        .{ "shellscript", "shellscript" },
        .{ "sh", "shellscript" },
        .{ "bash", "shellscript" },
        .{ "shell", "shellscript" },
        .{ "zsh", "shellscript" },
    };
    inline for (aliases) |entry| {
        if (std.ascii.eqlIgnoreCase(entry[0], name)) return entry[1];
    }
    return name;
}

fn renderQuote(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    const prefix = try std.mem.concat(allocator, u8, &.{ ctx.prefix, "│ " });
    const child_ctx = ctx.withPrefix(prefix, .{ .dim = true, .color = rule_color });
    var lines: std.ArrayList(Line) = .empty;
    try renderBlocks(allocator, &lines, definitions, node, child_ctx, true, depth + 1);
    if (lines.items.len == 0) {
        const block = nextBlock(ctx, node, .block_quote, depth);
        try out.append(allocator, try makeLine(allocator, child_ctx.withBlock(block), &.{}, 0, false, false));
    } else {
        try out.appendSlice(allocator, lines.items);
    }
}

fn renderList(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    const list = node.data.list;
    var item_index: usize = 0;
    var child = node.first_child;
    while (child) |item| : (child = item.next) {
        if (item.data != .list_item) {
            // markdown-zig can keep a block that follows the list (for example
            // a block quote) as a child of the list container. Render it as a
            // sibling block after the items instead of dropping it.
            var extra_lines: std.ArrayList(Line) = .empty;
            try renderBlock(allocator, &extra_lines, definitions, item, ctx, depth);
            if (extra_lines.items.len == 0) continue;
            if (out.items.len > 0) {
                try out.append(allocator, try makeLine(allocator, ctx, &.{}, 0, false, false));
            }
            try out.appendSlice(allocator, extra_lines.items);
            continue;
        }

        if (item_index > 0 and list.spread) {
            try out.append(allocator, try makeLine(allocator, ctx.withoutBlock(), &.{}, 0, false, false));
        }

        const item_block = nextBlock(ctx, item, .list_item, depth + 1);
        const item_ctx = ctx.withBlock(item_block);
        const item_data = item.data.list_item;
        const marker: []const u8 = if (item_data.checked) |checked|
            (if (checked) "[x] " else "[ ] ")
        else if (list.ordered)
            try std.fmt.allocPrint(allocator, "{d}. ", .{(list.start orelse 1) + item_index})
        else
            "• ";
        const marker_width = textWidth(marker);
        const marker_style = ui.Style{ .color = text_color };

        var item_lines: std.ArrayList(Line) = .empty;
        try renderBlocks(allocator, &item_lines, definitions, item, ctx, list.spread, depth + 1);
        for (item_lines.items) |*line| {
            if (line.block.id == 0) line.block = item_block;
        }

        if (item_lines.items.len == 0) {
            const spans = try allocator.alloc(Span, 1);
            spans[0] = .{ .text = marker, .style = marker_style };
            try out.append(allocator, try makeLine(allocator, item_ctx, spans, marker_width, false, false));
            item_index += 1;
            continue;
        }

        const marker_spaces = try spaces(allocator, marker_width);
        const first_is_list = item.first_child != null and item.first_child.?.data == .list;
        if (first_is_list) {
            // A list item may start directly with a nested list. Put the outer
            // marker on its own line so the nested marker is not doubled.
            const marker_spans = try allocator.alloc(Span, 1);
            marker_spans[0] = .{ .text = marker, .style = marker_style };
            try out.append(allocator, try makeLine(allocator, item_ctx, marker_spans, marker_width, false, false));
            for (item_lines.items) |*line| {
                try prependSpan(allocator, line, marker_spaces, .{});
                try prependContinuation(allocator, line, marker_spaces, .{});
                line.indent += marker_width;
            }
        } else {
            for (item_lines.items, 0..) |*line, line_index| {
                if (line_index == 0) {
                    try prependSpan(allocator, line, marker, marker_style);
                } else {
                    try prependSpan(allocator, line, marker_spaces, .{});
                }
                try prependContinuation(allocator, line, marker_spaces, .{});
                line.indent += marker_width;
            }
        }

        try out.appendSlice(allocator, item_lines.items);
        item_index += 1;
    }
}

fn renderFootnoteDefinition(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    const definition = node.data.footnote_definition;
    const prefix = try std.fmt.allocPrint(allocator, "{s}[^{s}]: ", .{ ctx.prefix, definition.label });
    const child_ctx = ctx.withPrefix(prefix, .{ .dim = true, .color = text_color });
    const block = nextBlock(ctx, node, .footnote, depth);
    var lines: std.ArrayList(Line) = .empty;
    try renderBlocks(allocator, &lines, definitions, node, child_ctx, false, depth + 1);
    if (lines.items.len == 0) {
        try out.append(allocator, try makeLine(allocator, child_ctx.withBlock(block), &.{}, 0, false, false));
    } else {
        for (lines.items) |*line| {
            if (line.block.id == 0) line.block = block;
        }
        try out.appendSlice(allocator, lines.items);
    }
}

/// One parsed table: the logical rows with their inline spans, the block
/// metadata of every row, and the source prefix. The parse-time layout in
/// `Content.lines` uses the hover width policy; the preview re-runs
/// `resolveTableWidths` with its content width and rebuilds the lines.
pub const Table = struct {
    alignments: []const Align,
    /// `rows[row][column]` holds the cell's inline spans.
    rows: []const []const []const Span,
    row_blocks: []const BlockInfo,
    table_block: BlockInfo,
    header_block: BlockInfo,
    prefix: []const u8 = "",
    prefix_style: ui.Style = .{},
    /// Range in `Content.lines` occupied by the parse-time layout.
    start_line: usize = 0,
    line_count: usize = 0,
};

fn renderTable(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    ctx: Context,
    depth: usize,
) RenderError!void {
    const alignments = node.data.table.align_;

    var rows = std.array_list.Managed([]const []const Span).init(allocator);
    var row_nodes = std.array_list.Managed(*const Node).init(allocator);
    var row_node = node.first_child;
    while (row_node) |row| : (row_node = row.next) {
        if (row.data != .table_row) continue;
        try row_nodes.append(row);
        var cells = std.array_list.Managed([]const Span).init(allocator);
        var cell_node = row.first_child;
        while (cell_node) |cell| : (cell_node = cell.next) {
            if (cell.data != .table_cell) continue;
            var scratch: std.ArrayList(Line) = .empty;
            var builder = InlineBuilder.init(allocator, ctx, &scratch);
            builder.replace_newline = true;
            try renderInlineChildren(allocator, &builder, cell, .{ .color = text_color }, definitions, depth);
            try cells.append(try builder.takeSpans());
        }
        try rows.append(try cells.toOwnedSlice());
    }

    if (rows.items.len == 0) return;
    if (rows.items[0].len == 0) return;

    const table_block = nextBlock(ctx, node, .table, depth);
    const header_block = nextBlock(ctx, row_nodes.items[0], .table_row, depth + 1);
    const row_blocks = try allocator.alloc(BlockInfo, rows.items.len);
    for (row_blocks, 0..) |*block, row_index| {
        // The header row keeps `header_block`; allocate a distinct id only for
        // the body rows. `tableLineCount` matches the rendered header line
        // against this table's blocks, so it must see the same value here.
        block.* = if (row_index == 0)
            header_block
        else if (row_index < row_nodes.items.len)
            nextBlock(ctx, row_nodes.items[row_index], .table_row, depth + 1)
        else
            table_block;
    }
    const table = Table{
        .alignments = alignments,
        .rows = try rows.toOwnedSlice(),
        .row_blocks = row_blocks,
        .table_block = table_block,
        .header_block = header_block,
        .prefix = ctx.prefix,
        .prefix_style = ctx.prefix_style,
    };

    // Parse-time layout keeps the hover policy: the hover does not know its
    // width, so columns are capped and a still-wider table is clipped by the
    // participant. The preview rebuilds these lines at its content width.
    const widths = try resolveTableWidths(allocator, table, 0);
    try appendTableLines(allocator, out, table, widths);
    if (ctx.state) |state| try state.tables.append(allocator, table);
}

/// Renders a table's border, header and body lines. Shared by the parse-time
/// layout and the preview's width-aware rebuild.
pub fn appendTableLines(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    table: Table,
    widths: []const usize,
) RenderError!void {
    var base = Context{ .io = undefined, .prefix = table.prefix, .prefix_style = table.prefix_style };
    const table_ctx = base.withBlock(table.table_block);
    try out.append(allocator, try makeLine(allocator, table_ctx, try borderSpans(allocator, "┌", "┬", "┐", widths), 0, false, true));
    try appendPhysicalTableRow(allocator, out, base.withBlock(table.header_block), table.rows[0], widths, table.alignments, true);
    try out.append(allocator, try makeLine(allocator, table_ctx, try borderSpans(allocator, "├", "┼", "┤", widths), 0, false, true));
    for (table.rows[1..], 1..) |row, row_index| {
        const block = if (row_index < table.row_blocks.len) table.row_blocks[row_index] else table.table_block;
        try appendPhysicalTableRow(allocator, out, base.withBlock(block), row, widths, table.alignments, false);
    }
    try out.append(allocator, try makeLine(allocator, table_ctx, try borderSpans(allocator, "└", "┴", "┘", widths), 0, false, true));
}

/// Column widths for the available line width. A zero width selects the
/// hover policy (24-cell columns, 96-cell table cap) because the hover does
/// not know the participant's width. Otherwise each column starts at its
/// max-content width; a table wider than the target shrinks its widest
/// columns toward their min-content width, and a narrower table spreads the
/// surplus proportionally over the max-content widths so it fills the line.
pub fn resolveTableWidths(allocator: Allocator, table: Table, available_width: usize) RenderError![]usize {
    const column_count = if (table.rows.len == 0) 0 else table.rows[0].len;
    if (column_count == 0) return allocator.alloc(usize, 0);

    var max_widths = try allocator.alloc(usize, column_count);
    var min_widths = try allocator.alloc(usize, column_count);
    @memset(max_widths, 1);
    @memset(min_widths, 1);
    for (table.rows) |row| {
        for (0..column_count) |column| {
            const spans: []const Span = if (column < row.len) row[column] else &.{};
            max_widths[column] = @max(max_widths[column], spansWidth(spans));
            min_widths[column] = @max(min_widths[column], try minContentWidth(allocator, spans));
        }
    }
    for (min_widths, 0..) |*minimum, column| minimum.* = @min(@max(minimum.*, 1), max_widths[column]);

    const widths = try allocator.alloc(usize, column_count);
    if (available_width == 0) {
        for (widths, 0..) |*width, column| width.* = @min(max_widths[column], max_table_column_width);
        shrinkTable(widths);
        return widths;
    }

    const overhead = 3 * column_count + 1;
    const target_total = available_width -| textWidth(table.prefix);
    const target_content = target_total -| overhead;
    if (target_content == 0) {
        @memcpy(widths, min_widths);
        return widths;
    }

    @memcpy(widths, max_widths);
    var total: usize = 0;
    for (widths) |width| total += width;

    if (total > target_content) {
        // Shrink the widest column first, but never below its min-content.
        var excess = total - target_content;
        while (excess > 0) {
            var pick: ?usize = null;
            var widest: usize = 0;
            for (widths, 0..) |width, column| {
                if (width > min_widths[column] and width > widest) {
                    widest = width;
                    pick = column;
                }
            }
            const column = pick orelse break;
            widths[column] -= 1;
            excess -= 1;
        }
        return widths;
    }

    const extra = target_content - total;
    if (extra == 0) return widths;
    var sum_max: usize = 0;
    for (max_widths) |width| sum_max += width;
    if (sum_max == 0) sum_max = 1;

    // Integer proportional shares; one more cell to the columns with the
    // largest fractional remainder so the table fills the target exactly.
    var assigned: usize = 0;
    for (widths, 0..) |*width, column| {
        const share = extra * max_widths[column] / sum_max;
        width.* += share;
        assigned += share;
    }
    var remaining = extra - assigned;
    var awarded = try allocator.alloc(bool, column_count);
    @memset(awarded, false);
    while (remaining > 0) {
        var pick: ?usize = null;
        var best_remainder: usize = 0;
        var best_max: usize = 0;
        for (0..column_count) |column| {
            if (awarded[column]) continue;
            const remainder = (extra * max_widths[column]) % sum_max;
            if (pick == null or remainder > best_remainder or
                (remainder == best_remainder and max_widths[column] > best_max))
            {
                pick = column;
                best_remainder = remainder;
                best_max = max_widths[column];
            }
        }
        const column = pick orelse break;
        widths[column] += 1;
        awarded[column] = true;
        remaining -= 1;
    }
    return widths;
}

/// Widest unbreakable segment of a cell: the UAX #14 breaks that apply inside
/// it. Spaces hang, so a segment's trailing spaces are not part of its width.
fn minContentWidth(allocator: Allocator, spans: []const Span) RenderError!usize {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (spans) |span| try joined.appendSlice(allocator, span.text);
    if (joined.items.len == 0) return 1;

    const tables = ui.linebreak.LineBreakTables.value();
    var breaks: std.ArrayList(ui.linebreak.Break) = .empty;
    defer breaks.deinit(allocator);
    try ui.linebreak.collect(allocator, &tables, joined.items, &breaks);

    var widest: usize = 1;
    var start: usize = 0;
    for (breaks.items) |item| {
        if (item.position <= start) continue;
        widest = @max(widest, textWidth(trimTrailingSpaces(joined.items[start..item.position])));
        start = item.position;
    }
    if (start < joined.items.len) {
        widest = @max(widest, textWidth(trimTrailingSpaces(joined.items[start..])));
    }
    return widest;
}

/// A browser table cell wraps at its column width; a word that cannot fit
/// still overflows and is clipped by `rowSpans` with the shared marker. Emit
/// one physical row per wrapped line, top-aligned, every line keeping the
/// logical row's block metadata.
fn appendPhysicalTableRow(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    row: []const []const Span,
    widths: []const usize,
    alignments: []const Align,
    header: bool,
) !void {
    var wrapped = try allocator.alloc([]const []const Span, widths.len);
    var max_lines: usize = 1;
    for (widths, 0..) |width, column| {
        const spans: []const Span = if (column < row.len) row[column] else &.{};
        wrapped[column] = try wrapCell(allocator, spans, width);
        max_lines = @max(max_lines, wrapped[column].len);
    }
    const line_cells = try allocator.alloc([]const Span, widths.len);
    for (0..max_lines) |line_index| {
        for (wrapped, 0..) |cell_lines, column| {
            line_cells[column] = if (line_index < cell_lines.len) cell_lines[line_index] else &.{};
        }
        try out.append(allocator, try makeLine(allocator, ctx, try rowSpans(allocator, line_cells, widths, alignments, header), 0, false, true));
    }
}

/// Wraps a table cell at the column width using the UAX #14 break
/// opportunities, like a browser table cell: words stay whole, a hyphenated
/// word may break after the hyphen, and a word with no opportunity overflows
/// its line so `rowSpans` clips it with the shared marker. Trailing spaces hang
/// and are not painted.
fn wrapCell(allocator: Allocator, spans: []const Span, width: usize) ![]const []const Span {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (spans) |span| try joined.appendSlice(allocator, span.text);
    if (joined.items.len == 0 or width == 0) return try oneEmptyCellRow(allocator);

    const tables = ui.linebreak.LineBreakTables.value();
    var breaks: std.ArrayList(ui.linebreak.Break) = .empty;
    defer breaks.deinit(allocator);
    try ui.linebreak.collect(allocator, &tables, joined.items, &breaks);

    const Range = struct { start: usize, end: usize };
    var ranges: std.ArrayList(Range) = .empty;

    var start: usize = 0;
    var break_index: usize = 0;
    while (start < joined.items.len) {
        var chosen: ?usize = null;
        var overflow: ?usize = null;
        var index = break_index;
        while (index < breaks.items.len) : (index += 1) {
            const position = breaks.items[index].position;
            if (position <= start) continue;
            const trimmed = trimTrailingSpaces(joined.items[start..position]);
            if (trimmed.len == 0) {
                chosen = position;
                continue;
            }
            if (textWidth(trimmed) <= width) {
                chosen = position;
            } else {
                overflow = position;
                break;
            }
        }
        const end = chosen orelse overflow orelse joined.items.len;
        if (end <= start) break;
        const visible = trimTrailingSpaces(joined.items[start..end]);
        if (visible.len > 0) try ranges.append(allocator, .{ .start = start, .end = end });
        start = end;
        while (break_index < breaks.items.len and breaks.items[break_index].position <= start) : (break_index += 1) {}
    }
    if (ranges.items.len == 0) return try oneEmptyCellRow(allocator);

    const rows = try allocator.alloc([]const Span, ranges.items.len);
    for (ranges.items, 0..) |range, row_index| {
        rows[row_index] = try sliceCellSpans(allocator, spans, range.start, range.end);
    }
    return rows;
}

fn oneEmptyCellRow(allocator: Allocator) ![]const []const Span {
    const rows = try allocator.alloc([]const Span, 1);
    rows[0] = &.{};
    return rows;
}

fn sliceCellSpans(allocator: Allocator, spans: []const Span, line_start: usize, line_end: usize) ![]const Span {
    var out: std.ArrayList(Span) = .empty;
    var offset: usize = 0;
    for (spans) |span| {
        const span_start = offset;
        const span_end = span_start + span.text.len;
        offset = span_end;
        if (span_end <= line_start or span_start >= line_end) continue;
        const local_start = if (line_start > span_start) line_start - span_start else 0;
        const local_end = if (line_end < span_end) line_end - span_start else span.text.len;
        const text = span.text[local_start..local_end];
        const value = if (span_end >= line_end) trimTrailingSpaces(text) else text;
        if (value.len == 0) continue;
        try out.append(allocator, .{ .text = value, .style = span.style, .link = span.link });
    }
    return try out.toOwnedSlice(allocator);
}

fn trimTrailingSpaces(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    return text[0..end];
}

fn spansWidth(spans: []const Span) usize {
    var width: usize = 0;
    for (spans) |span| width += textWidth(span.text);
    return width;
}

fn tableWidth(widths: []const usize) usize {
    var total: usize = 1; // left border
    for (widths) |width| total += width + 2; // one space on each side
    total += widths.len - 1; // column separators
    total += 1; // right border
    return total;
}

fn shrinkTable(widths: []usize) void {
    while (tableWidth(widths) > max_table_width) {
        var widest: ?usize = null;
        var widest_width: usize = 1;
        for (widths, 0..) |width, index| {
            if (width > widest_width) {
                widest_width = width;
                widest = index;
            }
        }
        const index = widest orelse break;
        widths[index] -= 1;
    }
}

fn borderSpans(
    allocator: Allocator,
    left: []const u8,
    middle: []const u8,
    right: []const u8,
    widths: []const usize,
) ![]Span {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(allocator, left);
    for (widths, 0..) |width, index| {
        var count: usize = 0;
        while (count < width + 2) : (count += 1) try text.appendSlice(allocator, "─");
        if (index + 1 < widths.len) try text.appendSlice(allocator, middle);
    }
    try text.appendSlice(allocator, right);

    const spans = try allocator.alloc(Span, 1);
    spans[0] = .{ .text = try text.toOwnedSlice(allocator), .style = .{ .color = rule_color } };
    return spans;
}

fn rowSpans(
    allocator: Allocator,
    cells: []const []const Span,
    widths: []const usize,
    alignments: []const Align,
    header: bool,
) ![]Span {
    const border_style = ui.Style{ .color = rule_color };
    var spans: std.ArrayList(Span) = .empty;
    try spans.append(allocator, .{ .text = "│", .style = border_style });

    for (widths, 0..) |width, column| {
        const cell_spans: []const Span = if (column < cells.len) cells[column] else &.{};
        // Like the shared text ellipsis: an overlong cell drops its last
        // content cell for the marker, and the marker takes the cell's paint
        // (header bold, no dim or link), not the truncated span's.
        const truncated = spansWidth(cell_spans) > width;
        const content_width = if (truncated) width -| 1 else width;
        const clipped = try truncateSpans(allocator, cell_spans, content_width);
        const clipped_width = spansWidth(clipped) + @intFromBool(truncated);
        const padding = width -| clipped_width;
        const alignment: Align = if (column < alignments.len) alignments[column] else .none;
        const left_padding = switch (alignment) {
            .right => padding,
            .center => padding / 2,
            else => 0,
        };
        const right_padding = padding - left_padding;

        try spans.append(allocator, .{ .text = " ", .style = border_style });
        if (left_padding > 0) {
            try spans.append(allocator, .{ .text = try spaces(allocator, left_padding), .style = .{ .color = text_color } });
        }
        for (clipped) |span| {
            var style = span.style;
            if (header) style.bold = true;
            try spans.append(allocator, .{ .text = span.text, .style = style, .link = span.link });
        }
        if (truncated) {
            try spans.append(allocator, .{
                .text = "…",
                .style = .{ .color = text_color, .bold = if (header) true else null },
            });
        }
        if (right_padding > 0) {
            try spans.append(allocator, .{ .text = try spaces(allocator, right_padding), .style = .{ .color = text_color } });
        }
        try spans.append(allocator, .{ .text = " ", .style = border_style });
        try spans.append(allocator, .{ .text = "│", .style = border_style });
    }

    return try spans.toOwnedSlice(allocator);
}

/// Fits cell spans into `limit` cells without splitting a wide grapheme. The
/// caller appends the ellipsis marker in the reserved cell.
fn truncateSpans(allocator: Allocator, spans: []const Span, limit: usize) ![]Span {
    var result: std.ArrayList(Span) = .empty;
    var used: usize = 0;
    for (spans) |span| {
        if (used >= limit) break;
        const remaining = limit - used;
        const take = splitAtWidth(span.text, remaining);
        if (take == 0) break;
        if (take < span.text.len) {
            try result.append(allocator, .{ .text = span.text[0..take], .style = span.style, .link = span.link });
            break;
        }
        try result.append(allocator, span);
        used += textWidth(span.text);
    }
    return try result.toOwnedSlice(allocator);
}

const InlineBuilder = struct {
    allocator: Allocator,
    ctx: Context,
    out: *std.ArrayList(Line),
    replace_newline: bool = false,
    link: ?[]const u8 = null,
    spans: std.ArrayList(Span),

    fn init(allocator: Allocator, ctx: Context, out: *std.ArrayList(Line)) InlineBuilder {
        return .{
            .allocator = allocator,
            .ctx = ctx,
            .out = out,
            .spans = .empty,
        };
    }

    fn appendText(self: *InlineBuilder, text: []const u8, style: ui.Style) !void {
        var index: usize = 0;
        while (index < text.len) {
            if (std.mem.indexOfScalarPos(u8, text, index, '\n')) |line_end| {
                if (line_end > index) try self.appendChunk(text[index..line_end], style);
                try self.softBreak(style);
                index = line_end + 1;
                continue;
            }
            try self.appendChunk(text[index..], style);
            return;
        }
    }

    fn appendChunk(self: *InlineBuilder, text: []const u8, style: ui.Style) !void {
        const expanded = try expandTabs(self.allocator, text);
        if (expanded.len == 0) return;
        try self.spans.append(self.allocator, .{ .text = expanded, .style = style, .link = self.link });
    }

    /// Raw HTML is not rendered, but an `<img>` tag keeps its image so a
    /// document preview shows the same picture the browser preview would.
    fn appendHtmlImages(self: *InlineBuilder, html: []const u8) !void {
        var cursor: usize = 0;
        while (findHtmlImg(html, cursor)) |tag| {
            cursor = tag.end;
            const src = htmlAttr(tag.tag, "src") orelse continue;
            const alt = htmlAttr(tag.tag, "alt") orelse "";
            const title = htmlAttr(tag.tag, "title");
            if (isDocument(self.ctx)) {
                try self.appendImage(src, alt, title);
            } else if (alt.len > 0) {
                try self.appendText(alt, .{ .dim = true, .color = text_color });
            }
        }
    }

    fn appendImage(self: *InlineBuilder, url: []const u8, alt: []const u8, title: ?[]const u8) !void {
        const expanded_alt = try expandTabs(self.allocator, alt);
        try self.spans.append(self.allocator, .{
            .text = expanded_alt,
            .style = .{ .dim = true, .color = text_color },
            .link = self.link,
            .image = .{ .url = url, .alt = expanded_alt, .title = title },
        });
    }

    fn softBreak(self: *InlineBuilder, style: ui.Style) !void {
        if (self.replace_newline or (self.ctx.mode == .document and !self.ctx.preview_breaks)) {
            try self.spans.append(self.allocator, .{ .text = " ", .style = style, .link = self.link });
            return;
        }
        try self.flush();
    }

    fn hardBreak(self: *InlineBuilder) !void {
        if (self.replace_newline) {
            try self.spans.append(self.allocator, .{ .text = " ", .style = .{ .color = text_color } });
            return;
        }
        try self.flush();
    }

    fn flush(self: *InlineBuilder) !void {
        try self.out.append(self.allocator, try makeLine(self.allocator, self.ctx, self.spans.items, 0, false, false));
        self.spans.clearRetainingCapacity();
    }

    fn finish(self: *InlineBuilder) !void {
        if (self.spans.items.len == 0 and self.out.items.len > 0) return;
        try self.flush();
    }

    fn takeSpans(self: *InlineBuilder) ![]Span {
        return try self.spans.toOwnedSlice(self.allocator);
    }
};

/// Tracks raw HTML centered wrappers. The wrapper itself is not rendered,
/// but the preview honors its alignment for the image blocks inside it.
fn updateHtmlCenter(ctx: Context, html: []const u8) void {
    const state = ctx.state orelse return;
    var rest = html;
    while (rest.len > 0) {
        const lt = std.mem.indexOfScalar(u8, rest, '<') orelse return;
        rest = rest[lt..];
        if (std.ascii.startsWithIgnoreCase(rest, "</div")) {
            if (state.html_center > 0) state.html_center -= 1;
            rest = rest[5..];
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(rest, "<div")) {
            const close = std.mem.indexOfScalar(u8, rest, '>') orelse return;
            const tag = rest[0 .. close + 1];
            if (tagHasCenter(tag)) state.html_center += 1;
            rest = rest[close + 1 ..];
            continue;
        }
        rest = rest[1..];
    }
}

fn tagHasCenter(tag: []const u8) bool {
    if (htmlAttr(tag, "align")) |value| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "center")) return true;
    }
    if (htmlAttr(tag, "style")) |style| {
        var lower: [256]u8 = undefined;
        const length = @min(style.len, lower.len);
        for (style[0..length], 0..) |byte, i| lower[i] = std.ascii.toLower(byte);
        if (std.mem.indexOf(u8, lower[0..length], "text-align:center") != null) return true;
        if (std.mem.indexOf(u8, lower[0..length], "text-align: center") != null) return true;
    }
    return false;
}

const HtmlImgTag = struct { tag: []const u8, end: usize };

/// Finds the next `<img ...>` tag at or after `start`, if any. Other raw HTML
/// stays dropped.
fn findHtmlImg(html: []const u8, start: usize) ?HtmlImgTag {
    var i = start;
    while (i + 4 <= html.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(html[i .. i + 4], "<img")) continue;
        const after = i + 4;
        if (after < html.len and !(html[after] == '>' or html[after] == '/' or std.ascii.isWhitespace(html[after]))) continue;
        const close = std.mem.indexOfScalarPos(u8, html, after, '>') orelse return null;
        return .{ .tag = html[i .. close + 1], .end = close + 1 };
    }
    return null;
}

fn htmlAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 4; // skip `<img`
    while (i < tag.len) {
        while (i < tag.len and (std.ascii.isWhitespace(tag[i]) or tag[i] == '/')) i += 1;
        if (i >= tag.len or tag[i] == '>') return null;
        const name_start = i;
        while (i < tag.len and (std.ascii.isAlphanumeric(tag[i]) or tag[i] == '-' or tag[i] == ':' or tag[i] == '_')) i += 1;
        const attr_name = tag[name_start..i];
        while (i < tag.len and std.ascii.isWhitespace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] != '=') {
            if (std.ascii.eqlIgnoreCase(attr_name, name)) return "";
            continue;
        }
        i += 1;
        while (i < tag.len and std.ascii.isWhitespace(tag[i])) i += 1;
        if (i >= tag.len) return null;
        if (tag[i] == '"' or tag[i] == '\'') {
            const quote = tag[i];
            i += 1;
            const value_start = i;
            while (i < tag.len and tag[i] != quote) i += 1;
            const value = tag[value_start..i];
            if (i < tag.len) i += 1;
            if (std.ascii.eqlIgnoreCase(attr_name, name)) return value;
        } else {
            const value_start = i;
            while (i < tag.len and !std.ascii.isWhitespace(tag[i]) and tag[i] != '>') i += 1;
            if (std.ascii.eqlIgnoreCase(attr_name, name)) return tag[value_start..i];
        }
    }
    return null;
}

fn renderInlineChildren(
    allocator: Allocator,
    builder: *InlineBuilder,
    node: *const Node,
    style: ui.Style,
    definitions: *const std.StringHashMap(Definition),
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    var child = node.first_child;
    while (child) |current| : (child = current.next) {
        try renderInline(allocator, builder, current, style, definitions, depth + 1);
    }
}

fn renderInline(
    allocator: Allocator,
    builder: *InlineBuilder,
    node: *const Node,
    style: ui.Style,
    definitions: *const std.StringHashMap(Definition),
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    switch (node.data) {
        .text => |text| try builder.appendText(text, style),
        .emphasis => {
            var nested = style;
            nested.italic = true;
            try renderInlineChildren(allocator, builder, node, nested, definitions, depth);
        },
        .strong => {
            var nested = style;
            nested.bold = true;
            try renderInlineChildren(allocator, builder, node, nested, definitions, depth);
        },
        .delete => {
            var nested = style;
            nested.strikethrough = true;
            try renderInlineChildren(allocator, builder, node, nested, definitions, depth);
        },
        .inline_code => |code| try builder.appendText(code, withColor(style, code_color)),
        .link => |link| {
            var link_style = style;
            if (!builder.ctx.hover_link_labels_only or isOpenableHoverLink(link.url)) {
                link_style.color = link_color;
                link_style.underline = true;
            }
            const previous = builder.link;
            builder.link = link.url;
            try renderInlineChildren(allocator, builder, node, link_style, definitions, depth);
            builder.link = previous;
            if (showLinkUrl(builder.ctx)) try appendLinkUrl(allocator, builder, node, link.url);
        },
        .link_reference => |reference| {
            if (definitions.get(reference.identifier)) |definition| {
                var link_style = style;
                if (!builder.ctx.hover_link_labels_only or isOpenableHoverLink(definition.url)) {
                    link_style.color = link_color;
                    link_style.underline = true;
                }
                const previous = builder.link;
                builder.link = definition.url;
                try renderInlineChildren(allocator, builder, node, link_style, definitions, depth);
                builder.link = previous;
                if (showLinkUrl(builder.ctx)) try appendLinkUrl(allocator, builder, node, definition.url);
            } else {
                try renderInlineChildren(allocator, builder, node, style, definitions, depth);
            }
        },
        .image => |image| {
            if (isDocument(builder.ctx)) {
                try builder.appendImage(image.url, image.alt, image.title);
            } else if (image.alt.len > 0) {
                try builder.appendText(image.alt, .{ .dim = true, .color = text_color });
            }
        },
        .image_reference => |image| {
            if (isDocument(builder.ctx)) {
                if (definitions.get(image.identifier)) |definition| {
                    try builder.appendImage(definition.url, image.alt, definition.title);
                } else if (image.alt.len > 0) {
                    try builder.appendText(image.alt, .{ .dim = true, .color = text_color });
                }
            } else if (image.alt.len > 0) {
                try builder.appendText(image.alt, .{ .dim = true, .color = text_color });
            }
        },
        .break_ => try builder.hardBreak(),
        .footnote_reference => |reference| {
            const text = try std.fmt.allocPrint(allocator, "[^{s}]", .{reference.label});
            try builder.appendText(text, .{ .dim = true, .color = text_color });
        },
        .inline_math => |math| {
            const text = if (builder.ctx.math) |renderer| renderer.lookup(renderer.context, math) orelse math else math;
            try builder.appendText(text, withColor(style, code_color));
        },
        .html => |html| try builder.appendHtmlImages(html),
        .mdx_text_expression, .mdx_jsx_text_element => {},
        else => try renderInlineChildren(allocator, builder, node, style, definitions, depth),
    }
}

fn withColor(style: ui.Style, color: ui.Color) ui.Style {
    var result = style;
    result.color = color;
    return result;
}

/// The terminal shared opener can activate file and web links. Command links
/// must not bypass the markdown trust contract.
pub fn isOpenableHoverLink(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "file") or
        std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

fn showLinkUrl(ctx: Context) bool {
    return !isDocument(ctx) and !ctx.hover_link_labels_only;
}

fn appendLinkUrl(
    allocator: Allocator,
    builder: *InlineBuilder,
    node: *const Node,
    url: []const u8,
) !void {
    var label: std.ArrayList(u8) = .empty;
    try flattenText(allocator, &label, node);
    if (std.mem.eql(u8, url, label.items)) return;
    const suffix = try std.fmt.allocPrint(allocator, " ({s})", .{url});
    try builder.appendText(suffix, .{ .dim = true, .color = link_color });
}

fn flattenText(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), node: *const Node) RenderError!void {
    switch (node.data) {
        .text => |text| try out.appendSlice(list_allocator, text),
        .inline_code, .inline_math => |code| try out.appendSlice(list_allocator, code),
        .image => |image| try out.appendSlice(list_allocator, image.alt),
        .break_ => try out.append(list_allocator, ' '),
        else => {},
    }
    var child = node.first_child;
    while (child) |current| : (child = current.next) {
        try flattenText(list_allocator, out, current);
    }
}

pub fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        width += CursorColumns.nextVisibleColumn(decoded.cp, 0, 1);
        offset += decoded.len;
    }
    return width;
}

/// Byte offset of the largest prefix of `text` that fits in `width` cells.
pub fn splitAtWidth(text: []const u8, width: usize) usize {
    var offset: usize = 0;
    var cells: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        const next = CursorColumns.nextVisibleColumn(decoded.cp, cells, 1);
        if (next > width) break;
        cells = next;
        offset += decoded.len;
    }
    return offset;
}

const Token = struct {
    text: []const u8,
    style: ui.Style,
    width: usize,
    is_space: bool = false,
    is_code: bool = false,
    link: ?[]const u8 = null,
};

pub fn wrapLine(allocator: Allocator, line: Line, width: usize) ![]const []const Span {
    return wrapLineWithJoins(allocator, line, width, null);
}

/// Exposes the discarded soft-wrap separators to native text selection
/// without changing the renderer's row geometry.
pub fn wrapLineWithJoins(allocator: Allocator, line: Line, width: usize, joins: ?*std.ArrayList(ui.text_selection.Join)) ![]const []const Span {
    var join: ui.text_selection.Join = .newline;
    const limit = @max(width, 1);
    var rows = std.array_list.Managed([]const Span).init(allocator);
    var row: std.ArrayList(Span) = .empty;
    var row_width: usize = 0;

    var tokens = std.array_list.Managed(Token).init(allocator);
    for (line.spans) |span| try tokenize(&tokens, span);
    if (tokens.items.len == 0) {
        try rows.append(try row.toOwnedSlice(allocator));
        if (joins) |list| try list.append(allocator, join);
        return try rows.toOwnedSlice();
    }

    var index: usize = 0;
    while (index < tokens.items.len) : (index += 1) {
        const token = tokens.items[index];
        const active_limit = if (rows.items.len == 0)
            limit
        else
            limit -| @min(line.indent, limit - 1);

        if (token.is_space) {
            if (row_width == 0) {
                // Keep indentation at the start of a row (code blocks rely on
                // it), but do not start a wrapped prose row with a space.
                if (token.is_code) {
                    try row.append(allocator, .{ .text = token.text, .style = token.style, .link = token.link });
                    row_width += token.width;
                } else if (rows.items.len > 0) {
                    join = .space;
                }
                continue;
            }
            const next_width = if (index + 1 < tokens.items.len) tokens.items[index + 1].width else 0;
            if (row_width + token.width + next_width > active_limit) {
                try rows.append(try row.toOwnedSlice(allocator));
                if (joins) |list| try list.append(allocator, join);
                join = .space;
                row = .empty;
                row_width = 0;
                continue;
            }
            try row.append(allocator, .{ .text = token.text, .style = token.style, .link = token.link });
            row_width += token.width;
            continue;
        }

        if (token.width <= active_limit -| row_width) {
            try row.append(allocator, .{ .text = token.text, .style = token.style, .link = token.link });
            row_width += token.width;
            continue;
        }

        if (row_width > 0) {
            try rows.append(try row.toOwnedSlice(allocator));
            if (joins) |list| try list.append(allocator, join);
            join = .contiguous;
            row = .empty;
            row_width = 0;
        }

        // A single word wider than a row is split at cell boundaries; the
        // style is preserved for every piece.
        const split_limit = if (rows.items.len == 0)
            limit
        else
            limit -| @min(line.indent, limit - 1);
        var remaining = token.text;
        while (remaining.len > 0) {
            const split = splitAtWidth(remaining, split_limit);
            if (split == 0) break;
            try row.append(allocator, .{ .text = remaining[0..split], .style = token.style, .link = token.link });
            remaining = remaining[split..];
            try rows.append(try row.toOwnedSlice(allocator));
            if (joins) |list| try list.append(allocator, join);
            join = .contiguous;
            row = .empty;
            row_width = 0;
        }
    }

    if (row.items.len > 0) {
        try rows.append(try row.toOwnedSlice(allocator));
        if (joins) |list| try list.append(allocator, join);
    }
    if (rows.items.len == 0) {
        try rows.append(&.{});
        if (joins) |list| try list.append(allocator, join);
    }
    return try rows.toOwnedSlice();
}

fn tokenize(tokens: *std.array_list.Managed(Token), span: Span) !void {
    var index: usize = 0;
    const text = span.text;
    while (index < text.len) {
        const space = text[index] == ' ' or text[index] == '\t';
        const start = index;
        while (index < text.len and ((text[index] == ' ' or text[index] == '\t') == space)) {
            const decoded = ui.dom.decodeAt(text, index);
            if (decoded.len == 0) break;
            index += decoded.len;
        }
        try tokens.append(.{
            .text = text[start..index],
            .style = span.style,
            .width = textWidth(text[start..index]),
            .is_space = space,
            .is_code = span.is_code,
            .link = span.link,
        });
    }
}

fn findLine(content: *const Content, needle: []const u8) ?Line {
    for (content.lines) |line| {
        for (line.spans) |span| {
            if (std.mem.indexOf(u8, span.text, needle) != null) return line;
        }
    }
    return null;
}

fn lineContains(allocator: Allocator, line: Line, needle: []const u8) bool {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (line.spans) |span| text.appendSlice(allocator, span.text) catch return false;
    return std.mem.indexOf(u8, text.items, needle) != null;
}

fn findTextLine(allocator: Allocator, content: *const Content, needle: []const u8) ?Line {
    for (content.lines) |line| {
        if (lineContains(allocator, line, needle)) return line;
    }
    return null;
}

test "markdown: headings, nested lists and code blocks" {
    const testing = std.testing;
    var content = try parseWithOptions(testing.allocator, std.testing.io,
        \\# Title
        \\- one
        \\  - nested
        \\- [x] done
        \\- [ ] todo
        \\```zig
        \\const x = 1;
        \\```
    , .{ .code_background = test_code_background });
    defer content.deinit();

    const heading = findLine(&content, "Title").?;
    try testing.expect(heading.spans[0].style.bold == true);
    try testing.expect(heading.spans[0].style.underline == true);

    try testing.expect(findTextLine(testing.allocator, &content, "• nested") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "• one") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "[x] done") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "[ ] todo") != null);

    const code = findTextLine(testing.allocator, &content, "const x = 1;").?;
    try testing.expectEqual(test_code_background, code.spans[0].style.background.?);
}

test "markdown: GFM table wraps cells like a browser" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\| name-with-a-very-long-header | value |
        \\|:-----|------:|
        \\| alpha | 1 |
        \\| beta | this-value-is-too-long-for-the-column-cap |
    );
    defer content.deinit();

    try testing.expect(findLine(&content, "┌") != null);
    try testing.expect(findLine(&content, "┬") != null);
    try testing.expect(findLine(&content, "├") != null);
    try testing.expect(findLine(&content, "└") != null);

    // The header wraps after the hyphen instead of splitting "header" and
    // stays on one physical row per wrapped line (no wrapping by the widget).
    const header_first = findLine(&content, "name-with-a-very-long-").?;
    try testing.expect(header_first.no_wrap);
    var saw_bold = false;
    for (header_first.spans) |span| {
        if (std.mem.indexOf(u8, span.text, "name-with-a-very-long-") != null) saw_bold = span.style.bold orelse false;
    }
    try testing.expect(saw_bold);
    const header_second = findLine(&content, "header").?;
    try testing.expect(header_second.no_wrap);
    var second_bold = false;
    for (header_second.spans) |span| {
        if (std.mem.eql(u8, span.text, "header")) second_bold = span.style.bold orelse false;
    }
    try testing.expect(second_bold);

    // The long value wraps at its hyphens; nothing in the table is clipped.
    try testing.expect(findLine(&content, "this-value-is-too-long-") != null);
    try testing.expect(findLine(&content, "for-the-column-cap") != null);
    const alpha = findLine(&content, "alpha").?;
    try testing.expect(alpha.no_wrap);
    // The numeric column is right aligned on every wrapped line: the single
    // digit is the last content span of its cell.
    const numeric = findTextLine(testing.allocator, &content, "1 │").?;
    var saw_digit = false;
    for (numeric.spans, 0..) |span, span_index| {
        if (!std.mem.eql(u8, span.text, "1")) continue;
        saw_digit = true;
        try testing.expectEqual(numeric.spans.len - 1, span_index + 2);
    }
    try testing.expect(saw_digit);
    for (content.lines) |line| {
        for (line.spans) |span| try testing.expect(!std.mem.eql(u8, span.text, "…"));
    }
}

test "markdown: an unbreakable table cell clips with the marker" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\| abcdefghijklmnopqrstuvwxyz0123456789 | value |
        \\|:-----|------:|
        \\| short | abcdefghijklmnopqrstuvwxyz0123456789 |
    );
    defer content.deinit();

    // A word with no break opportunity overflows its 24-cell column and is
    // clipped by the shared marker, which takes the header's bold paint.
    const header = findLine(&content, "abcdefghijklmnopqrstuvw").?;
    var marker: ?Span = null;
    for (header.spans) |span| {
        if (std.mem.eql(u8, span.text, "…")) marker = span;
    }
    const marker_span = marker orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?ui.Color, text_color), marker_span.style.color);
    try testing.expectEqual(@as(?bool, true), marker_span.style.bold);
    try testing.expect(marker_span.style.dim != true);
    try testing.expect(marker_span.link == null);

    // A body word with no opportunity clips the same way, with the body
    // paint (plain, not the header's bold).
    const body = findLine(&content, "short").?;
    var body_marker: ?Span = null;
    for (body.spans) |span| {
        if (std.mem.eql(u8, span.text, "…")) body_marker = span;
    }
    const body_marker_span = body_marker orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?ui.Color, text_color), body_marker_span.style.color);
    try testing.expect(body_marker_span.style.bold != true);
    try testing.expect(body_marker_span.style.dim != true);
    try testing.expect(body_marker_span.link == null);
}

test "markdown: thematic breaks keep their block prefix" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\---
        \\
        \\> ---
    );
    defer content.deinit();

    var saw_top_level = false;
    var saw_quoted = false;
    for (content.lines) |line| {
        if (!line.rule) continue;
        if (line.indent == 0 and line.spans.len == 0) saw_top_level = true;
        if (line.indent == 2 and line.spans.len == 1 and std.mem.eql(u8, line.spans[0].text, "│ ")) saw_quoted = true;
    }
    try testing.expect(saw_top_level);
    try testing.expect(saw_quoted);
}

test "markdown: setext headings and indented code" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\Heading
        \\=======
        \\
        \\    indented code
    );
    defer content.deinit();

    const heading = findLine(&content, "Heading").?;
    try testing.expect(heading.spans[0].style.bold == true);
    try testing.expect(heading.spans[0].style.underline == true);

    const code = findLine(&content, "indented code").?;
    try testing.expectEqual(@as(?ui.Color, null), code.spans[0].style.background);
}

test "markdown: links, autolinks and reference links" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\see [docs](https://example.com) and <https://example.org>
        \\
        \\[ref][id]
        \\
        \\[id]: https://example.net
    );
    defer content.deinit();

    const link_line = findTextLine(testing.allocator, &content, "docs").?;
    var saw_url = false;
    for (link_line.spans) |span| {
        if (std.mem.indexOf(u8, span.text, "(https://example.com)") != null) saw_url = span.style.dim orelse false;
    }
    try testing.expect(saw_url);

    const autolink = findTextLine(testing.allocator, &content, "https://example.org").?;
    var url_spans: usize = 0;
    for (autolink.spans) |span| {
        if (std.mem.indexOf(u8, span.text, "https://example.org") != null) url_spans += 1;
    }
    try testing.expectEqual(@as(usize, 1), url_spans);

    const reference = findTextLine(testing.allocator, &content, "ref").?;
    var saw_reference_url = false;
    for (reference.spans) |span| {
        if (std.mem.indexOf(u8, span.text, "(https://example.net)") != null) saw_reference_url = true;
    }
    try testing.expect(saw_reference_url);
}

test "markdown: images use alt text and raw HTML images render" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\![alt text](https://example.com/x.png)
        \\
        \\<span>hidden?</span> visible
        \\
        \\<img src="images/logo.jpg" alt="minecode" width="300">
        \\
        \\<div>block html</div>
    );
    defer content.deinit();

    try testing.expect(findLine(&content, "alt text") != null);
    try testing.expect(findLine(&content, "visible") != null);
    try testing.expect(findLine(&content, "hidden?") != null);
    // A raw HTML image keeps its alt text in the hover renderer.
    try testing.expect(findLine(&content, "minecode") != null);
    try testing.expect(findLine(&content, "block html") == null);
}

test "markdown: raw HTML images keep their source in document mode" {
    var content = try parseDocument(std.testing.allocator, std.testing.io,
        \\before <img src="images/logo.jpg" alt="logo" width="300"> after
    , .{});
    defer content.deinit();

    const line = findLine(&content, "logo").?;
    var found = false;
    for (line.spans) |span| {
        const image = span.image orelse continue;
        if (std.mem.eql(u8, image.url, "images/logo.jpg") and std.mem.eql(u8, image.alt, "logo")) found = true;
    }
    try std.testing.expect(found);
}

test "markdown: an align=center wrapper centers its image lines" {
    var content = try parseDocument(std.testing.allocator, std.testing.io,
        \\<div align="center">
        \\
        \\<img src="images/logo.jpg" alt="logo" width="300">
        \\
        \\</div>
        \\
        \\![left](images/other.png)
    , .{});
    defer content.deinit();

    try std.testing.expect(findLine(&content, "logo").?.center);
    try std.testing.expect(!findLine(&content, "left").?.center);
}

test "markdown: soft breaks, tabs, entities and escapes" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "first\nsecond\n\nA\tB &amp; C \\*literal\\*");
    defer content.deinit();

    try testing.expect(findLine(&content, "first") != null);
    try testing.expect(findLine(&content, "second") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "A    B") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "& C *literal*") != null);
}

test "markdown: invalid UTF-8 falls back to text" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "ok \xff bad");
    defer content.deinit();
    try testing.expect(content.lines.len > 0);
}

const FakeZigTokenizer = struct {
    fn getInitialState(_: *anyopaque, _: Allocator) anyerror!IState {
        return NullState;
    }

    fn tokenizeEncoded(_: *anyopaque, _: std.Io, allocator: Allocator, line: []const u8, _: bool, state: IState) anyerror!languages.EncodedTokenizationResult {
        var tokens: std.ArrayList(TokenPacked) = .empty;
        var keyword = TokenMetadata.default;
        keyword.foreground = 8;
        try tokens.append(allocator, .{ .endOffset = 0, .metadata = keyword });
        if (std.mem.indexOfScalar(u8, line, ' ')) |space| {
            try tokens.append(allocator, .{ .endOffset = @intCast(space), .metadata = TokenMetadata.default });
        }
        if (std.mem.indexOf(u8, line, "//")) |comment_start| {
            var comment = TokenMetadata.default;
            comment.foreground = 5;
            try tokens.append(allocator, .{ .endOffset = @intCast(comment_start), .metadata = comment });
        }
        return .{ .tokens = try tokens.toOwnedSlice(allocator), .endState = state };
    }
};

const Color = @import("../../../base/common/color.zig").Color;
const fake_token_colors = [_]Color{
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 106, .g = 153, .b = 85, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 0, .g = 0, .b = 0, .a = 1 },
    .{ .r = 197, .g = 134, .b = 192, .a = 1 },
};

fn registerFakeZigTokenizer() !void {
    TokenizationRegistry.instance.setColorMap(&fake_token_colors);
    try TokenizationRegistry.instance.register("zig", .{ .context = undefined, .vtable = &.{
        .getInitialState = FakeZigTokenizer.getInitialState,
        .tokenizeEncoded = FakeZigTokenizer.tokenizeEncoded,
    } });
}

test "markdown: fenced code uses TextMate token colors" {
    try registerFakeZigTokenizer();
    defer {
        TokenizationRegistry.instance.unregister("zig");
        TokenizationRegistry.instance.clearColorMap();
    }
    const testing = std.testing;
    var content = try parseWithOptions(testing.allocator, std.testing.io,
        \\```zig
        \\const name = "café"; // comment
        \\```
    , .{ .mode = .document });
    defer content.deinit();

    const spans = (findLine(&content, "const") orelse return error.TestExpectedEqual).spans;
    try testing.expectEqual(@as(usize, 4), spans.len);
    try testing.expectEqualStrings("const", spans[1].text);
    try testing.expectEqual(ui.Color{ .r = 197, .g = 134, .b = 192 }, spans[1].style.color.?);
    try testing.expectEqualStrings(" name = \"café\"; ", spans[2].text);
    try testing.expectEqualStrings("// comment", spans[3].text);
    try testing.expectEqual(ui.Color{ .r = 106, .g = 153, .b = 85 }, spans[3].style.color.?);
}

test "markdown: unknown fenced language stays plain" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\```not-a-language
        \\const answer = 42;
        \\```
    );
    defer content.deinit();

    for (content.lines) |line| {
        for (line.spans) |span| {
            if (!span.is_code) continue;
            try testing.expectEqual(code_block_color, span.style.color.?);
        }
    }
}

test "markdown: fenced code fallback language highlights" {
    try registerFakeZigTokenizer();
    defer {
        TokenizationRegistry.instance.unregister("zig");
        TokenizationRegistry.instance.clearColorMap();
    }
    const testing = std.testing;
    var content = try parseWithOptions(testing.allocator, std.testing.io,
        \\```
        \\const answer = 42;
        \\```
    , .{ .code_fence_fallback_language = "zig" });
    defer content.deinit();

    var saw_keyword = false;
    for (content.lines) |line| {
        for (line.spans) |span| {
            const color = span.style.color orelse continue;
            if (color.r == 197 and color.g == 134 and color.b == 192) saw_keyword = true;
        }
    }
    try testing.expect(saw_keyword);
}

test "markdown: many blank-separated paragraphs" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "one\n\ntwo\n\nthree\n\nfour\n\nfive\n\nsix\n\nseven\n\neight\n\nnine\n\nten");
    defer content.deinit();
    try testing.expect(content.lines.len >= 10);
}

test "markdown: empty and definition-only input render nothing" {
    const testing = std.testing;

    var empty = try parse(testing.allocator, std.testing.io, "");
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.lines.len);

    var definitions = try parse(testing.allocator, std.testing.io, "[id]: https://example.com");
    defer definitions.deinit();
    try testing.expectEqual(@as(usize, 0), definitions.lines.len);
}

test "markdown: quote and list continuations keep their prefix" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\> quoted text
        \\
        \\- listed text
    );
    defer content.deinit();

    const quote = findLine(&content, "quoted").?;
    try testing.expectEqual(@as(usize, 2), quote.indent);
    var quote_continuation: std.ArrayList(u8) = .empty;
    defer quote_continuation.deinit(testing.allocator);
    for (quote.continuation) |span| try quote_continuation.appendSlice(testing.allocator, span.text);
    try testing.expectEqualStrings("│ ", quote_continuation.items);

    const list = findTextLine(testing.allocator, &content, "listed").?;
    try testing.expectEqual(@as(usize, 2), list.indent);
    var list_continuation: std.ArrayList(u8) = .empty;
    defer list_continuation.deinit(testing.allocator);
    for (list.continuation) |span| try list_continuation.appendSlice(testing.allocator, span.text);
    try testing.expectEqualStrings("  ", list_continuation.items);
}

test "markdown: blockquote after a list is not dropped" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "- item\n\n> quote");
    defer content.deinit();
    try testing.expect(findLine(&content, "quote") != null);
}

test "markdown: splitAtWidth keeps UTF-8 intact" {
    const testing = std.testing;
    const text = "a宽b";
    const split = splitAtWidth(text, 3);
    try testing.expect(std.unicode.utf8ValidateSlice(text[0..split]));
    try testing.expectEqual(@as(usize, 3), textWidth(text[0..split]));
}

test "markdown: document mode keeps image URLs for the preview layout" {
    const allocator = std.testing.allocator;
    var content = try parseDocument(allocator, std.testing.io, "before ![shot](images/a.png) after\n\n![ref][id]\n\n[id]: b.jpg", .{});
    defer content.deinit();
    var saw_direct = false;
    var saw_reference = false;
    for (content.lines) |line| {
        for (line.spans) |span| {
            const image = span.image orelse continue;
            if (std.mem.eql(u8, image.url, "images/a.png")) {
                saw_direct = true;
                try std.testing.expectEqualStrings("shot", span.text);
            }
            if (std.mem.eql(u8, image.url, "b.jpg")) saw_reference = true;
        }
    }
    try std.testing.expect(saw_direct);
    try std.testing.expect(saw_reference);
}

test "document preview replaces only Mermaid fences and retains their source block" {
    const renderer = struct {
        fn lookup(_: *anyopaque, text: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, text, "A --> B")) "A → B" else null;
        }
    };
    var document = try parseDocument(std.testing.allocator, std.testing.io, "```mermaid\nA --> B\n```\n\n```text\nA --> B\n```", .{
        .mermaid = .{ .context = undefined, .lookup = renderer.lookup },
    });
    defer document.deinit();
    try std.testing.expect(findTextLine(std.testing.allocator, &document, "A → B") != null);
    try std.testing.expect(findTextLine(std.testing.allocator, &document, "A --> B") != null);
}

test "document math renderer respects inline, block, code and disabled contexts" {
    const renderer = struct {
        fn lookup(_: *anyopaque, source: []const u8) ?[]const u8 {
            const tex = std.mem.trim(u8, source, " \r\n");
            if (std.mem.eql(u8, tex, "x^2")) return "x²";
            if (std.mem.eql(u8, tex, "y^2")) return "y²";
            return null;
        }
    };
    const source = "Result $x^2$\n\n$$\ny^2\n$$\n\n`$x^2$`";
    const a = std.testing.allocator;
    var enabled = try parseDocument(a, std.testing.io, source, .{ .math = .{ .context = undefined, .lookup = renderer.lookup } });
    defer enabled.deinit();
    try std.testing.expect(findTextLine(a, &enabled, "Result x²") != null);
    try std.testing.expect(findTextLine(a, &enabled, "y²") != null);
    try std.testing.expect(findTextLine(a, &enabled, "$x^2$") != null);
    var disabled = try parseDocument(a, std.testing.io, source, .{});
    defer disabled.deinit();
    try std.testing.expect(findTextLine(a, &disabled, "Result $x^2$") != null);
}

test "markdown: actionable hover links keep destinations out of measured text" {
    var content = try parseWithOptions(std.testing.allocator, std.testing.io, "Go to [ArenaAllocator](file:///opt/zig/lib/std/heap/ArenaAllocator.zig#L1) | [Allocator](file:///opt/zig/lib/std/mem/Allocator.zig#L1)", .{ .hover_link_labels_only = true });
    defer content.deinit();
    try std.testing.expectEqual(@as(usize, "Go to ArenaAllocator | Allocator".len), content.maxLineWidth());
    const line = content.lines[0];
    var count: usize = 0;
    for (line.spans) |span| {
        try std.testing.expect(std.mem.indexOf(u8, span.text, "file:///") == null);
        if (span.link) |link| {
            try std.testing.expect(std.mem.startsWith(u8, link, "file:///opt/zig/lib/std/"));
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
