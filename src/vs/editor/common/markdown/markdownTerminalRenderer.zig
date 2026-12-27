//! Terminal renderer for hover and document-preview markdown.
//!
//! Hover contents are rendered with `IMarkdownRendererService`
//! (`src/vs/platform/markdown/browser/markdownRenderer.ts`), which is a
//! VS Code-owned wrapper around the vendored marked parser: it applies custom
//! renderers, converts the result to HTML, sanitizes it and inserts it into the
//! DOM. The terminal has no HTML or CSS engine, so this file parses with the
//! pinned third-party `markdown-zig` CommonMark + GFM library (`mdast`) and
//! projects the parsed blocks into the terminal DOM. The observable structure of
//! hover markdown is kept: paragraphs, headings, nested and task lists, block
//! quotes, fenced and indented code blocks, tables, thematic breaks, emphasis,
//! strikethrough, inline code and links. Fenced code blocks are tokenized with
//! the tokenizers registered by the host when the fence language is known.
//!
//! Terminal substitutions:
//!  * editor-hover links render their label and keep destinations as metadata;
//!    file and web links are actionable, and trusted Markdown command links
//!    open through the shared opener. Other consumers can retain a URL suffix
//!    when they cannot activate the destination;
//!  * hover images render their alt text; the document preview keeps the alt
//!    text as its fallback and publishes displayable images as inline `img`
//!    elements with pixel dimensions resolved at the terminal boundary;
//!  * task markers mount as disabled checkbox inputs, as in marked's
//!    Renderer.checkbox and markdownRenderer.ts. Their terminal glyphs
//!    also supply the cell width and plain text for row projections;
//!  * list and item nodes group projected rows with display: contents.
//!    The UI list counters and markers are included in row text so that
//!    offscreen wrapping, copy and hit testing use the same columns;
//!  * document previews group the visible rows of a code block in one
//!    pre > code pair. Each virtual line inside code is a positioned span;
//!  * UI table boxes lay out the columns and paint the grid. Cells wrap at
//!    browser break opportunities, and a word that cannot fit ends in the
//!    shared text-overflow marker. The hover caps columns because it does not
//!    know its width; the preview re-lays every table at the pane width from
//!    the columns' min-content/max-content widths;
//!  * raw HTML is parsed by the sibling `html.zig` and mapped onto the same
//!    DOM projection. Inline tags retain their text styles, block tags
//!    reuse the block primitives (headings, quotes, lists, preformatted text,
//!    tables), `<kbd>` uses the keybinding-label colors, and the hover keeps
//!    `domSanitize`'s span-only `style` rule. Unknown tags keep their children;
//!    `script`/`style`/`template` content is dropped. There is no CSS engine,
//!    selector matching or `<style>` application. The UI measures keycap
//!    padding and generates quotes at the ends of split inline boxes.
//!    Virtual disclosures retain their parsed body. Closed ancestors remove
//!    rows from layout, selection, link hits and source synchronization;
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
pub const Align = markdown.node.Align;

const tab_width: usize = 4;
const text_color = ui.Color{ .r = 204, .g = 204, .b = 204 };
const code_color = ui.Color{ .r = 215, .g = 186, .b = 125 };
/// Test fixture only; production code resolves `textCodeBlock.background` from
/// the active theme (see `ParseOptions.code_background`).
const test_code_background = ui.Color{ .r = 30, .g = 30, .b = 30 };
const code_block_color = ui.Color{ .r = 212, .g = 212, .b = 212 };
const link_color = ui.Color{ .r = 55, .g = 148, .b = 255 };
const heading_color = ui.Color{ .r = 235, .g = 235, .b = 235 };
pub const rule_color = ui.Color{ .r = 90, .g = 90, .b = 90 };

/// Nesting guards. `markdown-zig` already bounds block nesting at 512; the
/// renderer caps its own recursion so a hostile document cannot exhaust the
/// terminal stack while painting.
const max_block_depth: usize = 64;
const max_inline_depth: usize = 64;

/// Natural size limits for a hover. A document instead fits its pane.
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
    /// True for a Mermaid fence rendered as a diagram. The preview uses this
    /// to center the diagram and enable its zoom controls, rather than showing
    /// the generic Markdown image behavior.
    mermaid: bool = false,
    /// Original Mermaid fence source, retained for the webview context menu's
    /// `mermaidSource` value. Null for ordinary Markdown images.
    source: ?[]const u8 = null,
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

/// Edges belong to a single inline box, even when its contents have
/// several text styles or the box is split over multiple visible rows.
pub const InlineContainer = struct {
    parent: ?*const InlineContainer,
    tag: ui.dom.Tag,
    background: ?ui.Color,
};

/// Compact paint-only subset of `ui.Style` stored on every `Span`.
/// `ui.Style` is 360 bytes; `SpanStyle` is 16 bytes and covers every visual
/// attribute Markdown spans emit, converting to `ui.Style` only when mounted.
pub const SpanStyle = struct {
    color: ?ui.Color = null,
    background: ?ui.Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,

    pub fn merge(self: SpanStyle, other: SpanStyle) SpanStyle {
        return .{
            .color = other.color orelse self.color,
            .background = other.background orelse self.background,
            .bold = other.bold orelse self.bold,
            .italic = other.italic orelse self.italic,
            .underline = other.underline orelse self.underline,
            .strikethrough = other.strikethrough orelse self.strikethrough,
            .dim = other.dim orelse self.dim,
            .reverse = other.reverse orelse self.reverse,
        };
    }

    pub fn toUiStyle(self: SpanStyle) ui.Style {
        return .{
            .color = self.color,
            .background = self.background,
            .bold = self.bold,
            .italic = self.italic,
            .underline = self.underline,
            .strikethrough = self.strikethrough,
            .dim = self.dim,
            .reverse = self.reverse,
        };
    }
};

