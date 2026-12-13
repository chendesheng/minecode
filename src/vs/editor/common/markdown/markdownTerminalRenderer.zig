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
//!    text as its fallback and publishes displayable images as inline `img`
//!    elements with pixel dimensions resolved at the terminal boundary;
//!  * task markers mount as disabled checkbox inputs, as in marked's
//!    Renderer.checkbox and markdownRenderer.ts. Their terminal glyphs
//!    also supply the cell width and plain text for row projections;
//!  * list and item nodes group projected rows with display: contents.
//!    The UI list counters and markers are included in row text so that
//!    offscreen wrapping, copy and hit testing use the same columns;
//!  * tables render as box-drawing grids; a cell wraps within its column at
//!    browser break opportunities, and a word that cannot fit ends in the
//!    shared text-overflow marker. The hover caps columns because it does not
//!    know its width; the preview re-lays every table at the pane width from
//!    the columns' min-content/max-content widths;
//!  * raw HTML is parsed by the sibling `html.zig` and mapped onto the same
//!    line/span projection: inline tags become text attributes, block tags
//!    reuse the block primitives (headings, quotes, lists, preformatted text,
//!    tables), `<kbd>` uses the keybinding-label colors, and the hover keeps
//!    `domSanitize`'s span-only `style` rule. Unknown tags keep their children;
//!    `script`/`style`/`template` content is dropped. There is no CSS engine,
//!    inline padding/border box or `<style>` application;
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
const html = @import("html.zig");
const base_color = @import("../../../base/common/color.zig");
const GraphemeIterator = @import("../../../base/common/graphemeBreak.zig").GraphemeIterator;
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
    size: ui.image.SizeHints = .{},
};

/// Resolves a `var(--vscode-*)` reference or a keybinding-label color through
/// the active theme. The renderer stays independent of the theme service; each
/// surface supplies the lookup and the renderer falls back to terminal-only
/// colors when no resolver is present.
pub const ColorResolver = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, id: []const u8) ?ui.Color,
};

/// Block-container style inherited by the lines a raw HTML block emits.
const HtmlBlockStyle = struct {
    text_align: ?ui.TextAlign = null,
    /// Nearest enclosing `background-color`: terminal rows cannot paint nested
    /// background rectangles, so the innermost declaration wins.
    background: ?ui.Color = null,
    /// Inherited text color from a block container.
    color: ?ui.Color = null,
};

const HtmlBlockFrame = struct {
    name: []const u8,
    style: HtmlBlockStyle,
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
    /// replaces the alt text with an atomic inline when the file is displayable.
    image: ?Image = null,
    /// Only parsed task markers and HTML checkbox inputs carry this state.
    checkbox: ?bool = null,

    fn checkboxInput(checked: bool, style: ui.Style) Span {
        const glyphs = ui.dom.CheckboxGlyphs{};
        return .{ .text = if (checked) glyphs.checked else glyphs.unchecked, .style = style, .checkbox = checked };
    }

    pub fn createNode(self: Span, doc: *ui.Document) !*ui.Node {
        if (self.checkbox) |checked| {
            const input = try doc.createElement(.input);
            try input.setAttribute("type", "checkbox");
            if (checked) try input.setAttribute("checked", "");
            try input.setDisabled(true);
            try input.setStyle(self.style.merge(.{ .display = .inline_, .user_select = .none, .pointer = .default }));
            return input;
        }
        const text = try doc.createText(self.text);
        try text.setStyle(self.style);
        return text;
    }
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

const List = struct {
    parent: ?*const ListItem,
    depth: usize,
    ordered: bool,
    reversed: bool,
    gutter: usize = 0,

    fn create(allocator: Allocator, parent: ?*const ListItem, ordered: bool, reversed: bool) !*List {
        const list = try allocator.create(List);
        list.* = .{
            .parent = parent,
            .depth = if (parent) |item| item.list.depth + 1 else 0,
            .ordered = ordered,
            .reversed = reversed,
        };
        return list;
    }

    fn itemContext(self: *const List, allocator: Allocator, ctx: Context, ordinal: ?i32) !Context {
        const item = try allocator.create(ListItem);
        item.* = .{ .list = self, .ordinal = ordinal };
        var child = ctx;
        child.list_item = item;
        return child;
    }
};

pub const ListItem = struct {
    list: *const List,
    ordinal: ?i32,
};

/// Mount one list per group and one li per item, even if the first visible
/// row is a continuation. Only the current ancestor path needs to be kept.
pub const ListDom = struct {
    current: ?*const ListItem = null,
    node: ?*ui.Node = null,

    pub fn parentFor(self: *ListDom, root: *ui.Node, target: ?*const ListItem) error{ OutOfMemory, WrongDocument, Cycle }!*ui.Node {
        const item = target orelse {
            self.* = .{};
            return root;
        };
        while (self.current) |previous| {
            if (previous.list.depth <= item.list.depth) break;
            self.current = previous.list.parent;
            self.node = self.node.?.parent.?.parent;
        }
        if (self.current == item) return self.node.?;
        const list = if (self.current != null and self.current.?.list == item.list)
            self.node.?.parent.?
        else blk: {
            const parent = try self.parentFor(root, item.list.parent);
            const list = try root.document.createElement(if (item.list.ordered) .ol else .ul);
            try list.setStyle(.{ .display = .contents });
            if (item.ordinal) |number| try setNumber(list, "start", number);
            if (item.list.reversed) try list.setAttribute("reversed", "");
            break :blk try parent.appendChild(list);
        };
        const li = try root.document.createElement(.li);
        try li.setStyle(.{ .display = .contents });
        if (item.ordinal) |number| try setNumber(li, "value", number);
        self.current = item;
        self.node = try list.appendChild(li);
        return li;
    }

    fn setNumber(node: *ui.Node, name: []const u8, value: i32) !void {
        var buf: [16]u8 = undefined;
        try node.setAttribute(name, std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable);
    }
};

pub const Line = struct {
    spans: []Span = &.{},
    list_item: ?*const ListItem = null,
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
    /// Raw HTML `align`/`text-align` for the block that produced this line.
    /// The preview and hover apply it to their row node; image placements use
    /// it for horizontal centering.
    text_align: ui.TextAlign = .left,
    /// Row background from a raw HTML block container (document mode only;
    /// the hover sanitizer drops style attributes outside `<span>`).
    background: ?ui.Color = null,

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
    /// Block containers left open by a raw HTML fragment (`<div>`,
    /// `<blockquote>`, ...) so Markdown blocks that follow in separate
    /// fragments keep the container's alignment, color and background.
    html_blocks: std.ArrayList(HtmlBlockFrame) = .empty,

    /// Applies the open raw HTML containers to a block context.
    fn effectiveHtmlBlock(self: *const ParseState, base: HtmlBlockStyle) HtmlBlockStyle {
        var result = base;
        for (self.html_blocks.items) |frame| {
            if (frame.style.text_align) |value| result.text_align = value;
            if (frame.style.color) |value| result.color = value;
            if (frame.style.background) |value| result.background = value;
        }
        return result;
    }
};

pub const TextRenderer = struct {
    context: *anyopaque,
    lookup: *const fn (*anyopaque, []const u8) ?[]const u8,
};

/// A rendered Mermaid fence. Text keeps the terminal diagram rendering; image
/// is a displayable source (the preview uses a `data:` URL) that takes the same
/// inline layout as a Markdown image.
pub const Rendered = union(enum) {
    text: []const u8,
    image: []const u8,
};

/// Host renderer for Mermaid fences. Kept separate from `TextRenderer` so the
/// image result does not change the math renderer contract.
pub const MermaidRenderer = struct {
    context: *anyopaque,
    lookup: *const fn (*anyopaque, []const u8) ?Rendered,
};

const Context = struct {
    io: std.Io,
    list_item: ?*const ListItem = null,
    request_tokenizer: ?*const fn (std.Io, []const u8) void = null,
    mermaid: ?MermaidRenderer = null,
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
    /// Active theme color lookup for raw HTML `var(--vscode-*)` values and the
    /// keybinding-label `<kbd>` style.
    theme_color: ?ColorResolver = null,
    html_block: HtmlBlockStyle = .{},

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

    fn withHtmlBlock(self: Context, style: HtmlBlockStyle) Context {
        var result = self;
        result.html_block = style;
        return result;
    }

    fn themeColor(self: Context, id: []const u8) ?ui.Color {
        const resolver = self.theme_color orelse return null;
        return resolver.get(resolver.context, id);
    }
};

pub const ParseOptions = struct {
    /// Request the host grammar on first use of each fenced language.
    request_tokenizer: ?*const fn (std.Io, []const u8) void = null,
    mermaid: ?MermaidRenderer = null,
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
    /// Theme lookup for raw HTML styles (`var(--vscode-*)`) and `<kbd>`.
    theme_color: ?ColorResolver = null,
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
        .theme_color = options.theme_color,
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
        .list_item = ctx.list_item,
        .continuation = try continuation.toOwnedSlice(allocator),
        .indent = textWidth(ctx.prefix) + extra_indent,
        .rule = rule,
        .no_wrap = no_wrap,
        .block = ctx.block,
        .text_align = ctx.html_block.text_align orelse .left,
        .background = ctx.html_block.background,
    };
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
        // Raw HTML containers opened by an earlier sibling (`<div>`, ...) keep
        // styling the Markdown blocks that follow until their closing tag.
        var child_ctx = ctx;
        if (ctx.state) |state| child_ctx.html_block = state.effectiveHtmlBlock(ctx.html_block);
        var block_lines: std.ArrayList(Line) = .empty;
        try renderBlock(allocator, &block_lines, definitions, node, child_ctx, depth);
        if (block_lines.items.len == 0) continue;
        if (emitted > 0 and separate_blocks) {
            try out.append(allocator, try makeLine(allocator, child_ctx, &.{}, 0, false, false));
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
        .html => |raw| try renderHtmlBlock(allocator, out, definitions, node, raw, ctx, depth),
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
    if (ctx.mode == .document) {
        if (std.ascii.eqlIgnoreCase(fence, "mermaid")) {
            if (ctx.mermaid) |renderer| {
                if (renderer.lookup(renderer.context, value)) |rendered| {
                    switch (rendered) {
                        .text => |diagram| {
                            var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, diagram, "\r\n"), '\n');
                            while (rows.next()) |row| try appendPlainCodeLine(allocator, out, block_ctx, row);
                        },
                        .image => |url| try appendMermaidImage(allocator, out, block_ctx, url),
                    }
                    return;
                }
            }
        } else if (std.ascii.eqlIgnoreCase(fence, "math")) {
            if (ctx.math) |renderer| {
                if (renderer.lookup(renderer.context, value)) |diagram| {
                    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, diagram, "\r\n"), '\n');
                    while (rows.next()) |row| try appendPlainCodeLine(allocator, out, block_ctx, row);
                    return;
                }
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

/// A Mermaid renderer can produce a displayable image. The span keeps the alt
/// text for copy/fallback and lets the preview document reserve image rows,
/// the same path a Markdown image takes. The URL is copied into the content
/// arena because the renderer cache may be invalidated later.
fn appendMermaidImage(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    url: []const u8,
) !void {
    const alt = "Mermaid diagram";
    const copy = try allocator.dupe(u8, url);
    const spans = try allocator.alloc(Span, 1);
    spans[0] = .{
        .text = alt,
        .image = .{ .url = copy, .alt = alt },
    };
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
    const group = try List.create(allocator, ctx.list_item, list.ordered, false);
    var counter = ui.list.Counter.init(std.math.cast(i32, list.start orelse 1), false, 0);
    if (list.ordered) {
        var probe = counter;
        var sibling = node.first_child;
        while (sibling) |item| : (sibling = item.next) {
            if (item.data == .list_item) group.gutter = @max(group.gutter, std.fmt.count("{d}. ", .{probe.next(null)}));
        }
    }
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

        const item_block = nextBlock(ctx, item, .list_item, depth + 1);
        const item_ctx = try group.itemContext(allocator, ctx, if (list.ordered) counter.next(null) else null);
        if (item_index > 0 and list.spread) {
            // Keep the separator in document order inside the list.
            try out.append(allocator, try makeLine(allocator, item_ctx.withoutBlock(), &.{}, 0, false, false));
        }
        var item_lines: std.ArrayList(Line) = .empty;
        try renderBlocks(allocator, &item_lines, definitions, item, item_ctx, list.spread, depth + 1);
        for (item_lines.items) |*line| {
            if (line.block.id == 0) line.block = item_block;
        }

        const first_is_list = item.first_child != null and item.first_child.?.data == .list;
        try appendListItem(allocator, out, item_ctx.withBlock(item_block), item_lines.items, item.data.list_item.checked, first_is_list);
        item_index += 1;
    }
}

/// Keep the marker and continuation prefixes paired, including when the
/// preview lays out a task label containing an inline image.
fn appendListItem(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    lines: []Line,
    checked: ?bool,
    first_is_list: bool,
) RenderError!void {
    const item = ctx.list_item.?;
    const style = ui.Style{ .color = text_color };
    const gap = Span{ .text = " " };
    const marker: []const Span = if (checked) |state|
        &.{ Span.checkboxInput(state, style), gap }
    else blk: {
        const label = try ui.list.marker(allocator, item.ordinal, item.list.depth);
        const aligned = try ui.list.alignMarker(allocator, label, textWidth(label), item.list.gutter);
        break :blk &.{.{ .text = aligned, .style = style }};
    };
    const width = spansWidth(marker);
    // When the first child is a nested list the outer marker needs its own row.
    if (lines.len == 0 or first_is_list) {
        try out.append(allocator, try makeLine(allocator, ctx, marker, width, false, false));
        if (lines.len == 0) return;
    }

    const padding: []const Span = if (checked != null)
        &.{ gap, gap }
    else
        &.{.{ .text = try spaces(allocator, width) }};
    for (lines, 0..) |*line, index| {
        const prefix = if (index == 0 and !first_is_list) marker else padding;
        line.spans = try std.mem.concat(allocator, Span, &.{ prefix, line.spans });
        line.continuation = try std.mem.concat(allocator, Span, &.{ padding, line.continuation });
        line.indent += width;
    }
    try out.appendSlice(allocator, lines);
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
    /// Leading rows painted with the header style and separated from the body.
    /// Markdown tables always have exactly one; raw HTML tables derive the
    /// count from `<thead>` and leading `<th>` rows.
    header_rows: usize = 1,
    prefix: []const u8 = "",
    prefix_style: ui.Style = .{},
    /// Row background inherited from a raw HTML block container.
    background: ?ui.Color = null,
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
        .header_rows = 1,
        .background = ctx.html_block.background,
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
    var base = Context{
        .io = undefined,
        .prefix = table.prefix,
        .prefix_style = table.prefix_style,
        .html_block = .{ .background = table.background },
    };
    const table_ctx = base.withBlock(table.table_block);
    try out.append(allocator, try makeLine(allocator, table_ctx, try borderSpans(allocator, "┌", "┬", "┐", widths), 0, false, true));
    const header_rows = @min(table.header_rows, table.rows.len);
    var row_index: usize = 0;
    while (row_index < header_rows) : (row_index += 1) {
        const block = if (row_index == 0)
            table.header_block
        else if (row_index < table.row_blocks.len)
            table.row_blocks[row_index]
        else
            table.table_block;
        try appendPhysicalTableRow(allocator, out, base.withBlock(block), table.rows[row_index], widths, table.alignments, true);
    }
    if (header_rows > 0 and header_rows < table.rows.len) {
        try out.append(allocator, try makeLine(allocator, table_ctx, try borderSpans(allocator, "├", "┼", "┤", widths), 0, false, true));
    }
    while (row_index < table.rows.len) : (row_index += 1) {
        const block = if (row_index < table.row_blocks.len) table.row_blocks[row_index] else table.table_block;
        try appendPhysicalTableRow(allocator, out, base.withBlock(block), table.rows[row_index], widths, table.alignments, false);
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
    // Raw HTML tables may have ragged rows (`<td>` counts differ); the column
    // set is the widest row, not the header row.
    var column_count: usize = 0;
    for (table.rows) |row| column_count = @max(column_count, row.len);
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
        try out.append(allocator, .{ .text = value, .style = span.style, .link = span.link, .checkbox = span.checkbox });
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
            try spans.append(allocator, .{ .text = span.text, .style = style, .link = span.link, .checkbox = span.checkbox });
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
            try result.append(allocator, .{ .text = span.text[0..take], .style = span.style, .link = span.link, .checkbox = span.checkbox });
            break;
        }
        try result.append(allocator, span);
        used += textWidth(span.text);
    }
    return try result.toOwnedSlice(allocator);
}

const HtmlInlineFrame = struct {
    tag: html.Tag,
    name: []const u8,
    style: ui.Style = .{},
    previous_link: ?[]const u8 = null,
    link: ?[]const u8 = null,
    /// Index into the builder's spans where this element started, used to
    /// reconstruct the label for the non-hover URL suffix.
    span_start: usize = 0,
    /// `<kbd>` adds one cell of padding on each side.
    pads: bool = false,
    /// `<q>` renders typographic quotes as separate inline nodes.
    quote: bool = false,
    /// `display: none` subtree; text and images are skipped until the closing
    /// tag arrives in a later inline fragment.
    hidden: bool = false,
    /// `white-space: pre`; HTML whitespace runs are not collapsed.
    pre: bool = false,
};