pub const Span = struct {
    container: ?*const InlineContainer = null,
    text: []const u8,
    style: SpanStyle = .{},
    /// Fenced/indented code. Wrapping keeps leading spaces for code spans even
    /// when the theme leaves their background transparent.
    is_code: bool = false,
    /// Index in the measured table row. Only cell contents have a column.
    column: ?usize = null,
    tag: ?ui.dom.Tag = null,
    role: enum { text, marker, indent, quote, padding_start, padding_end, opening_quote, closing_quote, disclosure, break_ } = .text,
    /// Destination metadata for document and interactive hover links.
    link: ?[]const u8 = null,
    /// Present on document-mode image spans. Stored out-of-line in the content
    /// arena so non-image spans do not pay for `Image` (80 bytes).
    image: ?*const Image = null,
    /// Only parsed task markers and HTML checkbox inputs carry this state.
    checkbox: ?bool = null,

    pub fn inlineLeaf(self: Span, prose: ui.TextStyle) ui.text_layout.Leaf {
        return switch (self.role) {
            .padding_start, .padding_end => .{ .edge = .{
                .padding = ui.LayoutUnit.fromUsize(self.text.len),
                .side = if (self.role == .padding_start) .start else .end,
            } },
            else => .{ .text = .{
                .data = self.text,
                .text_style = if (self.is_code) .{ .white_space = .pre_wrap, .overflow_wrap = .break_word } else prose,
            } },
        };
    }

    fn checkboxInput(checked: bool, style: SpanStyle) Span {
        const glyphs = ui.Checkbox.plain_theme;
        return .{ .text = if (checked) glyphs.checked else glyphs.unchecked, .style = style, .checkbox = checked };
    }

    /// The DOM control's glyph pair for this span. A checkbox span carries
    /// its resolved display glyph in `.text`; the other state keeps the plain
    /// text fallback because task inputs are static and disabled.
    pub fn checkboxTheme(self: Span) ui.Checkbox.Theme {
        var glyphs = ui.Checkbox.plain_theme;
        if (self.checkbox orelse false) glyphs.checked = self.text else glyphs.unchecked = self.text;
        return glyphs;
    }

    pub fn createNode(self: Span, doc: *ui.Document) !*ui.Node {
        const node = try self.createContent(doc);
        if (self.link) |href| {
            const anchor = try doc.createElement(.a);
            try anchor.setAttribute("href", href);
            try anchor.setStyle(.{ .pointer = .pointer });
            _ = try anchor.appendChild(node);
            return anchor;
        }
        return node;
    }

    pub fn createContent(self: Span, doc: *ui.Document) !*ui.Node {
        if (self.role == .break_) return doc.createElement(.br);
        if (self.checkbox) |checked| {
            return ui.Checkbox.createDetached(doc, .{
                .checked = checked,
                .disabled = true,
                .theme = self.checkboxTheme(),
                .style = self.style.toUiStyle().merge(.{ .display = .inline_, .user_select = .none, .pointer = .default }),
            });
        }
        const text = try doc.createText(self.text);
        try text.setStyle(self.style.toUiStyle());
        var node = text;
        if (self.tag) |tag| {
            const inline_node = try doc.createElement(tag);
            _ = try inline_node.appendChild(node);
            node = inline_node;
        }
        return node;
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
    /// A Mermaid fence replaced by a rendered diagram image. It retains the
    /// source range for scroll sync but is not laid out as a code block.
    mermaid,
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
            const list = try root.ownerDocument().createElement(if (item.list.ordered) .ol else .ul);
            try list.setStyle(.{ .display = .contents });
            if (item.ordinal) |number| try setNumber(list, "start", number);
            if (item.list.reversed) try list.setAttribute("reversed", "");
            break :blk try parent.appendChild(list);
        };
        const li = try root.ownerDocument().createElement(.li);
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

/// One DOM builder for all Markdown views. The visible slice may start in
/// the middle of a table, list or disclosure. Group wrappers have no box;
/// the visible row and its cells are laid out and painted by the UI.
pub const Dom = struct {
    lists: ListDom = .{},
    group: ?*ui.Node = null,
    table: ?*ui.Node = null,
    section: ?*ui.Node = null,
    details: ?*Details = null,
    disclosure: ?*ui.Node = null,
    summary: ?*ui.Node = null,
    anchor_block: ?u32 = null,
    on_toggle: ?Toggle = null,

    pub const Toggle = struct {
        context: *anyopaque,
        changed: *const fn (*anyopaque) void,
    };

    const ToggleListener = struct {
        state: *Details,
        host: Toggle,

        fn handle(context: ?*anyopaque, event: *ui.UiEvent) void {
            const listener: *ToggleListener = @ptrCast(@alignCast(context orelse return));
            listener.state.open = event.target.?.getAttribute("open") != null;
            listener.host.changed(listener.host.context);
        }
    };

    fn wrapper(parent: *ui.Node, tag: ui.dom.Tag) !*ui.Node {
        const node = try parent.ownerDocument().createElement(tag);
        try node.setStyle(.{ .display = .contents });
        return parent.appendChild(node);
    }

    fn parentFor(self: *Dom, root: *ui.Node, row: anytype) !*ui.Node {
        var parent = try self.lists.parentFor(root, row.list_item);
        if (row.details) |details| {
            if (self.details != details or self.disclosure.?.parent != parent) {
                self.disclosure = try wrapper(parent, .details);
                if (details.open) try self.disclosure.?.setAttribute("open", "");
                if (self.on_toggle) |host| {
                    const listener = try root.ownerDocument().arena.allocator().create(ToggleListener);
                    listener.* = .{ .state = details, .host = host };
                    try self.disclosure.?.addEventListener(.{ .context = listener, .toggle = ToggleListener.handle });
                }
                self.details = details;
                self.summary = null;
            }
            parent = self.disclosure.?;
            if (row.tag == .summary) {
                // One semantic summary may occupy several independently
                // positioned rows, even when the first row is offscreen.
                if (self.summary == null) self.summary = try wrapper(parent, .summary);
                parent = self.summary.?;
            }
        } else self.details = null;
        if (row.tag == .dt or row.tag == .dd) {
            if (self.group == null or self.group.?.parent != parent) self.group = try wrapper(parent, .dl);
            parent = self.group.?;
        } else self.group = null;
        if (row.table_row) |fragment| {
            if (self.table == null or self.table.?.parent != parent or fragment.kind == .top) {
                self.table = try wrapper(parent, .table);
                self.section = null;
            }
            parent = self.table.?;
            if (fragment.kind == .header or fragment.kind == .body) {
                const tag: ui.dom.Tag = if (fragment.kind == .header) .thead else .tbody;
                if (self.section == null or !self.section.?.isTag(tag)) self.section = try wrapper(parent, tag);
                parent = self.section.?;
            }
        } else self.table = null;
        return parent;
    }

    pub fn mount(self: *Dom, root: *ui.Node, row: anytype, spans: []const Span, geometry: ui.Style, divider: ui.Color) !Mounted {
        const parent = try self.parentFor(root, row);
        const tag: ui.dom.Tag = if (row.rule) .hr else if (row.tag == .summary) .div else row.tag;
        return self.mountRow(parent, tag, row, spans, geometry, divider);
    }

    /// Resolve the enclosing list item or disclosure once for a whole
    /// pre > code block. The pre owns the background and the row positions.
    pub fn mountCodeBlock(self: *Dom, root: *ui.Node, row: anytype, geometry: ui.Style) !*ui.Node {
        const parent = try self.parentFor(root, row);
        const pre = try root.ownerDocument().createElement(.pre);
        try pre.setStyle(geometry);
        _ = try parent.appendChild(pre);
        return wrapper(pre, .code);
    }

    pub fn mountCodeRow(self: *Dom, code: *ui.Node, row: anytype, geometry: ui.Style, divider: ui.Color) !Mounted {
        return self.mountRow(code, .span, row, row.spans, geometry, divider);
    }

    fn mountRow(self: *Dom, parent: *ui.Node, tag: ui.dom.Tag, row: anytype, spans: []const Span, geometry: ui.Style, divider: ui.Color) !Mounted {
        const doc = parent.ownerDocument();
        var prefix_len: usize = 0;
        var inset: usize = 0;
        var quotes: usize = 0;
        var summary_marker = false;
        var marker: ?ui.list.Ordinal = null;
        for (spans) |span| {
            switch (span.role) {
                .marker => if (row.list_item) |item| {
                    marker = .{ .number = item.ordinal, .depth = item.list.depth, .gutter = textWidth(span.text) };
                },
                .quote => quotes += std.mem.count(u8, span.text, ui.dom.quote_prefix),
                .indent => inset += textWidth(span.text),
                .disclosure => summary_marker = true,
                else => break,
            }
            prefix_len += 1;
        }
        const decorated = quotes > 0 or inset > 0 or marker != null;
        const outer = try doc.createElement(if (decorated) .div else tag);
        var outer_style = geometry;
        outer_style.border_color = divider;
        if (tag == .hr) outer_style.user_select = .none;
        try outer.setStyle(outer_style);
        _ = try parent.appendChild(outer);
        var body = outer;
        if (decorated) {
            if (inset != 0 and tag != .dd) {
                body = try body.appendChild(try doc.createElement(.div));
                try body.setStyle(.{ .padding = .{ .left = @floatFromInt(inset) }, .height = .{ .cells = 1 } });
            }
            if (marker) |ordinal| {
                body = try body.appendChild(try doc.createElement(.div));
                try body.setStyle(.{ .display = .list_item, .height = .{ .cells = 1 } });
                try body.setListOrdinal(ordinal);
            }
            for (0..quotes) |_| {
                body = try body.appendChild(try doc.createElement(.blockquote));
                try body.setStyle(.{ .border_color = divider, .height = .{ .cells = 1 } });
            }
            body = try body.appendChild(try doc.createElement(tag));
            try body.setStyle(.{ .height = .{ .cells = 1 }, .border_color = divider, .white_space = .pre });
        }
        if (!row.rule and self.anchor_block != row.block.id) {
            if (row.block.anchor) |anchor| {
                try body.setAttribute("id", anchor);
                self.anchor_block = row.block.id;
            }
        }
        // Absolute virtual rows route input through their logical document.
        // Normal-flow consumers use the UI's native summary default action.
        if (row.tag == .summary) {
            if (geometry.position == .absolute and self.on_toggle == null) parent.setFocusable(false);
            if (summary_marker) try body.setSummaryMarker();
        }
        if (tag == .pre) {
            try body.setStyleField(.white_space, .pre);
            body = try body.appendChild(try doc.createElement(.code));
        }
        if (row.table_row) |fragment| {
            try body.setTableRow(fragment);
            if (fragment.kind == .header or fragment.kind == .body) {
                for (0..fragment.widths.len) |column| {
                    const cell = try doc.createElement(if (fragment.kind == .header) .th else .td);
                    const alignment = if (column < row.alignments.len) row.alignments[column] else .none;
                    try cell.setStyle(.{ .white_space = .pre, .overflow = .hidden, .text_align = switch (alignment) {
                        .right => .right,
                        .center => .center,
                        else => .left,
                    } });
                    _ = try body.appendChild(cell);
                }
            }
        }
        return .{ .outer = outer, .body = body, .spans = if (row.rule) &.{} else spans[prefix_len..] };
    }
};

pub const Mounted = struct {
    outer: *ui.Node,
    body: *ui.Node,
    spans: []const Span,

    pub fn parentFor(self: Mounted, span: Span) ?*ui.Node {
        if (self.body.isTag(.tr)) {
            const index = span.column orelse return null;
            var cell = self.body.firstChild();
            for (0..index) |_| cell = (cell orelse return null).nextSibling();
            return cell;
        }
        return self.body;
    }

    pub fn markSelectable(self: Mounted, spans: []const Span, info: ui.text_selection.RowInfo) !void {
        if (self.body.tableRow()) |fragment| switch (fragment.kind) {
            .top, .middle, .bottom => return,
            else => {},
        };
        try self.outer.setSelectableTextRow(info);
        if (!self.body.isTag(.tr)) {
            for (spans) |span| {
                if (span.role != .text and span.role != .break_) break;
            } else return;
        }
        const allocator = self.outer.ownerDocument().allocator;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        for (spans) |span| try text.appendSlice(allocator, if (span.checkbox != null) " " else span.text);
        try self.outer.setProjectedText(text.items);
    }

    /// Share one q or kbd across adjacent runs. A wrap can start in
    /// the middle of a box, so reconstruct its ancestors without re-emitting
    /// their leading edge.
    pub const Inlines = struct {
        container: ?*const InlineContainer = null,
        node: ?*ui.Node = null,

        fn enter(self: *Inlines, parent: *ui.Node, container: ?*const InlineContainer, first: bool) error{ OutOfMemory, Cycle, WrongDocument }!*ui.Node {
            const target = container orelse {
                self.* = .{};
                return parent;
            };
            if (self.container == target) return self.node.?;
            const host = try self.enter(parent, target.parent, false);
            const node = try host.appendChild(try host.ownerDocument().createElement(target.tag));
            self.* = .{ .container = target, .node = node };
            if (target.tag == .q) {
                try node.setQuoteEdges(.{ .start = first, .end = false });
            } else {
                try node.setStyle(.{ .background = target.background, .padding = .{ .left = if (first) ui.dom.keycap_padding.len else 0 } });
            }
            return node;
        }

        pub fn destination(self: *Inlines, mounted: Mounted, span: Span) !?*ui.Node {
            const parent = mounted.parentFor(span) orelse return null;
            const first = span.role == .opening_quote or span.role == .padding_start;
            const node = try self.enter(parent, span.container, first);
            if (first) return null;
            if (span.role == .closing_quote or span.role == .padding_end) {
                const container = span.container orelse return null;
                if (container.tag == .q) {
                    try node.setQuoteEdges(.{ .start = node.quoteEdges().start });
                } else {
                    var padding = node.style().padding.?;
                    padding.right = ui.dom.keycap_padding.len;
                    try node.setStyleField(.padding, padding);
                }
                self.container = container.parent;
                self.node = node.parent;
                return null;
            }
            return node;
        }
    };

    pub fn append(self: Mounted) !void {
        var inlines: Inlines = .{};
        for (self.spans) |span| {
            const parent = try inlines.destination(self, span) orelse continue;
            _ = try parent.appendChild(try span.createNode(parent.ownerDocument()));
        }
    }
};

pub const Line = struct {
    table_row: ?ui.dom.TableRow = null,
    alignments: []const Align = &.{},
    tag: ui.dom.Tag = .div,
    details: ?*Details = null,
    spans: []Span = &.{},
    list_item: ?*const ListItem = null,
    /// Prefix spans repeated on wrapped continuation rows (block-quote bars,
    /// list indentation). Empty for unindented prose.
    continuation: []Span = &.{},
    /// Cells kept for the continuation of a wrapped line. For a rule line this
    /// is the width of the prefix before the horizontal rule.
    indent: usize = 0,
    /// A horizontal rule occupies one row in the scroll map.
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

    /// A click can change the disclosure marker without reparsing the text.
    pub fn appendPrefix(self: Line, allocator: Allocator, row: *std.ArrayList(Span)) !void {
        for (self.spans[0..@min(self.continuation.len, self.spans.len)]) |item| {
            var span = item;
            if (span.role == .disclosure) span.text = ui.dom.disclosure(self.details.?.open);
            try row.append(allocator, span);
        }
    }

    pub fn visible(self: Line) bool {
        var ancestor = if (self.tag == .summary and self.details != null) self.details.?.parent else self.details;
        while (ancestor) |details| : (ancestor = details.parent) {
            if (!details.open) return false;
        }
        return true;
    }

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

    pub const SavedDisclosure = struct {
        label: []u8,
        initially_open: bool,
        open: bool,
    };

    pub const SavedDisclosures = struct {
        items: std.ArrayList(SavedDisclosure) = .empty,

        pub fn deinit(self: *SavedDisclosures, allocator: Allocator) void {
            for (self.items.items) |entry| allocator.free(entry.label);
            self.items.deinit(allocator);
        }
    };

    /// Captures disclosure toggle states into a compact standalone snapshot so
    /// the caller can release the old `Content` before parsing its replacement.
    pub fn captureDisclosures(self: *const Content, allocator: Allocator) !SavedDisclosures {
        var saved: SavedDisclosures = .{};
        errdefer saved.deinit(allocator);
        for (self.lines) |line| {
            if (line.tag != .summary) continue;
            const details = line.details orelse continue;
            try saved.items.append(allocator, .{
                .label = try allocator.dupe(u8, details.label),
                .initially_open = details.initially_open,
                .open = details.open,
            });
        }
        return saved;
    }

    pub fn restoreCapturedDisclosures(self: *Content, saved: *const SavedDisclosures) void {
        var start: usize = 0;
        for (self.lines) |line| {
            if (line.tag != .summary) continue;
            const next = line.details orelse continue;
            for (saved.items.items[start..], start..) |old, i| {
                if (!std.mem.eql(u8, old.label, next.label)) continue;
                if (old.initially_open == next.initially_open) next.open = old.open;
                start = i + 1;
                break;
            }
        }
    }

    /// Like the preview's DOM reconciliation, retain toggled state across
    /// rendering updates while respecting a changed source open attribute.
    pub fn restoreDisclosures(self: *Content, previous: *const Content) void {
        var start: usize = 0;
        for (self.lines) |line| {
            if (line.tag != .summary) continue;
            const next = line.details orelse continue;
            for (previous.lines[start..], start..) |prior, i| {
                if (prior.tag != .summary) continue;
                const old = prior.details orelse continue;
                if (!std.mem.eql(u8, old.label, next.label)) continue;
                if (old.initially_open == next.initially_open) next.open = old.open;
                start = i + 1;
                break;
            }
        }
    }

    pub fn maxLineWidth(self: *const Content) usize {
        var width: usize = 0;
        for (self.lines) |line| {
            if (line.visible()) width = @max(width, line.width());
        }
        return width;
    }
};

const Definition = struct {
    url: []const u8,
    title: ?[]const u8,
};

const ParseState = struct {
    scratch_allocator: Allocator,
    next_block_id: u32 = 1,
    active_details: ?*Details = null,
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

/// State shared by all projected lines of one HTML disclosure. The content
/// arena outlives its viewport and any width-dependent row projections.
pub const Details = struct {
    parent: ?*Details,
    open: bool,
    initially_open: bool,
    label: []const u8 = "",
};

const Context = struct {
    tag: ?ui.dom.Tag = null,
    details: ?*Details = null,
    open_elements: []const *html.Element = &.{},
    prefix_kind: enum { quote, description, footnote } = .quote,
    io: std.Io,
    list_item: ?*const ListItem = null,
    request_tokenizer: ?*const fn (std.Io, []const u8) void = null,
    mermaid: ?MermaidRenderer = null,
    math: ?TextRenderer = null,
    prefix: []const u8 = "",
    prefix_style: SpanStyle = .{},
    /// Language used for a fenced code block without an info string.
    code_fence_fallback_language: []const u8 = "plaintext",
    /// Theme-resolved `textCodeBlock.background`; null keeps the surface
    /// background (hover popup, preview row) visible.
    code_background: ?ui.Color = null,
    mode: Mode = .hover,
    hover_link_labels_only: bool = false,
    /// Upstream `IMarkdownString.isTrusted`: allows `command:` links in hover.
    is_trusted: bool = false,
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

    fn withPrefix(self: Context, prefix: []const u8, style: SpanStyle) Context {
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
    /// Whether the Markdown source is trusted to contain command links.
    is_trusted: bool = false,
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

    // Parse the CommonMark/GFM AST and reference definitions into a temporary
    // arena so `Content` retains only projected lines/spans/tables, never the
    // full `mdast` tree.
    var ast_arena = std.heap.ArenaAllocator.init(parent);
    defer ast_arena.deinit();
    const ast_allocator = ast_arena.allocator();

    const root = markdown.parse(ast_allocator, source, .{ .gfm = true, .math = options.mode == .document and options.math != null }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Invalid UTF-8 and pathological nesting are not worth failing a
        // hover over; keep the text readable instead.
        else => {
            const fallback_lines = try plainText(allocator, source);
            return .{ .arena = arena, .lines = fallback_lines };
        },
    };

    var definitions = std.StringHashMap(Definition).init(ast_allocator);
    try collectDefinitions(&definitions, root);

    var state = ParseState{ .scratch_allocator = parent, .slugs = slugify.SlugBuilder.init(allocator) };
    defer state.html_blocks.deinit(parent);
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
        .is_trusted = options.is_trusted,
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
    var search_from: usize = 0;
    for (tables) |*table| {
        table.start_line = findTableStart(owned_lines, search_from, table) orelse 0;
        table.line_count = tableLineCount(owned_lines, table.start_line, table);
        if (table.table_block.id == 0 and table.line_count > 0) {
            search_from = table.start_line + table.line_count;
        }
        if (options.mode == .document and table.line_count > 0) {
            // Enclosing lists apply their markers after rendering their children.
            // Keep that context when a later resize remeasures just the table.
            const first = owned_lines[table.start_line];
            table.prototype = first;
            table.prototype.spans = first.spans[0..first.continuation.len];
        }
    }
    return .{
        .arena = arena,
        .lines = owned_lines,
        .fence_languages = state.fence_languages,
        .tables = tables,
    };
}

fn findTableStart(lines: []const Line, search_from: usize, table: *const Table) ?usize {
    if (table.table_block.id == 0) {
        for (lines[search_from..], search_from..) |line, index| {
            if (line.table_row != null) return index;
        }
        return null;
    }
    for (lines, 0..) |line, index| {
        if (line.block.id == table.table_block.id) return index;
    }
    return null;
}

fn tableLineCount(lines: []const Line, start: usize, table: *const Table) usize {
    if (table.table_block.id == 0) {
        var count: usize = 0;
        for (lines[start..]) |line| {
            const frag = line.table_row orelse break;
            count += 1;
            if (frag.kind == .bottom) break;
        }
        return count;
    }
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
    if (ctx.mode != .document) return .{ .kind = kind };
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

fn headingStyle(kind: BlockKind) SpanStyle {
    var style = SpanStyle{ .bold = true, .color = heading_color };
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
        const prefix = Span{ .text = ctx.prefix, .style = ctx.prefix_style, .tag = if (ctx.prefix_kind == .footnote) .sup else null, .role = switch (ctx.prefix_kind) {
            .quote => .quote,
            .description => .indent,
            .footnote => .text,
        } };
        try all.append(allocator, prefix);
        try continuation.append(allocator, prefix);
    }
    try all.appendSlice(allocator, spans);
    return .{
        .spans = try all.toOwnedSlice(allocator),
        .list_item = ctx.list_item,
        .tag = if (rule) .hr else ctx.tag orelse switch (ctx.block.kind) {
            .heading1 => .h1,
            .heading2 => .h2,
            .heading3 => .h3,
            .heading4 => .h4,
            .heading5 => .h5,
            .heading6 => .h6,
            .paragraph => .p,
            .code_block => .pre,
            .table_row => .tr,
            else => .div,
        },
        .details = ctx.details,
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
        if (ctx.state) |state| {
            child_ctx.html_block = state.effectiveHtmlBlock(ctx.html_block);
            child_ctx.details = state.active_details orelse ctx.details;
        }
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
                        .image => |url| try appendMermaidImage(allocator, out, block_ctx, url, value),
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

    const scratch_parent = if (ctx.state) |st| st.scratch_allocator else allocator;
    var state_arena = std.heap.ArenaAllocator.init(scratch_parent);
    defer state_arena.deinit();
    var token_arena = std.heap.ArenaAllocator.init(scratch_parent);
    defer token_arena.deinit();

    var state: ?IState = null;
    if (support_opt) |support| {
        state = support.getInitialState(state_arena.allocator()) catch |err| switch (err) {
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
            _ = token_arena.reset(.retain_capacity);
            const support = support_opt.?;
            const result = support.tokenizeEncodedWithStateAllocator(
                ctx.io,
                token_arena.allocator(),
                state_arena.allocator(),
                expanded,
                true,
                state.?,
            ) catch {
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
    const spans = try allocator.dupe(Span, &.{
        .{ .text = "  ", .role = .indent, .style = codeBlockStyle(ctx), .is_code = true },
        .{ .text = expanded, .style = codeBlockStyle(ctx), .is_code = true },
    });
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
    source: []const u8,
) !void {
    const alt = "Mermaid diagram";
    const copy = try allocator.dupe(u8, url);
    const source_copy = try allocator.dupe(u8, source);
    const owned_image = try allocator.create(Image);
    owned_image.* = .{ .url = copy, .alt = alt, .mermaid = true, .source = source_copy };
    const spans = try allocator.alloc(Span, 1);
    spans[0] = .{
        .text = alt,
        .image = owned_image,
    };
    var block = ctx.block;
    if (block.kind == .code_block) block.kind = .mermaid;
    var line = try makeLine(allocator, ctx.withBlock(block), spans, 0, false, false);
    // Mermaid diagrams are centered in their available block width, matching
    // the webview's centered SVG wrapper rather than a normal Markdown image.
    line.text_align = .center;
    try out.append(allocator, line);
}

fn appendHighlightedCodeLine(
    allocator: Allocator,
    out: *std.ArrayList(Line),
    ctx: Context,
    expanded: []const u8,
    tokens: []const TokenPacked,
) !void {
    var spans = try std.ArrayList(Span).initCapacity(allocator, tokens.len + 2);
    spans.appendAssumeCapacity(.{ .text = "  ", .role = .indent, .style = codeBlockStyle(ctx), .is_code = true });

    var start: usize = 0;
    for (tokens) |token| {
        const end = @min(@max(start, token.endOffset), expanded.len);
        if (end > start) {
            spans.appendAssumeCapacity(.{
                .text = expanded[start..end],
                .style = tokenStyle(ctx, token.metadata),
                .is_code = true,
            });
        }
        start = end;
    }
    if (start < expanded.len) {
        spans.appendAssumeCapacity(.{ .text = expanded[start..], .style = codeBlockStyle(ctx), .is_code = true });
    }

    try out.append(allocator, try makeLine(allocator, ctx, spans.items, 0, false, false));
}

fn codeBlockStyle(ctx: Context) SpanStyle {
    return .{ .color = code_block_color, .background = ctx.code_background };
}

fn tokenStyle(ctx: Context, metadata: TokenMetadata) SpanStyle {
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
    const prefix = try std.mem.concat(allocator, u8, &.{ ctx.prefix, ui.dom.quote_prefix });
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
            if (line.block.kind == .none) line.block = item_block;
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
    const style = SpanStyle{ .color = text_color };
    const gap = Span{ .text = " " };
    const marker: []const Span = if (checked) |state|
        &.{ Span.checkboxInput(state, style), gap }
    else blk: {
        const label = try ui.list.marker(allocator, item.ordinal, item.list.depth);
        const aligned = try ui.list.alignMarker(allocator, label, textWidth(label), item.list.gutter);
        break :blk &.{.{ .text = aligned, .style = style, .role = .marker }};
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
        &.{.{ .text = try spaces(allocator, width), .role = .indent }};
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
    const prefix = try std.fmt.allocPrint(allocator, "{s}[{s}] ", .{ ctx.prefix, definition.label });
    var child_ctx = ctx.withPrefix(prefix, .{ .dim = true, .color = text_color });
    child_ctx.prefix_kind = .footnote;
    var block = nextBlock(ctx, node, .footnote, depth);
    block.anchor = try std.fmt.allocPrint(allocator, "fn-{s}", .{definition.identifier});
    var lines: std.ArrayList(Line) = .empty;
    try renderBlocks(allocator, &lines, definitions, node, child_ctx, false, depth + 1);
    if (lines.items.len == 0) {
        try out.append(allocator, try makeLine(allocator, child_ctx.withBlock(block), &.{}, 0, false, false));
    } else {
        for (lines.items) |*line| {
            if (line.block.id == 0) line.block = block;
        }
        lines.items[0].block.anchor = block.anchor;
        try out.appendSlice(allocator, lines.items);
    }
}

/// One parsed table: the logical rows with their inline spans, the block
/// metadata of every row, and the source prefix. The parse-time layout in
/// `Content.lines` uses the hover width policy; the preview re-runs
/// UI layout with its content width and rebuilds the lines.
pub const Table = struct {
    alignments: []const Align,
    /// `rows[row][column]` holds the cell's inline spans.
    rows: []const []const []const Span,
    row_blocks: []const BlockInfo,
    table_block: BlockInfo,
    prototype: Line,
    /// Leading rows painted with the header style and separated from the body.
    /// Markdown tables always have exactly one; raw HTML tables derive the
    /// count from `<thead>` and leading `<th>` rows.
    header_rows: usize = 1,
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
    const alignments = try allocator.dupe(Align, node.data.table.align_);

    var rows: std.ArrayList([]const []const Span) = .empty;
    var row_nodes: std.ArrayList(*const Node) = .empty;
    var row_node = node.first_child;
    while (row_node) |row| : (row_node = row.next) {
        if (row.data != .table_row) continue;
        try row_nodes.append(allocator, row);
        var cells: std.ArrayList([]const Span) = .empty;
        var cell_node = row.first_child;
        while (cell_node) |cell| : (cell_node = cell.next) {
            if (cell.data != .table_cell) continue;
            var scratch: std.ArrayList(Line) = .empty;
            var builder = InlineBuilder.init(allocator, ctx, &scratch);
            builder.replace_newline = true;
            try renderInlineChildren(allocator, &builder, cell, .{ .color = text_color }, definitions, depth);
            try cells.append(allocator, try builder.takeSpans());
        }
        try rows.append(allocator, try cells.toOwnedSlice(allocator));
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
        .prototype = try makeLine(allocator, ctx.withBlock(table_block), &.{}, 0, false, true),
        .alignments = alignments,
        .rows = try rows.toOwnedSlice(allocator),
        .row_blocks = row_blocks,
        .table_block = table_block,
    };

    // Parse-time layout keeps the hover policy: the hover does not know its
    // width, so columns are capped and a still-wider table is clipped by the
    // participant. The preview rebuilds these lines at its content width.
    try appendTableLines(allocator, if (ctx.state) |state| state.scratch_allocator else allocator, out, table, 0);
    if (ctx.state) |state| try state.tables.append(allocator, table);
}

/// A measured DOM table is shared by the virtual row, hit-test and copy
/// projections. The terminal viewport mounts just the visible fragments.
/// The parser owns the content and metadata, the UI owns all grid geometry.
pub fn appendTableLines(allocator: Allocator, scratch_allocator: Allocator, out: *std.ArrayList(Line), table: Table, width: usize) RenderError!void {
    measureTable(allocator, scratch_allocator, out, table, width) catch |err| switch (err) {
        // All nodes below are freshly created by one temporary document.
        error.WrongDocument, error.Cycle => unreachable,
        else => |e| return e,
    };
}

fn measureTable(allocator: Allocator, scratch_allocator: Allocator, out: *std.ArrayList(Line), table: Table, width: usize) !void {
    var scratch = std.heap.ArenaAllocator.init(scratch_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var doc = try ui.Document.init(a, .{
        .cols = if (width == 0) max_table_width else @max(1, width -| table.prototype.indent),
        .rows = 1,
    });
    defer doc.deinit();
    const root = try doc.createElement(.table);
    doc.setRoot(root);
    if (width != 0) try root.setStyle(.{ .width = .{ .percent = 100 } });
    var sources: std.AutoHashMapUnmanaged(*ui.Node, *const Span) = .empty;
    var group: ?*ui.Node = null;
    for (table.rows, 0..) |cells, i| {
        const header = i < table.header_rows;
        if (i == 0 or i == table.header_rows) group = try root.appendChild(try doc.createElement(if (header) .thead else .tbody));
        const row = try group.?.appendChild(try doc.createElement(.tr));
        for (cells, 0..) |spans, col| {
            const cell = try row.appendChild(try doc.createElement(if (header) .th else .td));
            const alignment = if (col < table.alignments.len) table.alignments[col] else .none;
            try cell.setStyle(.{
                .text_align = switch (alignment) {
                    .right => .right,
                    .center => .center,
                    else => .left,
                },
                .overflow = .hidden,
                .text_overflow = .ellipsis,
                .max_width = if (width == 0) .{ .cells = max_table_column_width } else null,
            });
            for (spans) |*span| {
                const text = try cell.appendChild(try doc.createTextBorrowed(span.text));
                try sources.put(a, text, span);
            }
        }
    }
    var tree = try ui.layout.layoutDocument(&doc);
    defer tree.deinit();
    const projection = try ui.table.project(a, &tree, root);
    if (projection.len == 0) return;
    const widths = try allocator.dupe(usize, projection[0].fragment.widths);
    for (projection, 0..) |line, i| {
        const block = if (line.row) |index| table.row_blocks[index] else table.table_block;
        var spans: std.ArrayList(Span) = .empty;
        try spans.appendSlice(allocator, if (i == 0) table.prototype.spans else table.prototype.continuation);
        for (line.parts.items) |part| {
            const original = if (part.source) |source| sources.get(source) else null;
            const text = try allocator.dupe(u8, part.text);
            var span = if (original) |source| source.* else Span{ .text = text, .style = .{ .color = text_color } };
            span.text = text;
            span.column = part.column;
            if (line.fragment.kind == .header and part.column != null) span.style.bold = true;
            try spans.append(allocator, span);
        }
        var result = table.prototype;
        result.block = block;
        result.spans = spans.items;
        result.alignments = table.alignments;
        result.tag = .tr;
        result.table_row = .{ .widths = widths, .kind = line.fragment.kind };
        try out.append(allocator, result);
    }
}

fn spansWidth(spans: []const Span) usize {
    var width: usize = 0;
    for (spans) |span| width += textWidth(span.text);
    return width;
}

const HtmlInlineFrame = struct {
    tag: html.Tag,
    name: []const u8,
    style: SpanStyle = .{},
    previous_link: ?[]const u8 = null,
    link: ?[]const u8 = null,
    /// Index into the builder's spans where this element started, used to
    /// reconstruct the label for the non-hover URL suffix.
    span_start: usize = 0,
    /// `<kbd>` adds one cell of padding on each side.
    container: ?*const InlineContainer = null,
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
    tag: ?ui.dom.Tag = null,
    link: ?[]const u8 = null,
    spans: std.ArrayList(Span),
    /// Raw HTML tags are usually separate Markdown nodes (`<b>` then the
    /// Markdown text then `</b>`), so the inline style frames live on the
    /// builder and survive across the siblings of one paragraph, heading or
    /// table cell.
    html_frames: std.ArrayList(HtmlInlineFrame) = .empty,
    container: ?*const InlineContainer = null,
    /// Collapse adjacent HTML whitespace across text nodes.
    suppress_space: bool = false,

    fn init(allocator: Allocator, ctx: Context, out: *std.ArrayList(Line)) InlineBuilder {
        return .{
            .allocator = allocator,
            .ctx = ctx,
            .out = out,
            .spans = .empty,
        };
    }

    fn appendText(self: *InlineBuilder, text: []const u8, style: SpanStyle) !void {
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

    fn appendChunk(self: *InlineBuilder, chunk: []const u8, style: SpanStyle) !void {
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
            .tag = self.tag orelse self.htmlTag(),
            .container = self.container,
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

    fn htmlTag(self: *const InlineBuilder) ?ui.dom.Tag {
        var index = self.html_frames.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.html_frames.items[index].tag) {
                .b, .strong => return .strong,
                .em, .i, .cite, .dfn, .@"var" => return .em,
                .ins, .u => return .u,
                .del, .strike, .s => return .del,
                .code, .tt, .samp => return .code,
                .sup => return .sup,
                .sub => return .sub,
                .span => return .span,
                .mark => return .mark,
                .small => return .small,
                else => {},
            }
        }
        return null;
    }

    fn htmlStyle(self: *const InlineBuilder) SpanStyle {
        var style = SpanStyle{};
        for (self.html_frames.items) |frame| style = style.merge(frame.style);
        return style;
    }

    /// Appends text that came from a raw HTML fragment: whitespace runs in
    /// normal flow collapse to one cell, matching the browser's `white-space:
    /// normal`. `<pre>` content bypasses this and keeps its whitespace.
    fn appendHtmlText(self: *InlineBuilder, text: []const u8, style: SpanStyle) !void {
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

    fn inlineEdge(self: *InlineBuilder, frame: HtmlInlineFrame, start: bool) !void {
        if (self.hiddenDepth() > 0) return;
        try self.spans.append(self.allocator, .{
            .text = if (frame.quote) (if (start) ui.dom.open_quote else ui.dom.close_quote) else ui.dom.keycap_padding,
            .role = if (frame.quote) (if (start) .opening_quote else .closing_quote) else if (start) .padding_start else .padding_end,
            .style = frame.style,
            .container = frame.container,
            .link = self.link,
        });
        self.suppress_space = false;
    }

    fn pushHtmlFrame(self: *InlineBuilder, frame: HtmlInlineFrame) !void {
        var entry = frame;
        entry.previous_link = self.link;
        entry.span_start = self.spans.items.len;
        if (entry.link) |target| {
            entry.link = target;
            self.link = target;
        }
        if (entry.quote or entry.pads) {
            const container = try self.allocator.create(InlineContainer);
            container.* = .{ .tag = if (entry.quote) .q else .kbd, .parent = self.container, .background = entry.style.background };
            self.container = container;
            entry.container = container;
            try self.inlineEdge(entry, true);
        }
        try self.html_frames.append(self.allocator, entry);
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
        if (frame.container) |container| {
            if (frame.quote or emit_padding) try self.inlineEdge(frame, false);
            self.container = container.parent;
        }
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
        const owned = try self.allocator.create(Image);
        owned.* = .{
            .url = try self.allocator.dupe(u8, image.url),
            .alt = try expandTabs(self.allocator, image.alt),
            .title = if (image.title) |t| try self.allocator.dupe(u8, t) else null,
            .size = image.size,
        };
        try self.spans.append(self.allocator, .{
            .text = owned.alt,
            .style = .{ .dim = true, .color = text_color },
            .link = self.link,
            .image = owned,
        });
    }

    fn softBreak(self: *InlineBuilder, style: SpanStyle) !void {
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
        try self.spans.append(self.allocator, .{ .text = "", .role = .break_ });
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

fn toSpanStyle(parsed: ParsedStyle) SpanStyle {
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

fn inlineHtmlStyleFromParsed(ctx: Context, element: *const html.Element, parsed: ParsedStyle) SpanStyle {
    var style = toSpanStyle(parsed);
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
            if (!ctx.hover_link_labels_only or isActionableHoverLink(href, ctx.is_trusted)) {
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
    style: SpanStyle,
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
    style: SpanStyle,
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
    style: SpanStyle,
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
        try builder.pushHtmlFrame(.{ .tag = .q, .name = element.name, .quote = true });
        if (element.children.items.len != 0) {
            try renderHtmlInlineChildren(allocator, builder, element, style, depth + 1);
            try builder.popHtmlName(element.name);
        }
        return;
    }

    var frame = HtmlInlineFrame{
        .tag = element.tag,
        .name = element.name,
        .style = inlineHtmlStyleFromParsed(builder.ctx, element, parsed),
        .pads = element.tag == .kbd,
        .pre = parsed.pre,
    };
    if (element.tag == .a) {
        if (element.attribute("href")) |href| {
            if (!builder.ctx.hover_link_labels_only or isActionableHoverLink(href, builder.ctx.is_trusted)) {
                frame.link = try allocator.dupe(u8, href);
            }
        }
    }

    const styled = element.tag == .sup or element.tag == .sub or element.tag == .span or frame.style.color != null or frame.style.background != null or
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
    style: SpanStyle,
    depth: usize,
) RenderError!void {
    for (element.children.items) |child| try renderHtmlInlineNode(allocator, builder, child, style, depth + 1);
}

fn htmlTextStyle(ctx: Context) SpanStyle {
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
    if (ctx.mode != .document) return .{ .kind = kind };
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
    block_ctx.open_elements = fragment.open;
    // CommonMark splits HTML blocks on blank lines. Markdown paragraphs,
    // tables and lists between the tags still belong to their disclosure.
    if (ctx.state) |state| {
        for (fragment.stray_end) |name| {
            if (std.mem.eql(u8, name, "details")) {
                if (state.active_details) |details| state.active_details = details.parent;
                block_ctx.details = state.active_details;
            }
            closeHtmlBlockFrame(state, name);
        }
    }
    if (ctx.mode == .document) {
        if (ctx.state) |state| {
            for (fragment.open) |element| {
                if (isDroppedHtmlTag(element.tag)) continue;
                const style = htmlContainerStyle(ctx, element);
                if (std.meta.eql(style, ctx.html_block)) continue;
                if (state.html_blocks.items.len >= max_block_depth) continue;
                try state.html_blocks.append(state.scratch_allocator, .{ .name = element.name, .style = style });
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
    const anchor = if (element.attribute("id")) |id| try allocator.dupe(u8, id) else null;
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
    const prefix = try std.mem.concat(allocator, u8, &.{ ctx.prefix, ui.dom.quote_prefix });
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
                builder.ctx.tag = .dt;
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
                var dd_ctx = ctx.withPrefix(prefix, .{}).withBlock(block);
                dd_ctx.tag = .dd;
                dd_ctx.prefix_kind = .description;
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
    builder.ctx.tag = if (marker) .summary else .p;
    const style = SpanStyle{ .bold = true, .color = text_color };
    if (marker) try builder.spans.append(allocator, .{ .text = ui.dom.disclosure(ctx.details.?.open), .role = .disclosure, .style = style });
    if (element.tag == .details) {
        try builder.appendText("Details", style);
    } else try renderHtmlInlineChildren(allocator, &builder, element, style, depth + 1);
    if (marker) {
        var label: std.ArrayList(u8) = .empty;
        for (builder.spans.items) |span| if (span.role != .disclosure) {
            try label.appendSlice(allocator, span.text);
        };
        ctx.details.?.label = label.items;
    }
    if (builder.spans.items.len > 0) try builder.flush();
    if (marker and lines.items.len != 0) {
        const first = &lines.items[0];
        const gutter = [_]Span{.{ .text = "  ", .role = .indent }};
        first.continuation = try std.mem.concat(allocator, Span, &.{ first.continuation, &gutter });
        first.indent += textWidth(gutter[0].text);
    }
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
    const details = try allocator.create(Details);
    const open = element.hasAttribute("open");
    details.* = .{ .parent = ctx.details, .open = open, .initially_open = open };
    var inner_ctx = ctx;
    inner_ctx.details = details;
    if (ctx.state) |state| {
        for (ctx.open_elements) |pending| {
            if (pending == element) state.active_details = details;
        }
    }
    var body: std.ArrayList(html.Node) = .empty;
    var summary: ?*const html.Element = null;
    for (element.children.items) |child| switch (child) {
        .text => |text| if (std.mem.trim(u8, text, " \t\r\n").len > 0) try body.append(allocator, child),
        .element => |inner| {
            if (inner.tag == .summary and summary == null) {
                summary = inner;
            } else try body.append(allocator, child);
        },
    };
    var lines: std.ArrayList(Line) = .empty;
    try renderHtmlSummary(allocator, &lines, summary orelse element, inner_ctx, node, raw, depth + 1, true);
    try appendHtmlBlockLines(allocator, out, lines.items, ctx, &emitted);
    if (body.items.len == 0) return;
    var body_lines: std.ArrayList(Line) = .empty;
    try renderHtmlNodes(allocator, &body_lines, body.items, inner_ctx, node, raw, depth + 1);
    try appendHtmlBlockLines(allocator, out, body_lines.items, inner_ctx, &emitted);
}

const HtmlTableBuilder = struct {
    allocator: Allocator,
    ctx: Context,
    node: *const Node,
    raw: []const u8,
    depth: usize,
    rows: std.ArrayList([]const []const Span),
    row_blocks: std.ArrayList(BlockInfo),
    alignments: std.ArrayList(Align),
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
        var cells: std.ArrayList([]const Span) = .empty;
        var column: usize = 0;
        for (row.children.items) |child| switch (child) {
            .element => |cell| switch (cell.tag) {
                .td, .th => {
                    const parsed = parseStyleDeclarations(self.ctx, cell);
                    const alignment = attributeAlign(cell) orelse parsed.text_align orelse .left;
                    while (self.alignments.items.len <= column) try self.alignments.append(self.allocator, .none);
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
                    try cells.append(self.allocator, try builder.takeSpans());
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
        try self.rows.append(self.allocator, try cells.toOwnedSlice(self.allocator));
        try self.row_blocks.append(self.allocator, htmlBlockInfo(self.ctx, self.node, self.raw, row, .table_row, null, self.depth + 1));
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
        builder.ctx.tag = .caption;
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
        .rows = .empty,
        .row_blocks = .empty,
        .alignments = .empty,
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
    const table = Table{
        .header_rows = table_builder.header_rows,
        .prototype = try makeLine(allocator, ctx.withBlock(table_block), &.{}, 0, false, true),
        .alignments = try table_builder.alignments.toOwnedSlice(table_builder.allocator),
        .rows = try table_builder.rows.toOwnedSlice(table_builder.allocator),
        .row_blocks = try table_builder.row_blocks.toOwnedSlice(table_builder.allocator),
        .table_block = table_block,
    };
    try appendTableLines(allocator, if (ctx.state) |state| state.scratch_allocator else allocator, out, table, 0);
    if (ctx.state) |state| try state.tables.append(allocator, table);
}

fn renderInlineChildren(
    allocator: Allocator,
    builder: *InlineBuilder,
    node: *const Node,
    style: SpanStyle,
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
    style: SpanStyle,
    definitions: *const std.StringHashMap(Definition),
    depth: usize,
) RenderError!void {
    if (depth > max_inline_depth) return;
    const old_tag = builder.tag;
    defer builder.tag = old_tag;
    builder.tag = switch (node.data) {
        .emphasis => .em,
        .strong => .strong,
        .delete => .del,
        .inline_code => .code,
        .footnote_reference => .sup,
        else => old_tag,
    };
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
            const actionable = !builder.ctx.hover_link_labels_only or isActionableHoverLink(link.url, builder.ctx.is_trusted);
            if (actionable) {
                link_style.color = link_color;
                link_style.underline = true;
            }
            const previous = builder.link;
            if (actionable) builder.link = try allocator.dupe(u8, link.url);
            try renderInlineChildren(allocator, builder, node, link_style, definitions, depth);
            builder.link = previous;
            if (showLinkUrl(builder.ctx)) try appendLinkUrl(allocator, builder, node, link.url);
        },
        .link_reference => |reference| {
            if (definitions.get(reference.identifier)) |definition| {
                var link_style = style;
                const actionable = !builder.ctx.hover_link_labels_only or isActionableHoverLink(definition.url, builder.ctx.is_trusted);
                if (actionable) {
                    link_style.color = link_color;
                    link_style.underline = true;
                }
                const previous = builder.link;
                if (actionable) builder.link = try allocator.dupe(u8, definition.url);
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
            const text = try std.fmt.allocPrint(allocator, "[{s}]", .{reference.label});
            const previous = builder.link;
            defer builder.link = previous;
            builder.link = try std.fmt.allocPrint(allocator, "#fn-{s}", .{reference.identifier});
            try builder.appendText(text, .{ .underline = true, .color = link_color });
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

fn withColor(style: SpanStyle, color: ui.Color) SpanStyle {
    var result = style;
    result.color = color;
    return result;
}

/// The terminal shared opener can activate file and web links. Command links
/// require trusted Markdown; the workbench download command is always dropped.
pub fn isOpenableHoverLink(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "file") or
        std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

fn isBlockedCommandLink(url: []const u8) bool {
    const prefix = "command:";
    if (url.len < prefix.len or !std.ascii.eqlIgnoreCase(url[0..prefix.len], prefix)) return false;
    var rest = url[prefix.len..];
    if (std.mem.startsWith(u8, rest, "///")) rest = rest[3..];
    const blocked = "_workbench.downloadResource";
    return rest.len >= blocked.len and std.ascii.eqlIgnoreCase(rest[0..blocked.len], blocked);
}

fn isCommandLink(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "command") and !isBlockedCommandLink(url);
}

/// Hover links are actionable only for the shared opener's file/web schemes,
/// or for trusted Markdown command links.
pub fn isActionableHoverLink(url: []const u8, is_trusted: bool) bool {
    return isOpenableHoverLink(url) or (is_trusted and isCommandLink(url));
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

pub fn wrapLine(allocator: Allocator, line: Line, width: usize) ![]const []const Span {
    return wrapLineWithJoins(allocator, line, width, null);
}

/// Returns true when `line` is guaranteed to lay out into a single unwrapped
/// row identical to `line.spans` under `layoutRun` (no wrapping, no whitespace
/// collapsing, no disclosure/padding/break/image spans). Allows `documentRenderer`
/// to borrow `line.spans` directly without invoking `layoutRun`.
pub fn canBorrowSingleRow(line: Line, width: usize) bool {
    const prefix_len = @min(line.continuation.len, line.spans.len);
    for (line.spans[0..prefix_len]) |prefix| {
        if (prefix.role == .disclosure) return false;
    }
    const spans = line.spans[prefix_len..];
    if (spans.len == 0) return true;
    const max_width = @max(1, width -| line.indent);
    var total: usize = 0;
    var prev_space = true;
    for (spans) |span| {
        if (span.image != null) return false;
        if (span.role == .padding_start or span.role == .padding_end or span.role == .break_) return false;
        if (span.text.len == 0) return false;
        if (span.is_code) {
            for (span.text) |byte| {
                if (byte < 0x20 or byte > 0x7e) return false;
            }
            prev_space = span.text[span.text.len - 1] == ' ';
        } else {
            for (span.text) |byte| {
                if (byte < 0x20 or byte > 0x7e) return false;
                if (byte == ' ') {
                    if (prev_space) return false;
                    prev_space = true;
                } else {
                    prev_space = false;
                }
            }
        }
        total += span.text.len;
        if (total > max_width) return false;
    }
    if (prev_space and !spans[spans.len - 1].is_code) return false;
    return true;
}

/// Exposes the discarded soft-wrap separators to native text selection
/// without changing the renderer's row geometry.
pub fn wrapLineWithJoins(allocator: Allocator, line: Line, width: usize, joins: ?*std.ArrayList(ui.text_selection.Join)) ![]const []const Span {
    return wrapLineWithJoinsScratch(allocator, allocator, line, width, joins);
}

/// Same as `wrapLineWithJoins`, but allocates all transient `layoutRun`
/// buffers, leaf arrays, and row-building scratch in `scratch` (which callers
/// can reset per line) while placing only the final row slices in `allocator`.
pub fn wrapLineWithJoinsScratch(
    allocator: Allocator,
    scratch: Allocator,
    line: Line,
    width: usize,
    joins: ?*std.ArrayList(ui.text_selection.Join),
) ![]const []const Span {
    const spans = line.spans[@min(line.continuation.len, line.spans.len)..];
    const leaves = try scratch.alloc(ui.text_layout.Leaf, spans.len);
    const prose = ui.TextStyle{ .overflow_wrap = .break_word };
    for (leaves, spans) |*leaf, span| leaf.* = span.inlineLeaf(prose);
    const wrapped = try ui.text_layout.layoutRun(.{
        .allocator = scratch,
        .tables = &ui.linebreak.LineBreakTables.value(),
        .text_style = prose,
        .text_align = .left,
        .max_width = ui.LayoutUnit.fromUsize(@max(1, width -| line.indent)),
        .tab_size = tab_width,
        .origin_x = .zero,
        .origin_y = .zero,
    }, leaves);
    const rows = try scratch.alloc([]const Span, @max(1, wrapped.lines.len));
    var join: ui.text_selection.Join = .newline;
    for (rows, 0..) |*result, index| {
        var row: std.ArrayList(Span) = .empty;
        if (joins) |list| try list.append(scratch, join);
        if (index == 0) try line.appendPrefix(scratch, &row);
        if (index < wrapped.lines.len) {
            const visual = wrapped.lines[index];
            for (visual.segments) |fragment| {
                if (fragment.kind == .text and fragment.text.len == 0) continue;
                var span = spans[fragment.leaf_index];
                if (fragment.kind == .text) span.text = try allocator.dupe(u8, fragment.text);
                span.image = null;
                try row.append(scratch, span);
            }
            join = if (visual.trailing_space) .space else .contiguous;
        }
        if (index + 1 == rows.len and spans.len > 0 and spans[spans.len - 1].role == .break_)
            try row.append(scratch, spans[spans.len - 1]);
        result.* = try allocator.dupe(Span, row.items);
    }
    return rows;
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

    var saw_top = false;
    var saw_middle = false;
    var saw_bottom = false;
    for (content.lines) |line| {
        if (line.table_row) |fragment| switch (fragment.kind) {
            .top => saw_top = true,
            .middle => saw_middle = true,
            .bottom => saw_bottom = true,
            else => {},
        };
        const text = try lineText(testing.allocator, line);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOfAny(u8, text, "┌┬┐├┼┤└┴┘─│") == null);
    }
    try testing.expect(saw_top and saw_middle and saw_bottom);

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
    // digit ends the row because the border is painted outside the text.
    const numeric = findLine(&content, "alpha").?;
    var saw_digit = false;
    for (numeric.spans, 0..) |span, span_index| {
        if (!std.mem.eql(u8, span.text, "1")) continue;
        saw_digit = true;
        try testing.expectEqual(numeric.spans.len - 1, span_index);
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
    try testing.expectEqual(ui.Color{ .r = 0x11, .g = 0x22, .b = 0x33 }, table_content.tables[0].prototype.background.?);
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

test "markdown: details retains its body while collapsed" {
    const testing = std.testing;
    var content = try parse(testing.allocator, std.testing.io, "<details><summary>More</summary><p>hidden text</p></details>");
    defer content.deinit();
    const summary = findLine(&content, "More").?;
    const body = findLine(&content, "hidden text").?;
    try testing.expect(summary.visible());
    try testing.expect(!body.visible());
    summary.details.?.open = true;
    try testing.expect(body.visible());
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
            if (!node.isTag(.input)) continue;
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
    try std.testing.expect(line.spans[0].image.?.mermaid);
    try std.testing.expectEqual(ui.TextAlign.center, line.text_align);
    try std.testing.expectEqual(BlockKind.mermaid, line.block.kind);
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

test "markdown: trusted command links are actionable hover links" {
    const testing = std.testing;
    const target = "command:test.cmd?%5B%7B%22value%22%3A1%7D%5D";
    var content = try parseWithOptions(testing.allocator, testing.io, "[Adjust settings](" ++ target ++ ")", .{
        .hover_link_labels_only = true,
        .is_trusted = true,
    });
    defer content.deinit();
    const span = findSpan(&content, "Adjust settings").?;
    try testing.expectEqualStrings(target, span.link.?);
    try testing.expect(span.style.underline orelse false);
    try testing.expectEqual(link_color, span.style.color.?);
    try testing.expect(std.mem.indexOf(u8, span.text, "command:") == null);

    var html_content = try parseWithOptions(testing.allocator, testing.io, "<a href=\"command:test.cmd\">Run</a>", .{
        .hover_link_labels_only = true,
        .is_trusted = true,
    });
    defer html_content.deinit();
    const html_span = findSpan(&html_content, "Run").?;
    try testing.expectEqualStrings("command:test.cmd", html_span.link.?);
    try testing.expect(html_span.style.underline orelse false);
    try testing.expectEqual(link_color, html_span.style.color.?);
}

test "markdown: untrusted command links are plain text in hovers" {
    const testing = std.testing;
    var content = try parseWithOptions(testing.allocator, testing.io, "[Adjust settings](command:test.cmd?%5B1%5D)", .{ .hover_link_labels_only = true });
    defer content.deinit();
    const span = findSpan(&content, "Adjust settings").?;
    try testing.expect(span.link == null);
    try testing.expect(span.style.underline != true);
    try testing.expect(span.style.color == null or !span.style.color.?.eql(link_color));

    var html_content = try parseWithOptions(testing.allocator, testing.io, "<a href=\"command:test.cmd\">Run</a>", .{ .hover_link_labels_only = true });
    defer html_content.deinit();
    const html_span = findSpan(&html_content, "Run").?;
    try testing.expect(html_span.link == null);
    try testing.expect(html_span.style.underline != true);

    var blocked = try parseWithOptions(testing.allocator, testing.io, "[Download](command:_workbench.downloadResource?uri=x)", .{
        .hover_link_labels_only = true,
        .is_trusted = true,
    });
    defer blocked.deinit();
    try testing.expect(findSpan(&blocked, "Download").?.link == null);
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