const InlineBuilder = struct {
    allocator: Allocator,
    ctx: Context,
    out: *std.ArrayList(Line),
    replace_newline: bool = false,
    link: ?[]const u8 = null,
    spans: std.ArrayList(Span),
    /// Raw HTML tags are usually separate Markdown nodes (`<b>` then the
    /// Markdown text then `</b>`), so the inline style frames live on the
    /// builder and survive across the siblings of one paragraph, heading or
    /// table cell.
    html_frames: std.ArrayList(HtmlInlineFrame) = .empty,
    /// The previous appended HTML content ended in a space: swallow the next
    /// leading space so whitespace collapsing and `<kbd>` padding never
    /// produce double cells.
    suppress_space: bool = false,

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

    fn appendChunk(self: *InlineBuilder, chunk: []const u8, style: ui.Style) !void {
        if (self.hiddenDepth() > 0) return;
        var text = chunk;
        if (text.len > 0 and text[0] == ' ' and (self.suppress_space or self.spans.items.len == 0)) {
            text = text[1..];
        }
        if (text.len == 0) return;
        self.suppress_space = false;
        const expanded = try expandTabs(self.allocator, text);
        if (expanded.len == 0) return;
        try self.spans.append(self.allocator, .{
            .text = expanded,
            .style = style.merge(self.htmlStyle()),
            .link = self.link,
        });
    }

    fn hiddenDepth(self: *const InlineBuilder) usize {
        var hidden: usize = 0;
        for (self.html_frames.items) |frame| {
            if (frame.hidden) hidden += 1;
        }
        return hidden;
    }

    fn preservesWhitespace(self: *const InlineBuilder) bool {
        for (self.html_frames.items) |frame| {
            if (frame.pre) return true;
        }
        return false;
    }

    fn htmlStyle(self: *const InlineBuilder) ui.Style {
        var style = ui.Style{};
        for (self.html_frames.items) |frame| style = style.merge(frame.style);
        return style;
    }

    /// Appends text that came from a raw HTML fragment: whitespace runs in
    /// normal flow collapse to one cell, matching the browser's `white-space:
    /// normal`. `<pre>` content bypasses this and keeps its whitespace.
    fn appendHtmlText(self: *InlineBuilder, text: []const u8, style: ui.Style) !void {
        if (self.hiddenDepth() > 0) return;
        if (self.preservesWhitespace()) {
            var rows = std.mem.splitScalar(u8, text, '\n');
            var first = true;
            while (rows.next()) |row| {
                if (!first) try self.hardBreak();
                first = false;
                const expanded = try expandTabs(self.allocator, row);
                if (expanded.len == 0) continue;
                try self.spans.append(self.allocator, .{
                    .text = expanded,
                    .style = style.merge(self.htmlStyle()),
                    .link = self.link,
                    .is_code = true,
                });
            }
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        var pending_space = false;
        for (text) |byte| {
            if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
                pending_space = true;
                continue;
            }
            if (pending_space) {
                try out.append(self.allocator, ' ');
                pending_space = false;
            }
            try out.append(self.allocator, byte);
        }
        if (pending_space) try out.append(self.allocator, ' ');
        if (out.items.len == 0) return;
        try self.appendChunk(out.items, style);
        if (out.items[out.items.len - 1] == ' ') self.suppress_space = true;
    }

    /// One cell of padding for `<kbd>`; collapses against adjacent HTML
    /// whitespace and never starts a line with a lone cell.
    fn appendPaddingSpace(self: *InlineBuilder, style: ui.Style) !void {
        if (self.hiddenDepth() > 0) return;
        if (self.spans.items.len == 0) return;
        if (self.lastCharIsSpace()) {
            self.suppress_space = true;
            return;
        }
        try self.spans.append(self.allocator, .{
            .text = " ",
            .style = style.merge(self.htmlStyle()),
            .link = self.link,
        });
        self.suppress_space = true;
    }

    fn lastCharIsSpace(self: *const InlineBuilder) bool {
        if (self.spans.items.len == 0) return false;
        const text = self.spans.items[self.spans.items.len - 1].text;
        return text.len > 0 and text[text.len - 1] == ' ';
    }

    fn pushHtmlFrame(self: *InlineBuilder, frame: HtmlInlineFrame) !void {
        var entry = frame;
        entry.previous_link = self.link;
        entry.span_start = self.spans.items.len;
        if (entry.link) |target| {
            entry.link = target;
            self.link = target;
        }
        if (entry.quote) try self.appendText("\u{201c}", entry.style);
        try self.html_frames.append(self.allocator, entry);
        if (entry.pads) try self.appendPaddingSpace(entry.style);
    }

    fn popHtmlName(self: *InlineBuilder, name: []const u8) !void {
        var index = self.html_frames.items.len;
        while (index > 0) {
            index -= 1;
            if (!std.mem.eql(u8, self.html_frames.items[index].name, name)) continue;
            // Close every inner frame first (browsers close implicitly nested
            // inline elements when an outer closing tag arrives).
            var inner = self.html_frames.items.len;
            while (inner > index + 1) {
                inner -= 1;
                try self.closeHtmlFrame(self.html_frames.items[inner], false);
            }
            try self.closeHtmlFrame(self.html_frames.items[index], true);
            self.html_frames.shrinkRetainingCapacity(index);
            return;
        }
    }

    fn closeHtmlFrame(self: *InlineBuilder, frame: HtmlInlineFrame, emit_padding: bool) !void {
        if (frame.quote) try self.appendText("\u{201d}", frame.style);
        if (emit_padding and frame.pads) try self.appendPaddingSpace(frame.style);
        if (frame.link) |target| {
            self.link = frame.previous_link;
            try self.appendLinkSuffix(frame.span_start, target);
        }
    }

    /// Recreates the plain-text hover fallback that appends a Markdown link's
    /// destination after its label. The browser shows only the label; outside
    /// the editor hover and the document preview the renderer keeps the URL
    /// readable, exactly like Markdown links.
    fn appendLinkSuffix(self: *InlineBuilder, start: usize, target: []const u8) !void {
        if (!showLinkUrl(self.ctx)) return;
        if (start >= self.spans.items.len) return;
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(self.allocator);
        for (self.spans.items[start..]) |span| try label.appendSlice(self.allocator, span.text);
        if (std.mem.eql(u8, label.items, target)) return;
        const suffix = try std.fmt.allocPrint(self.allocator, " ({s})", .{target});
        try self.spans.append(self.allocator, .{
            .text = suffix,
            .style = .{ .dim = true, .color = link_color },
            .link = self.link,
        });
    }

    fn appendImage(self: *InlineBuilder, image: Image) !void {
        if (self.hiddenDepth() > 0) return;
        self.suppress_space = false;
        var expanded = image;
        expanded.alt = try expandTabs(self.allocator, image.alt);
        try self.spans.append(self.allocator, .{
            .text = expanded.alt,
            .style = .{ .dim = true, .color = text_color },
            .link = self.link,
            .image = expanded,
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
        self.suppress_space = false;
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

/// Keycap and browser-default colors used when the theme does not provide the
/// VS Code rule (or no theme resolver is wired, as in unit tests).
const kbd_background_fallback = ui.Color{ .r = 60, .g = 60, .b = 60 };
const kbd_foreground_fallback = ui.Color{ .r = 220, .g = 220, .b = 220 };
const mark_background = ui.Color{ .r = 255, .g = 255, .b = 0 };
const mark_foreground = ui.Color{ .r = 0, .g = 0, .b = 0 };

/// The subset of a raw HTML `style` declaration the terminal renderer
/// understands. Everything else is ignored (there is no CSS parser).
const ParsedStyle = struct {
    color: ?ui.Color = null,
    background: ?ui.Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strikethrough: ?bool = null,
    text_align: ?ui.TextAlign = null,
    hidden: bool = false,
    pre: bool = false,
};

/// Parses the sanitized `style` subset. The hover mirrors
/// `allowedMarkdownHtmlAttributes` in `src/vs/base/browser/markdownRenderer.ts`
/// (only `<span>` and only `color`/`background-color`); the document preview
/// accepts the small property set the terminal can express.
fn parseStyleDeclarations(ctx: Context, element: *const html.Element) ParsedStyle {
    var parsed = ParsedStyle{};
    const raw = element.attribute("style") orelse return parsed;
    const hover = ctx.mode == .hover;
    if (hover and element.tag != .span) return parsed;

    var iterator = std.mem.splitScalar(u8, raw, ';');
    while (iterator.next()) |declaration| {
        const colon = std.mem.indexOfScalar(u8, declaration, ':') orelse continue;
        const name = std.mem.trim(u8, declaration[0..colon], " \t\r\n");
        const value = std.mem.trim(u8, declaration[colon + 1 ..], " \t\r\n");
        if (name.len == 0 or value.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(name, "color")) {
            parsed.color = parseColorValue(ctx, value) orelse parsed.color;
        } else if (std.ascii.eqlIgnoreCase(name, "background-color")) {
            parsed.background = parseColorValue(ctx, value) orelse parsed.background;
        } else if (hover) {
            // `display:inline-block` and `border-radius` are accepted by the
            // sanitizer for icon spans; a terminal cell has no equivalent.
            continue;
        } else if (std.ascii.eqlIgnoreCase(name, "font-weight")) {
            if (std.ascii.eqlIgnoreCase(value, "bold") or std.ascii.eqlIgnoreCase(value, "bolder")) {
                parsed.bold = true;
            } else if (std.ascii.eqlIgnoreCase(value, "normal") or std.ascii.eqlIgnoreCase(value, "lighter")) {
                parsed.bold = false;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "font-style")) {
            if (std.ascii.eqlIgnoreCase(value, "italic") or std.ascii.eqlIgnoreCase(value, "oblique")) {
                parsed.italic = true;
            } else if (std.ascii.eqlIgnoreCase(value, "normal")) {
                parsed.italic = false;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "text-decoration")) {
            if (containsIgnoreCase(value, "underline")) parsed.underline = true;
            if (containsIgnoreCase(value, "line-through")) parsed.strikethrough = true;
            if (std.ascii.eqlIgnoreCase(value, "none")) {
                parsed.underline = false;
                parsed.strikethrough = false;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "text-align")) {
            if (std.ascii.eqlIgnoreCase(value, "center")) {
                parsed.text_align = .center;
            } else if (std.ascii.eqlIgnoreCase(value, "right")) {
                parsed.text_align = .right;
            } else if (std.ascii.eqlIgnoreCase(value, "left")) {
                parsed.text_align = .left;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "display")) {
            if (std.ascii.eqlIgnoreCase(value, "none")) parsed.hidden = true;
        } else if (std.ascii.eqlIgnoreCase(name, "white-space")) {
            if (std.ascii.eqlIgnoreCase(value, "pre") or std.ascii.eqlIgnoreCase(value, "pre-wrap")) parsed.pre = true;
        }
    }
    return parsed;
}

fn parseColorValue(ctx: Context, raw: []const u8) ?ui.Color {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return null;
    if (std.ascii.startsWithIgnoreCase(value, "var(")) {
        const close = std.mem.lastIndexOfScalar(u8, value, ')') orelse return null;
        var name = std.mem.trim(u8, value[4..close], " \t\r\n");
        if (!std.mem.startsWith(u8, name, "--vscode-")) return null;
        name = name["--vscode-".len..];
        // VS Code derives the CSS variable name from the color id by replacing
        // `.` with `-`; reverse the mapping for the common camelCase ids.
        var buffer: [128]u8 = undefined;
        if (name.len > buffer.len) return ctx.themeColor(name);
        for (name, 0..) |byte, index| buffer[index] = if (byte == '-') '.' else byte;
        if (ctx.themeColor(buffer[0..name.len])) |color| return color;
        return ctx.themeColor(name);
    }
    const parsed = base_color.Color.fromHex(value) catch return null;
    if (parsed.a >= 0.999) return .{ .r = parsed.r, .g = parsed.g, .b = parsed.b };
    // Terminal cells have no alpha channel; composite over the theme editor
    // background when one is available and drop alpha otherwise.
    if (ctx.themeColor("editor.background")) |background| {
        return .{
            .r = @intFromFloat(@as(f32, @floatFromInt(parsed.r)) * parsed.a + @as(f32, @floatFromInt(background.r)) * (1 - parsed.a)),
            .g = @intFromFloat(@as(f32, @floatFromInt(parsed.g)) * parsed.a + @as(f32, @floatFromInt(background.g)) * (1 - parsed.a)),
            .b = @intFromFloat(@as(f32, @floatFromInt(parsed.b)) * parsed.a + @as(f32, @floatFromInt(background.b)) * (1 - parsed.a)),
        };
    }
    return .{ .r = parsed.r, .g = parsed.g, .b = parsed.b };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn toUiStyle(parsed: ParsedStyle) ui.Style {
    return .{
        .color = parsed.color,
        .background = parsed.background,
        .bold = parsed.bold,
        .italic = parsed.italic,
        .underline = parsed.underline,
        .strikethrough = parsed.strikethrough,
    };
}

fn isDroppedHtmlTag(tag: html.Tag) bool {
    return switch (tag) {
        .script, .style, .template, .noscript, .iframe, .object, .embed, .svg, .math, .title => true,
        else => false,
    };
}

fn htmlTagIsHidden(ctx: Context, element: *const html.Element) bool {
    if (ctx.mode != .document) return false;
    return parseStyleDeclarations(ctx, element).hidden;
}

fn isCheckboxInput(element: *const html.Element) bool {
    if (element.tag != .input) return false;
    const kind = element.attribute("type") orelse return false;
    return std.ascii.eqlIgnoreCase(kind, "checkbox");
}

fn inlineHtmlStyleFromParsed(ctx: Context, element: *const html.Element, parsed: ParsedStyle) ui.Style {
    var style = toUiStyle(parsed);
    switch (element.tag) {
        .b, .strong => style.bold = true,
        .i, .em, .cite, .dfn, .@"var" => style.italic = true,
        .code, .samp, .tt => style.color = style.color orelse code_color,
        .kbd => {
            style.color = style.color orelse ctx.themeColor("keybindingLabel.foreground") orelse kbd_foreground_fallback;
            style.background = style.background orelse ctx.themeColor("keybindingLabel.background") orelse kbd_background_fallback;
        },
        .mark => {
            style.background = style.background orelse mark_background;
            style.color = style.color orelse mark_foreground;
        },
        .del, .s, .strike => style.strikethrough = true,
        .ins, .u => style.underline = true,
        .small => style.dim = true,
        .a => {
            const href = element.attribute("href") orelse return style;
            if (!ctx.hover_link_labels_only or isOpenableHoverLink(href)) {
                style.color = style.color orelse link_color;
                style.underline = true;
            }
        },
        else => {},
    }
    return style;
}

/// HTML's unquoted attribute syntax includes the slash in `height=16/>`.
/// Read the pixel dimension without modifying URL or other attribute values.
fn imagePixels(raw: ?[]const u8) ?usize {
    const value = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    var end: usize = 0;
    while (end < value.len and std.ascii.isDigit(value[end])) end += 1;
    const suffix = std.mem.trimEnd(u8, value[end..], "/");
    if (end == 0 or (suffix.len != 0 and !std.ascii.eqlIgnoreCase(suffix, "px"))) return null;
    return std.fmt.parseUnsigned(usize, value[0..end], 10) catch null;
}

fn appendHtmlImage(builder: *InlineBuilder, element: *const html.Element) !void {
    const src = element.attribute("src") orelse return;
    const alt = element.attribute("alt") orelse "";
    const title = element.attribute("title");
    if (isDocument(builder.ctx)) {
        const size = ui.image.SizeHints{
            .width_px = imagePixels(element.attribute("width")),
            .height_px = imagePixels(element.attribute("height")),
        };
        if (size.width_px == 0 or size.height_px == 0) return;
        try builder.appendImage(.{ .url = src, .alt = alt, .title = title, .size = size });
    } else if (alt.len > 0) {
        try builder.appendHtmlText(alt, .{ .dim = true, .color = text_color });
    }
}

fn renderHtmlInlineFragment(
    allocator: Allocator,
    builder: *InlineBuilder,
    raw: []const u8,
    style: ui.Style,
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    const fragment = try html.parse(allocator, raw);
    for (fragment.roots) |node| try renderHtmlInlineNode(allocator, builder, node, style, depth + 1);
    for (fragment.stray_end) |name| try builder.popHtmlName(name);
}

fn renderHtmlInlineNode(
    allocator: Allocator,
    builder: *InlineBuilder,
    node: html.Node,
    style: ui.Style,
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    switch (node) {
        .text => |text| {
            var base = style;
            if (builder.ctx.html_block.color) |color| {
                if (base.color) |current| {
                    if (std.meta.eql(current, text_color)) base.color = color;
                } else base.color = color;
            }
            try builder.appendHtmlText(text, base);
        },
        .element => |element| try renderHtmlInlineElement(allocator, builder, element, style, depth + 1),
    }
}

fn renderHtmlInlineElement(
    allocator: Allocator,
    builder: *InlineBuilder,
    element: *const html.Element,
    style: ui.Style,
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    if (isDroppedHtmlTag(element.tag)) return;
    const parsed = parseStyleDeclarations(builder.ctx, element);
    if (parsed.hidden) {
        try builder.pushHtmlFrame(.{ .tag = element.tag, .name = element.name, .hidden = true });
        return;
    }

    switch (element.tag) {
        .br => {
            try builder.hardBreak();
            return;
        },
        .img => {
            try appendHtmlImage(builder, element);
            return;
        },
        .input => {
            if (isCheckboxInput(element) and builder.hiddenDepth() == 0) {
                try builder.spans.append(allocator, Span.checkboxInput(element.hasAttribute("checked"), style.merge(builder.htmlStyle())));
                builder.suppress_space = false;
            }
            return;
        },
        .wbr, .source, .col, .colgroup, .hr, .caption => return,
        .rt, .rp => return,
        else => {},
    }

    if (element.tag == .a) {
        if (element.attribute("href") == null) {
            try renderHtmlInlineChildren(allocator, builder, element, style, depth + 1);
            return;
        }
        // HTML closes an open anchor before a nested one.
        try builder.popHtmlName("a");
    }

    if (element.tag == .ruby) {
        for (element.children.items) |child| switch (child) {
            .text => |text| try builder.appendHtmlText(text, style),
            .element => |inner| switch (inner.tag) {
                .rt, .rp => {},
                else => try renderHtmlInlineNode(allocator, builder, child, style, depth + 1),
            },
        };
        return;
    }
    if (element.tag == .q) {
        if (element.children.items.len == 0) {
            try builder.pushHtmlFrame(.{ .tag = .q, .name = element.name, .quote = true });
            return;
        }
        try builder.appendText("\u{201c}", style);
        try renderHtmlInlineChildren(allocator, builder, element, style, depth + 1);
        try builder.appendText("\u{201d}", style);
        return;
    }

    var frame = HtmlInlineFrame{
        .tag = element.tag,
        .name = element.name,
        .style = inlineHtmlStyleFromParsed(builder.ctx, element, parsed),
        .pads = element.tag == .kbd,
        .pre = parsed.pre,
    };
    if (element.tag == .a) frame.link = element.attribute("href");

    const styled = frame.style.color != null or frame.style.background != null or
        frame.style.bold != null or frame.style.italic != null or
        frame.style.underline != null or frame.style.strikethrough != null or
        frame.style.dim != null or frame.style.reverse != null or frame.pads or frame.pre or frame.link != null;
    if (!styled) {
        try renderHtmlInlineChildren(allocator, builder, element, style, depth + 1);
        return;
    }

    try builder.pushHtmlFrame(frame);
    try renderHtmlInlineChildren(allocator, builder, element, style.merge(frame.style), depth + 1);
    if (element.children.items.len > 0) try builder.popHtmlName(element.name);
}

fn renderHtmlInlineChildren(
    allocator: Allocator,
    builder: *InlineBuilder,
    element: *const html.Element,
    style: ui.Style,
    depth: usize,
) RenderError!void {
    for (element.children.items) |child| try renderHtmlInlineNode(allocator, builder, child, style, depth + 1);
}

fn htmlTextStyle(ctx: Context) ui.Style {
    return .{ .color = ctx.html_block.color orelse text_color };
}

fn countNewlines(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

/// Document-mode block metadata for one raw HTML element. The source range is
/// derived from the Markdown `.html` node position plus the newlines consumed
/// before the element in the fragment, which keeps the preview's scroll sync
/// and active-line marker attached to the real source lines.
fn htmlBlockInfo(
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    element: *const html.Element,
    kind: BlockKind,
    anchor: ?[]const u8,
    depth: usize,
) BlockInfo {
    if (ctx.mode != .document) return .{};
    const state = ctx.state orelse return .{};
    const id = state.next_block_id;
    state.next_block_id += 1;
    const node_start: usize = if (node.position) |position| position.start.line -| 1 else 0;
    const element_start = @min(element.start, raw.len);
    const element_end = @min(@max(element.end, element_start), raw.len);
    const start = node_start + countNewlines(raw[0..element_start]);
    return .{
        .id = id,
        .source_line = start,
        .source_end_line = start + countNewlines(raw[element_start..element_end]),
        .kind = kind,
        .depth = @intCast(@min(depth, std.math.maxInt(u16))),
        .anchor = anchor,
    };
}

fn attributeAlign(element: *const html.Element) ?ui.TextAlign {
    const raw = element.attribute("align") orelse return null;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(value, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(value, "left")) return .left;
    return null;
}

/// Cascades a block container's alignment, color and background into the
/// lines it produces. Align and color inherit; the nearest background wins
/// because a terminal row cannot paint nested background rectangles.
fn htmlContainerStyle(ctx: Context, element: *const html.Element) HtmlBlockStyle {
    var style = ctx.html_block;
    const parsed = parseStyleDeclarations(ctx, element);
    if (parsed.text_align) |alignment| style.text_align = alignment;
    if (parsed.color) |color| style.color = color;
    if (parsed.background) |background| style.background = background;
    if (ctx.mode == .document) {
        if (element.attribute("bgcolor")) |value| {
            if (parseColorValue(ctx, value)) |background| style.background = background;
        }
    }
    if (attributeAlign(element)) |alignment| style.text_align = alignment;
    if (element.tag == .center) style.text_align = .center;
    return style;
}

fn closeHtmlBlockFrame(state: *ParseState, name: []const u8) void {
    var index = state.html_blocks.items.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, state.html_blocks.items[index].name, name)) {
            state.html_blocks.shrinkRetainingCapacity(index);
            return;
        }
    }
}

fn htmlElementIsBlock(element: *const html.Element) bool {
    return switch (element.tag) {
        .a,
        .abbr,
        .b,
        .bdo,
        .br,
        .cite,
        .code,
        .del,
        .dfn,
        .em,
        .i,
        .img,
        .ins,
        .kbd,
        .label,
        .mark,
        .q,
        .s,
        .samp,
        .small,
        .span,
        .strike,
        .strong,
        .sub,
        .sup,
        .time,
        .tt,
        .u,
        .@"var",
        .wbr,
        .input,
        .source,
        .rt,
        .rp,
        .ruby,
        => false,
        else => true,
    };
}

/// Renders one raw HTML fragment as block content. In document mode the
/// fragment also updates the cross-fragment container stack: a `<div>` left
/// open at the end styles the Markdown blocks that follow until its `</div>`.
fn renderHtmlBlock(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    definitions: *const std.StringHashMap(Definition),
    node: *const Node,
    raw: []const u8,
    ctx: Context,
    depth: usize,
) RenderError!void {
    _ = definitions;
    if (depth > max_block_depth) return;
    const fragment = try html.parse(allocator, raw);
    var block_ctx = ctx;
    if (ctx.mode == .document) {
        if (ctx.state) |state| {
            for (fragment.stray_end) |name| closeHtmlBlockFrame(state, name);
            for (fragment.open) |element| {
                if (isDroppedHtmlTag(element.tag)) continue;
                const style = htmlContainerStyle(ctx, element);
                if (std.meta.eql(style, ctx.html_block)) continue;
                if (state.html_blocks.items.len >= max_block_depth) continue;
                try state.html_blocks.append(allocator, .{ .name = element.name, .style = style });
            }
            block_ctx.html_block = state.effectiveHtmlBlock(ctx.html_block);
        }
    }
    try renderHtmlNodes(allocator, out, fragment.roots, block_ctx, node, raw, depth + 1);
}

fn renderHtmlNodes(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    nodes: []const html.Node,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    if (depth > max_block_depth) return;
    var emitted: usize = 0;
    var paragraph_lines: std.ArrayList(Line) = .empty;
    var builder = InlineBuilder.init(allocator, ctx, &paragraph_lines);

    for (nodes) |child| switch (child) {
        .text => |text| try builder.appendHtmlText(text, htmlTextStyle(ctx)),
        .element => |element| {
            if (isDroppedHtmlTag(element.tag)) continue;
            if (htmlTagIsHidden(ctx, element)) continue;
            if (!htmlElementIsBlock(element)) {
                try renderHtmlInlineElement(allocator, &builder, element, htmlTextStyle(ctx), depth + 1);
                continue;
            }
            try flushHtmlParagraph(allocator, out, &builder, &paragraph_lines, ctx, &emitted);
            var element_lines: std.ArrayList(Line) = .empty;
            try renderHtmlBlockElement(allocator, &element_lines, element, ctx, node, raw, depth + 1);
            try appendHtmlBlockLines(allocator, out, element_lines.items, ctx, &emitted);
        },
    };
    try flushHtmlParagraph(allocator, out, &builder, &paragraph_lines, ctx, &emitted);
}

fn flushHtmlParagraph(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    builder: *InlineBuilder,
    paragraph_lines: *std.ArrayList(Line),
    ctx: Context,
    emitted: *usize,
) RenderError!void {
    if (builder.spans.items.len > 0) try builder.flush();
    if (paragraph_lines.items.len == 0) return;
    try appendHtmlBlockLines(allocator, out, paragraph_lines.items, ctx, emitted);
    paragraph_lines.clearRetainingCapacity();
}

fn appendHtmlBlockLines(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    lines: []const Line,
    ctx: Context,
    emitted: *usize,
) RenderError!void {
    if (lines.len == 0) return;
    // A nested list continues its parent item without a paragraph margin.
    const nested_list = ctx.list_item != null and lines[0].list_item != null and lines[0].list_item != ctx.list_item;
    if (emitted.* > 0 and !nested_list) try out.append(allocator, try makeLine(allocator, ctx, &.{}, 0, false, false));
    try out.appendSlice(allocator, lines);
    emitted.* += 1;
}

fn renderHtmlBlockElement(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    if (depth > max_block_depth) return;
    if (isDroppedHtmlTag(element.tag)) return;
    if (htmlTagIsHidden(ctx, element)) return;

    switch (element.tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => try renderHtmlHeading(allocator, out, element, ctx, node, raw, depth),
        .hr => {
            const block = htmlBlockInfo(ctx, node, raw, element, .thematic_break, null, depth);
            try out.append(allocator, try makeLine(allocator, ctx.withBlock(block), &.{}, 0, true, false));
        },
        .blockquote => try renderHtmlQuote(allocator, out, element, ctx, node, raw, depth),
        .pre => try renderHtmlPre(allocator, out, element, ctx, node, raw, depth),
        .ul => try renderHtmlList(allocator, out, element, false, ctx, node, raw, depth),
        .ol => try renderHtmlList(allocator, out, element, true, ctx, node, raw, depth),
        .dl => try renderHtmlDefinitionList(allocator, out, element, ctx, node, raw, depth),
        .details => try renderHtmlDetails(allocator, out, element, ctx, node, raw, depth),
        .summary => try renderHtmlSummary(allocator, out, element, ctx, node, raw, depth, false),
        .table => try renderHtmlTable(allocator, out, element, ctx, node, raw, depth),
        .img => {
            const block = htmlBlockInfo(ctx, node, raw, element, .paragraph, null, depth);
            var lines: std.ArrayList(Line) = .empty;
            var builder = InlineBuilder.init(allocator, ctx.withBlock(block), &lines);
            try appendHtmlImage(&builder, element);
            if (builder.spans.items.len > 0) try builder.flush();
            try out.appendSlice(allocator, lines.items);
        },
        .br, .col, .colgroup, .caption, .thead, .tbody, .tfoot, .tr, .td, .th, .source => {},
        else => try renderHtmlContainer(allocator, out, element, ctx, node, raw, depth),
    }
}

fn renderHtmlContainer(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    const block = htmlBlockInfo(ctx, node, raw, element, .paragraph, null, depth);
    var child_ctx = ctx.withHtmlBlock(htmlContainerStyle(ctx, element));
    if (block.id != 0) child_ctx.block = block;
    try renderHtmlNodes(allocator, out, element.children.items, child_ctx, node, raw, depth + 1);
}

fn htmlHeadingDepth(tag: html.Tag) u8 {
    return switch (tag) {
        .h1 => 1,
        .h2 => 2,
        .h3 => 3,
        .h4 => 4,
        .h5 => 5,
        else => 6,
    };
}

fn renderHtmlHeading(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    const level = htmlHeadingDepth(element.tag);
    const kind = headingKind(level);
    const anchor = element.attribute("id");
    const block = htmlBlockInfo(ctx, node, raw, element, kind, anchor, depth);
    const heading_ctx = ctx.withBlock(block).withHtmlBlock(htmlContainerStyle(ctx, element));
    var lines: std.ArrayList(Line) = .empty;
    var builder = InlineBuilder.init(allocator, heading_ctx, &lines);
    try renderHtmlInlineChildren(allocator, &builder, element, headingStyle(kind), depth + 1);
    if (builder.spans.items.len > 0) try builder.flush();
    try out.appendSlice(allocator, lines.items);
}

fn renderHtmlQuote(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    const block = htmlBlockInfo(ctx, node, raw, element, .block_quote, null, depth);
    const prefix = try std.mem.concat(allocator, u8, &.{ ctx.prefix, "│ " });
    const quote_ctx = ctx
        .withPrefix(prefix, .{ .dim = true, .color = rule_color })
        .withBlock(block)
        .withHtmlBlock(htmlContainerStyle(ctx, element));
    try renderHtmlNodes(allocator, out, element.children.items, quote_ctx, node, raw, depth + 1);
}

fn collectHtmlText(allocator: Allocator, out: *std.ArrayList(u8), element: *const html.Element) RenderError!void {
    for (element.children.items) |child| switch (child) {
        .text => |text| try out.appendSlice(allocator, text),
        .element => |inner| {
            if (isDroppedHtmlTag(inner.tag)) continue;
            try collectHtmlText(allocator, out, inner);
        },
    };
}

fn renderHtmlPre(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    var text: std.ArrayList(u8) = .empty;
    try collectHtmlText(allocator, &text, element);
    var value = text.items;
    if (std.mem.endsWith(u8, value, "\n")) value = value[0 .. value.len - 1];
    if (value.len == 0) return;
    const block = htmlBlockInfo(ctx, node, raw, element, .code_block, null, depth);
    const pre_ctx = ctx.withBlock(block).withHtmlBlock(htmlContainerStyle(ctx, element));
    var rows = std.mem.splitScalar(u8, value, '\n');
    while (rows.next()) |row| {
        const expanded = try expandTabs(allocator, std.mem.trimEnd(u8, row, "\r"));
        try appendPlainCodeLine(allocator, out, pre_ctx, expanded);
    }
}

fn checkboxMarker(element: *const html.Element) ?struct { index: usize, checked: bool } {
    for (element.children.items, 0..) |child, index| switch (child) {
        .text => |text| if (std.mem.trim(u8, text, " \t\r\n").len > 0) return null,
        .element => |inner| return if (isCheckboxInput(inner))
            .{ .index = index, .checked = inner.hasAttribute("checked") }
        else
            null,
    };
    return null;
}

fn renderHtmlList(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ordered: bool,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    const reversed = ordered and element.hasAttribute("reversed");
    const group = try List.create(allocator, ctx.list_item, ordered, reversed);
    var count: usize = 0;
    if (reversed) {
        for (element.children.items) |child| {
            if (child == .element and child.element.tag == .li and !htmlTagIsHidden(ctx, child.element)) count += 1;
        }
    }
    var counter = ui.list.Counter.init(ui.list.integer(element.attribute("start")), reversed, count);
    if (ordered) {
        var probe = counter;
        for (element.children.items) |child| {
            if (child != .element or child.element.tag != .li or htmlTagIsHidden(ctx, child.element)) continue;
            const ordinal = probe.next(ui.list.integer(child.element.attribute("value")));
            group.gutter = @max(group.gutter, std.fmt.count("{d}. ", .{ordinal}));
        }
    }
    var emitted: usize = 0;
    for (element.children.items) |child| {
        const item = switch (child) {
            .element => |inner| inner,
            .text => continue,
        };
        if (htmlTagIsHidden(ctx, item)) continue;
        if (item.tag != .li) {
            var extra: std.ArrayList(Line) = .empty;
            try renderHtmlBlockElement(allocator, &extra, item, ctx, node, raw, depth + 1);
            try appendHtmlBlockLines(allocator, out, extra.items, ctx, &emitted);
            continue;
        }
        const checkbox = checkboxMarker(item);
        // Only whitespace can precede the first checkbox in a list item.
        const nodes = if (checkbox) |input| item.children.items[input.index + 1 ..] else item.children.items;

        const item_block = htmlBlockInfo(ctx, node, raw, item, .list_item, null, depth);
        const number = if (ordered) counter.next(ui.list.integer(item.attribute("value"))) else null;
        const item_ctx = try group.itemContext(allocator, ctx.withBlock(item_block).withHtmlBlock(htmlContainerStyle(ctx, item)), number);
        var item_lines: std.ArrayList(Line) = .empty;
        try renderHtmlNodes(allocator, &item_lines, nodes, item_ctx, node, raw, depth + 1);

        const checked = if (checkbox) |input| input.checked else null;
        const first_is_list = item_lines.items.len > 0 and item_lines.items[0].list_item != item_ctx.list_item;
        try appendListItem(allocator, out, item_ctx, item_lines.items, checked, first_is_list);
        emitted += 1;
    }
}

fn renderHtmlDefinitionList(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    var emitted: usize = 0;
    for (element.children.items) |child| {
        const item = switch (child) {
            .element => |inner| inner,
            .text => continue,
        };
        switch (item.tag) {
            .dt => {
                const block = htmlBlockInfo(ctx, node, raw, item, .paragraph, null, depth);
                var lines: std.ArrayList(Line) = .empty;
                var builder = InlineBuilder.init(allocator, ctx.withBlock(block), &lines);
                try renderHtmlInlineChildren(allocator, &builder, item, .{ .bold = true, .color = text_color }, depth + 1);
                if (builder.spans.items.len > 0) try builder.flush();
                if (emitted > 0 and lines.items.len > 0) {
                    try out.append(allocator, try makeLine(allocator, ctx, &.{}, 0, false, false));
                }
                try out.appendSlice(allocator, lines.items);
                emitted += 1;
            },
            .dd => {
                const block = htmlBlockInfo(ctx, node, raw, item, .paragraph, null, depth);
                const prefix = try std.mem.concat(allocator, u8, &.{ ctx.prefix, "  " });
                const dd_ctx = ctx.withPrefix(prefix, .{}).withBlock(block);
                var lines: std.ArrayList(Line) = .empty;
                try renderHtmlNodes(allocator, &lines, item.children.items, dd_ctx, node, raw, depth + 1);
                try out.appendSlice(allocator, lines.items);
                emitted += 1;
            },
            else => {
                var lines: std.ArrayList(Line) = .empty;
                try renderHtmlBlockElement(allocator, &lines, item, ctx, node, raw, depth + 1);
                try out.appendSlice(allocator, lines.items);
            },
        }
    }
}

fn renderHtmlSummary(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
    marker: bool,
) RenderError!void {
    const block = htmlBlockInfo(ctx, node, raw, element, .paragraph, null, depth);
    var lines: std.ArrayList(Line) = .empty;
    var builder = InlineBuilder.init(allocator, ctx.withBlock(block), &lines);
    if (marker) try builder.appendText("▾ ", .{ .bold = true, .color = text_color });
    try renderHtmlInlineChildren(allocator, &builder, element, .{ .bold = true, .color = text_color }, depth + 1);
    if (builder.spans.items.len > 0) try builder.flush();
    try out.appendSlice(allocator, lines.items);
}

fn renderHtmlDetails(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    var emitted: usize = 0;
    var body: std.ArrayList(html.Node) = .empty;
    for (element.children.items) |child| switch (child) {
        .text => |text| if (std.mem.trim(u8, text, " \t\r\n").len > 0) try body.append(allocator, child),
        .element => |inner| {
            if (inner.tag == .summary) {
                var lines: std.ArrayList(Line) = .empty;
                try renderHtmlSummary(allocator, &lines, inner, ctx, node, raw, depth + 1, true);
                try appendHtmlBlockLines(allocator, out, lines.items, ctx, &emitted);
            } else {
                try body.append(allocator, child);
            }
        },
    };
    if (body.items.len == 0) return;
    var body_lines: std.ArrayList(Line) = .empty;
    try renderHtmlNodes(allocator, &body_lines, body.items, ctx, node, raw, depth + 1);
    try appendHtmlBlockLines(allocator, out, body_lines.items, ctx, &emitted);
}

const HtmlTableBuilder = struct {
    allocator: Allocator,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
    rows: std.array_list.Managed([]const []const Span),
    row_blocks: std.array_list.Managed(BlockInfo),
    alignments: std.array_list.Managed(Align),
    header_rows: usize = 0,
    body_started: bool = false,

    fn allHeaderCells(row: *const html.Element) bool {
        var found = false;
        for (row.children.items) |child| switch (child) {
            .element => |cell| switch (cell.tag) {
                .th => found = true,
                .td => return false,
                else => {},
            },
            .text => {},
        };
        return found;
    }

    fn addRow(self: *HtmlTableBuilder, row: *const html.Element, in_header: bool) !void {
        var cells = std.array_list.Managed([]const Span).init(self.allocator);
        var column: usize = 0;
        for (row.children.items) |child| switch (child) {
            .element => |cell| switch (cell.tag) {
                .td, .th => {
                    const parsed = parseStyleDeclarations(self.ctx, cell);
                    const alignment = attributeAlign(cell) orelse parsed.text_align orelse .left;
                    while (self.alignments.items.len <= column) try self.alignments.append(.none);
                    if (self.alignments.items[column] == .none) {
                        self.alignments.items[column] = switch (alignment) {
                            .center => .center,
                            .right => .right,
                            else => .none,
                        };
                    }
                    var scratch: std.ArrayList(Line) = .empty;
                    var builder = InlineBuilder.init(self.allocator, self.ctx, &scratch);
                    builder.replace_newline = true;
                    try renderHtmlInlineChildren(self.allocator, &builder, cell, htmlTextStyle(self.ctx), self.depth + 1);
                    try cells.append(try builder.takeSpans());
                    column += 1;
                },
                else => {},
            },
            .text => {},
        };
        if (cells.items.len == 0) return;
        const header = in_header or HtmlTableBuilder.allHeaderCells(row);
        if (header and !self.body_started) {
            self.header_rows += 1;
        } else {
            self.body_started = true;
        }
        try self.rows.append(try cells.toOwnedSlice());
        try self.row_blocks.append(htmlBlockInfo(self.ctx, self.node, self.raw, row, .table_row, null, self.depth + 1));
    }

    fn addRows(self: *HtmlTableBuilder, parent: *const html.Element, in_header: bool) !void {
        for (parent.children.items) |child| switch (child) {
            .element => |inner| switch (inner.tag) {
                .tr => try self.addRow(inner, in_header),
                .thead => try self.addRows(inner, true),
                .tbody, .tfoot => try self.addRows(inner, in_header),
                else => {},
            },
            .text => {},
        };
    }
};

fn renderHtmlTable(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    element: *const html.Element,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
) RenderError!void {
    var caption: ?*html.Element = null;
    for (element.children.items) |child| switch (child) {
        .element => |inner| if (inner.tag == .caption) {
            caption = inner;
            break;
        },
        .text => {},
    };

    if (caption) |cap| {
        const block = htmlBlockInfo(ctx, node, raw, cap, .table, null, depth);
        var lines: std.ArrayList(Line) = .empty;
        var caption_style = ctx.html_block;
        caption_style.text_align = .center;
        var builder = InlineBuilder.init(allocator, ctx.withBlock(block).withHtmlBlock(caption_style), &lines);
        try renderHtmlInlineChildren(allocator, &builder, cap, .{ .dim = true, .color = text_color }, depth + 1);
        if (builder.spans.items.len > 0) try builder.flush();
        try out.appendSlice(allocator, lines.items);
    }

    var table_builder = HtmlTableBuilder{
        .allocator = allocator,
        .ctx = ctx,
        .node = node,
        .raw = raw,
        .depth = depth,
        .rows = std.array_list.Managed([]const []const Span).init(allocator),
        .row_blocks = std.array_list.Managed(BlockInfo).init(allocator),
        .alignments = std.array_list.Managed(Align).init(allocator),
    };
    for (element.children.items) |child| switch (child) {
        .element => |inner| switch (inner.tag) {
            .thead => try table_builder.addRows(inner, true),
            .tbody, .tfoot => try table_builder.addRows(inner, false),
            .tr => try table_builder.addRow(inner, false),
            .caption, .col, .colgroup => {},
            else => {},
        },
        .text => {},
    };
    if (table_builder.rows.items.len == 0) return;

    const table_block = htmlBlockInfo(ctx, node, raw, element, .table, null, depth);
    const header_block = if (table_builder.header_rows > 0 and table_builder.row_blocks.items.len > 0)
        table_builder.row_blocks.items[0]
    else
        table_block;
    const table = Table{
        .header_rows = table_builder.header_rows,
        .background = ctx.html_block.background,
        .alignments = try table_builder.alignments.toOwnedSlice(),
        .rows = try table_builder.rows.toOwnedSlice(),
        .row_blocks = try table_builder.row_blocks.toOwnedSlice(),
        .table_block = table_block,
        .header_block = header_block,
        .prefix = ctx.prefix,
        .prefix_style = ctx.prefix_style,
    };
    const widths = try resolveTableWidths(allocator, table, 0);
    try appendTableLines(allocator, out, table, widths);
    if (ctx.state) |state| try state.tables.append(allocator, table);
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
                try builder.appendImage(.{ .url = image.url, .alt = image.alt, .title = image.title });
            } else if (image.alt.len > 0) {
                try builder.appendText(image.alt, .{ .dim = true, .color = text_color });
            }
        },
        .image_reference => |image| {
            if (isDocument(builder.ctx)) {
                if (definitions.get(image.identifier)) |definition| {
                    try builder.appendImage(.{ .url = definition.url, .alt = image.alt, .title = definition.title });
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
        .html => |raw| try renderHtmlInlineFragment(allocator, builder, raw, style, depth + 1),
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

/// Use the painter's cell widths for wrapping, link hits and indentation.
/// The editor's approximate emoji ranges count both checkbox glyphs twice.
pub const textWidth = ui.text.width;

/// Byte offset of the largest prefix of `text` that fits in `width` cells.
pub fn splitAtWidth(text: []const u8, width: usize) usize {
    var iterator = GraphemeIterator.init(text);
    var cells: usize = 0;
    while (!iterator.eol()) {
        const start = iterator.offset;
        if (iterator.nextGraphemeLength() == 0) return start;
        cells += textWidth(text[start..iterator.offset]);
        if (cells > width) return start;
    }
    return iterator.offset;
}

const Token = struct {
    span: Span,
    width: usize,
    is_space: bool,
};

pub fn wrapLine(allocator: Allocator, line: Line, width: usize) ![]const []const Span {
    return wrapLineWithJoins(allocator, line, width, null);
}

/// Exposes the discarded soft-wrap separators to native text selection
/// without changing the renderer's row geometry.
pub fn wrapLineWithJoins(allocator: Allocator, line: Line, width: usize, joins: ?*std.ArrayList(ui.text_selection.Join)) ![]const []const Span {
    var join: ui.text_selection.Join = .newline;
    // Keep generated list prefixes out of whitespace collapsing and word
    // wrapping, just as the inline image path does for its outside marker.
    const prefix_count = if (line.list_item != null) line.continuation.len else 0;
    const limit = @max(if (prefix_count > 0) width -| line.indent else width, 1);
    const continuation_limit = if (prefix_count > 0) limit else @max(width -| line.indent, 1);
    var rows = std.array_list.Managed([]const Span).init(allocator);
    var row: std.ArrayList(Span) = .empty;
    try row.appendSlice(allocator, line.spans[0..prefix_count]);
    var row_width: usize = 0;

    var tokens = std.array_list.Managed(Token).init(allocator);
    for (line.spans[prefix_count..]) |span| try tokenize(&tokens, span);
    if (tokens.items.len == 0) {
        try rows.append(try row.toOwnedSlice(allocator));
        if (joins) |list| try list.append(allocator, join);
        return try rows.toOwnedSlice();
    }

    var index: usize = 0;
    while (index < tokens.items.len) : (index += 1) {
        const token = tokens.items[index];
        const active_limit = if (rows.items.len == 0) limit else continuation_limit;

        if (token.is_space) {
            if (row_width == 0) {
                // Keep indentation at the start of a row (code blocks rely on
                // it), but do not start a wrapped prose row with a space.
                if (token.span.is_code) {
                    try row.append(allocator, token.span);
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
            try row.append(allocator, token.span);
            row_width += token.width;
            continue;
        }

        if (token.width <= active_limit -| row_width) {
            try row.append(allocator, token.span);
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
        const split_limit = if (rows.items.len == 0) limit else continuation_limit;
        var remaining = token.span.text;
        while (remaining.len > 0) {
            const split = splitAtWidth(remaining, split_limit);
            if (split == 0) break;
            var part = token.span;
            part.text = remaining[0..split];
            try row.append(allocator, part);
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
        var part = span;
        part.text = text[start..index];
        // Displayable images use the preview's atomic layout. This path
        // wraps only their fallback text.
        part.image = null;
        try tokens.append(.{
            .span = part,
            .width = textWidth(part.text),
            .is_space = space,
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

fn findSpan(content: *const Content, needle: []const u8) ?Span {
    for (content.lines) |line| {
        for (line.spans) |span| {
            if (std.mem.indexOf(u8, span.text, needle) != null) return span;
        }
    }
    return null;
}

fn lineText(allocator: Allocator, line: Line) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (line.spans) |span| try text.appendSlice(allocator, span.text);
    return text.toOwnedSlice(allocator);
}

const TestColorResolver = struct {
    fn get(context: *anyopaque, id: []const u8) ?ui.Color {
        _ = context;
        if (std.mem.eql(u8, id, "keybindingLabel.background")) return .{ .r = 1, .g = 2, .b = 3 };
        if (std.mem.eql(u8, id, "keybindingLabel.foreground")) return .{ .r = 240, .g = 240, .b = 240 };
        if (std.mem.eql(u8, id, "editor.foreground")) return .{ .r = 9, .g = 8, .b = 7 };
        return null;
    }
};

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

    try testing.expect(findTextLine(testing.allocator, &content, "  ◦ nested") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "• one") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "☑ done") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "☐ todo") != null);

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
    // Raw block HTML renders its text (previously dropped).
    try testing.expect(findLine(&content, "block html") != null);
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

    try std.testing.expectEqual(ui.TextAlign.center, findLine(&content, "logo").?.text_align);
    try std.testing.expectEqual(ui.TextAlign.left, findLine(&content, "left").?.text_align);
}

test "markdown: inline HTML tags render their text styles" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "plain <b>bold</b> <i>italic</i> <code>code</code> <del>gone</del> <u>under</u> " ++
        "<mark>marked</mark> <small>small</small> <q>quote</q> <kbd>Ctrl</kbd> end");
    defer content.deinit();

    try testing.expect(findSpan(&content, "bold").?.style.bold orelse false);
    try testing.expect(findSpan(&content, "italic").?.style.italic orelse false);
    try testing.expectEqualStrings("code", findSpan(&content, "code").?.text);
    try testing.expect(findSpan(&content, "gone").?.style.strikethrough orelse false);
    try testing.expect(findSpan(&content, "under").?.style.underline orelse false);
    try testing.expect(findSpan(&content, "marked").?.style.background != null);
    try testing.expect(findSpan(&content, "small").?.style.dim orelse false);

    const quote_line = try lineText(testing.allocator, findLine(&content, "quote").?);
    defer testing.allocator.free(quote_line);
    try testing.expect(std.mem.indexOf(u8, quote_line, "“quote”") != null);
    try testing.expect(findSpan(&content, "Ctrl").?.style.background != null);
}

test "markdown: inline HTML links and images" {
    const testing = std.testing;
    var hover = try parse(testing.allocator, std.testing.io, "<a href=\"https://example.com/a\">site</a> <img src=\"x.png\" alt=\"pic\">");
    defer hover.deinit();
    const link = findSpan(&hover, "site").?;
    try testing.expectEqualStrings("https://example.com/a", link.link.?);
    try testing.expect(link.style.underline orelse false);
    try testing.expect(findSpan(&hover, "pic").?.style.dim orelse false);

    var document = try parseDocument(testing.allocator, std.testing.io, "before <img src=\"images/logo.jpg\" alt=\"logo\"> after", .{});
    defer document.deinit();
    const image = findSpan(&document, "logo").?.image orelse return error.MissingImage;
    try testing.expectEqualStrings("images/logo.jpg", image.url);
}

test "markdown: span style colors and resolved theme variables" {
    const testing = std.testing;
    var marker: u8 = 0;
    var content = try parseWithOptions(testing.allocator, std.testing.io, "<span style=\"color:#ff0000\">red</span> " ++
        "<span style=\"background-color:var(--vscode-editor-foreground)\">themed</span>", .{ .theme_color = .{ .context = &marker, .get = TestColorResolver.get } });
    defer content.deinit();

    try testing.expectEqual(ui.Color{ .r = 255, .g = 0, .b = 0 }, findSpan(&content, "red").?.style.color.?);
    try testing.expectEqual(ui.Color{ .r = 9, .g = 8, .b = 7 }, findSpan(&content, "themed").?.style.background.?);
}

test "markdown: hover drops non-span style attributes" {
    const testing = std.testing;
    const source = try std.fmt.allocPrint(testing.allocator, "<div style=\"color:#ff0000;background-color:#00ff00\">block</div>", .{});
    defer testing.allocator.free(source);

    var hover = try parse(testing.allocator, std.testing.io, source);
    defer hover.deinit();
    const hover_span = findSpan(&hover, "block").?;
    try testing.expectEqual(ui.Color{ .r = 204, .g = 204, .b = 204 }, hover_span.style.color.?);
    try testing.expect(hover_span.style.background == null);

    var document = try parseDocument(testing.allocator, std.testing.io, source, .{});
    defer document.deinit();
    try testing.expectEqual(ui.Color{ .r = 255, .g = 0, .b = 0 }, findSpan(&document, "block").?.style.color.?);
    try testing.expectEqual(ui.Color{ .r = 0, .g = 255, .b = 0 }, findLine(&document, "block").?.background.?);
}

test "markdown: kbd uses keybinding label theme colors" {
    const testing = std.testing;
    var marker: u8 = 0;
    var content = try parseWithOptions(testing.allocator, std.testing.io, "press <kbd>Ctrl</kbd> now", .{ .theme_color = .{ .context = &marker, .get = TestColorResolver.get } });
    defer content.deinit();
    const span = findSpan(&content, "Ctrl").?;
    try testing.expectEqual(ui.Color{ .r = 1, .g = 2, .b = 3 }, span.style.background.?);
    try testing.expectEqual(ui.Color{ .r = 240, .g = 240, .b = 240 }, span.style.color.?);
}

test "markdown: block HTML paragraphs, headings and rules" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, std.testing.io, "<div>\n<p>First paragraph</p>\n<h2 id=\"sec\">Section</h2>\n<hr>\n</div>", .{});
    defer content.deinit();

    try testing.expect(findLine(&content, "First paragraph") != null);
    const heading = findLine(&content, "Section").?;
    try testing.expectEqual(BlockKind.heading2, heading.block.kind);
    try testing.expectEqualStrings("sec", heading.block.anchor.?);
    var saw_rule = false;
    for (content.lines) |line| {
        if (line.rule) saw_rule = true;
    }
    try testing.expect(saw_rule);
}

test "markdown: block HTML lists and pre preserve layout" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, std.testing.io, "<ul><li>one</li><li>two<ul><li>nested</li></ul></li></ul>\n" ++
        "<ol start=\"3\"><li>three</li></ol>\n" ++
        "<pre>line 1\n  line 2</pre>", .{});
    defer content.deinit();

    const one = try lineText(testing.allocator, findLine(&content, "one").?);
    defer testing.allocator.free(one);
    try testing.expect(std.mem.indexOf(u8, one, "• one") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "  ◦ nested") != null);
    const three = try lineText(testing.allocator, findLine(&content, "three").?);
    defer testing.allocator.free(three);
    try testing.expect(std.mem.indexOf(u8, three, "3. three") != null);
    const code = try lineText(testing.allocator, findLine(&content, "line 2").?);
    defer testing.allocator.free(code);
    try testing.expect(std.mem.indexOf(u8, code, "    line 2") != null);
}

test "markdown: block HTML alignment and background" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, std.testing.io, "<div align=\"center\"><p>centered</p></div>\n" ++
        "<div style=\"background-color:#112233\"><p>shaded</p></div>\n" ++
        "<p align=\"right\">right</p>", .{});
    defer content.deinit();

    try testing.expectEqual(ui.TextAlign.center, findLine(&content, "centered").?.text_align);
    try testing.expectEqual(ui.Color{ .r = 0x11, .g = 0x22, .b = 0x33 }, findLine(&content, "shaded").?.background.?);
    try testing.expectEqual(ui.TextAlign.right, findLine(&content, "right").?.text_align);

    var hover = try parse(testing.allocator, std.testing.io, "<div style=\"background-color:#112233\"><p>shaded</p></div>");
    defer hover.deinit();
    try testing.expect(findLine(&hover, "shaded").?.background == null);

    var table_content = try parseDocument(testing.allocator, std.testing.io, "<div style=\"background-color:#112233\"><table><tr><td>cell</td></tr></table></div>", .{});
    defer table_content.deinit();
    try testing.expectEqual(ui.Color{ .r = 0x11, .g = 0x22, .b = 0x33 }, table_content.tables[0].background.?);
    try testing.expectEqual(ui.Color{ .r = 0x11, .g = 0x22, .b = 0x33 }, findLine(&table_content, "cell").?.background.?);
}

test "markdown: html whitespace collapsing and entities" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<p>hello\n   world &amp; <b>bold</b></p>");
    defer content.deinit();
    try testing.expectEqual(@as(usize, 1), content.lines.len);
    const text = try lineText(testing.allocator, content.lines[0]);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("hello world & bold", text);
}

test "markdown: raw script and style content is dropped" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<script>alert(1)</script><style>.x{color:red}</style><p>visible</p>");
    defer content.deinit();
    try testing.expect(findLine(&content, "alert") == null);
    try testing.expect(findLine(&content, "color") == null);
    try testing.expect(findLine(&content, "visible") != null);
}

test "markdown: hidden inline HTML drops its content" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, testing.io, "<p>before <span style=\"display:none\">secret</span> after</p>", .{});
    defer content.deinit();
    try testing.expect(findLine(&content, "secret") == null);
    try testing.expect(findLine(&content, "before") != null);
    try testing.expect(findLine(&content, "after") != null);
}

test "markdown: unknown tags keep their children" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<section><custom-tag>kept</custom-tag></section>");
    defer content.deinit();
    try testing.expect(findLine(&content, "kept") != null);
}

test "markdown: details expands its content" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<details><summary>More</summary><p>hidden text</p></details>");
    defer content.deinit();
    try testing.expect(findLine(&content, "More") != null);
    try testing.expect(findLine(&content, "hidden text") != null);
}

test "markdown: html checkbox list item" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<ul><li><input type=\"checkbox\" checked> done</li></ul>");
    defer content.deinit();
    const line = findLine(&content, "done").?;
    try testing.expectEqual(true, line.spans[0].checkbox.?);
    const text = try lineText(testing.allocator, line);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "☑ done") != null);
    try testing.expect(std.mem.indexOf(u8, text, "•") == null);
}

test "markdown: only HTML checkbox inputs become disabled controls" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io,
        \\text: <input type="text">
        \\checkbox:<input type="checkbox">
        \\literal: `[x]` ☑
    );
    defer content.deinit();
    var doc = try ui.Document.init(testing.allocator, .{ .cols = 32, .rows = 3 });
    defer doc.deinit();
    var inputs: usize = 0;
    for (content.lines) |line| {
        for (line.spans) |span| {
            const node = try span.createNode(&doc);
            if (!node.isElement()) continue;
            try testing.expect(node.isCheckbox() and !node.isChecked() and node.isDisabled());
            inputs += 1;
        }
    }
    try testing.expectEqual(1, inputs);
    try testing.expect(findTextLine(testing.allocator, &content, "literal: [x] ☑") != null);
}

test "markdown: html tables render header and body" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, std.testing.io, "<table><caption>Caption</caption><thead><tr><th>Name</th><th>Value</th></tr></thead>" ++
        "<tbody><tr><td>a</td><td>1</td></tr></tbody></table>", .{});
    defer content.deinit();

    try testing.expect(findLine(&content, "Caption") != null);
    try testing.expect(findLine(&content, "Name") != null);
    try testing.expect(findLine(&content, "a") != null);
    try testing.expectEqual(@as(usize, 1), content.tables.len);
    try testing.expectEqual(@as(usize, 1), content.tables[0].header_rows);
    try testing.expect(content.lines.len > 3);
}

test "markdown: html table without a header row" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, std.testing.io, "<table><tr><td>a</td><td>b</td></tr><tr><td>c</td><td>d</td></tr></table>", .{});
    defer content.deinit();
    try testing.expectEqual(@as(usize, 1), content.tables.len);
    try testing.expectEqual(@as(usize, 0), content.tables[0].header_rows);
    try testing.expect(findLine(&content, "a") != null);
    try testing.expect(findLine(&content, "d") != null);
}

test "markdown: malformed html does not drop following blocks" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<div><b>bold <p>after</p>\n\nregular *markdown*");
    defer content.deinit();
    try testing.expect(findLine(&content, "bold") != null);
    try testing.expect(findLine(&content, "after") != null);
    try testing.expect(findLine(&content, "regular") != null);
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
    try testing.expectEqual("☑".len, splitAtWidth("☑ done", 1));
    try testing.expectEqual("☐".len, splitAtWidth("☐ todo", 1));
    try testing.expectEqual("e\u{301}".len, splitAtWidth("e\u{301}x", 1));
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
        fn lookup(_: *anyopaque, text: []const u8) ?Rendered {
            return if (std.mem.eql(u8, text, "A --> B")) .{ .text = "A → B" } else null;
        }
    };
    var document = try parseDocument(std.testing.allocator, std.testing.io, "```mermaid\nA --> B\n```\n\n```text\nA --> B\n```", .{
        .mermaid = .{ .context = undefined, .lookup = renderer.lookup },
    });
    defer document.deinit();
    try std.testing.expect(findTextLine(std.testing.allocator, &document, "A → B") != null);
    try std.testing.expect(findTextLine(std.testing.allocator, &document, "A --> B") != null);
}

test "document preview replaces a Mermaid fence with an image span" {
    const url = "data:image/png;base64,iVBORw0KGgo=";
    const renderer = struct {
        fn lookup(_: *anyopaque, text: []const u8) ?Rendered {
            return if (std.mem.eql(u8, text, "A --> B")) .{ .image = "data:image/png;base64,iVBORw0KGgo=" } else null;
        }
    };
    var document = try parseDocument(std.testing.allocator, std.testing.io, "```mermaid\nA --> B\n```\n\n```text\nA --> B\n```", .{
        .mermaid = .{ .context = undefined, .lookup = renderer.lookup },
    });
    defer document.deinit();

    var image_line: ?Line = null;
    for (document.lines) |line| {
        if (line.spans.len == 1 and line.spans[0].image != null) {
            image_line = line;
            break;
        }
    }
    const line = image_line orelse return error.TestExpectedImage;
    try std.testing.expectEqualStrings(url, line.spans[0].image.?.url);
    try std.testing.expectEqualStrings("Mermaid diagram", line.spans[0].text);
    try std.testing.expectEqual(BlockKind.code_block, line.block.kind);
    try std.testing.expectEqual(@as(?usize, 0), line.block.source_end_line);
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

test "markdown: HTML list ordinals count direct children and honor item value" {
    const testing = std.testing;
    var content = try parseDocument(testing.allocator, testing.io, "<ol reversed><li>one<li style=\"display:none\">hidden<li value=\"0\">two<li>three</ol>", .{});
    defer content.deinit();

    try testing.expect(findTextLine(testing.allocator, &content, " 3. one") != null);
    try testing.expect(findLine(&content, "hidden") == null);
    try testing.expect(findTextLine(testing.allocator, &content, " 0. two") != null);
    try testing.expect(findTextLine(testing.allocator, &content, "-1. three") != null);
}
