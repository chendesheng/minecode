//! Terminal layout projection for the Markdown preview.
//!
//! The portable source of this behavior is
//! `vscode/extensions/markdown-language-features/preview/documentRenderer.ts`
//! plus the block geometry used by `preview-src/scroll-sync.ts`. Upstream
//! renders HTML blocks with `code-line`/`data-line` attributes and reads their
//! DOM rectangles. Here the renderer's block metadata is wrapped into cell rows
//! and grouped into `Element`s with the same geometry contract: `top`,
//! `height`, `line`, and code content bounds. Mixed image/text runs use the
//! UI inline formatting context. The visible window paints each image over
//! its inline cells so scrolling can clip even a multi-row image.
//!
//! Terminal adaptation: the browser's `pre { padding: 16px }` becomes one
//! cell of padding on every side of a fenced code block. The padding rows are
//! background-only (`Row.padding`) and the code content rows are inset by one
//! cell (`Row.indent`), while `Element.content_top`/`content_height` keep the
//! upstream scroll-sync contract that excludes vertical padding. The shared
//! renderer's two-space code-line indent span is replaced by this padding so
//! copied code does not contain synthetic leading spaces.
//! The row projection follows the mounted preview's `body.wordWrap pre`
//! rule so selection and scroll sync use the same code line breaks.
//!
//! The upstream HTML/CSP/resource-provider webview APIs
//! (`WebviewResourceProvider.asWebviewUri`, security warnings and script
//! nonces) are unavailable in the terminal; those browser-only pieces are
//! isolated out and the shared document model/layout below is consumed by the
//! DOM rows mounted in `previewTerminal.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("ui");
const markdown = @import("../../../../vs/editor/common/markdown/markdownTerminalRenderer.zig");
const Span = markdown.Span;
const Line = markdown.Line;
const BlockInfo = markdown.BlockInfo;
const BlockKind = markdown.BlockKind;
const SourceLineMap = @import("../util/sourceLineMap.zig").SourceLineMap;

/// Terminal counterpart of the preview code block's cell padding.
pub const code_block_padding: usize = 1;

pub const Row = struct {
    table_row: ?ui.dom.TableRow = null,
    alignments: []const markdown.Align = &.{},
    tag: ui.dom.Tag = .div,
    details: ?*markdown.Details = null,
    spans: []const Span = &.{},
    continuation: []const Span = &.{},
    indent: usize = 0,
    rule: bool = false,
    no_wrap: bool = false,
    block: BlockInfo = .{},
    list_item: ?*const markdown.ListItem = null,
    copy_info: ui.text_selection.RowInfo = .{},
    /// Raw HTML alignment (`align`/`text-align`) for this row.
    text_align: ui.TextAlign = .left,
    /// Row background from a raw HTML block container (document mode).
    background: ?ui.Color = null,
    /// Top or bottom code block padding row: background only, never selected
    /// or copied.
    padding: bool = false,
};

pub const Element = struct {
    /// Body sentinel has `line = -1`.
    line: f64,
    top: f64,
    height: f64,
    content_top: f64,
    content_height: f64,
    source_end_line: f64,
    block_id: u32,
    code: bool = false,
    kind: BlockKind = .none,
    anchor: ?[]const u8 = null,
};

pub const LinkHit = struct {
    row: usize,
    start: usize,
    end: usize,
    href: []const u8,
};

/// One displayable image from the surface image store. `width`/`height` are the
/// decoded pixel size used to reserve the row grid.
pub const ImageSpec = struct {
    url: []const u8,
    width: usize,
    height: usize,
};

pub const BuildOptions = struct {
    word_wrap: bool = true,
    images: []const ImageSpec = &.{},
    cell: ui.image.CellSize = ui.image.fallback_cell_size,
    /// Extension details inset list and quote prefixes. Resolve that margin
    /// before wrapping so images, text, selection and links use the same origin.
    indent_prefixes: bool = false,

    fn prefixInset(self: BuildOptions, line: Line) usize {
        return if (self.indent_prefixes) line.indent else 0;
    }
};

/// The inline rectangle reserved for an image. `row` is the document row of the
/// image's top-left cell; placeholders use the full `cols x rows` grid so a
/// partially scrolled image still lines up. `url`/`alt` are the upstream `src`
/// and `alt` attributes, carried so the preview can publish a complete `img`
/// element.
pub const ImagePlacement = struct {
    row: usize,
    col: usize = 0,
    cols: usize,
    rows: usize,
    href: ?[]const u8 = null,
    url: []const u8 = "",
    alt: []const u8 = "",
    /// Mermaid diagrams take part in the document's inline layout, but the
    /// preview mounts them in a clipped zoom wrapper instead of a plain `img`.
    mermaid: bool = false,
    /// Stable within a parsed document; links a Mermaid node's zoom controls
    /// and dragging back to its current placement.
    block_id: u32 = 0,
    /// The block's available cell box (after list/quote indentation). The
    /// diagram is centered and zoomed inside this box.
    container_col: usize = 0,
    container_cols: usize = 0,
    /// Reserved rows above and below the image for the code-block-like card.
    padding: usize = 0,
};

/// One laid-out fenced/indented code block. `start_row` and `end_row` include
/// the one-cell vertical padding rows; `content_start_row`/`content_end_row`
/// bound the code rows between them. `text` is the original decoded code
/// (without synthetic indentation or padding) used by the copy button.
pub const CodeBlock = struct {
    block_id: u32,
    /// Left edge of the padded block, after the enclosing list or quote.
    indent: usize,
    start_row: usize,
    content_start_row: usize,
    content_end_row: usize,
    end_row: usize,
    text: []const u8,
};

pub const Document = struct {
    arena: *std.heap.ArenaAllocator,
    rows: []Row,
    elements: []Element,
    links: []LinkHit,
    images: []ImagePlacement,
    code_blocks: []CodeBlock,
    anchors: std.StringHashMap(usize),
    source_map: SourceLineMap(Element),
    width: usize,

    pub fn deinit(self: *Document) void {
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self.arena);
    }

    pub fn rowText(self: *const Document, allocator: Allocator, index: usize) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        for (self.rows[index].spans) |span| try text.appendSlice(allocator, span.text);
        return text.toOwnedSlice(allocator);
    }

    /// The UI projection owns selection and copy; Markdown supplies only
    /// its rendered row text and soft-wrap metadata.
    pub fn rowSource(self: *const Document) ui.text_selection.RowSource {
        return .{ .context = self, .count = self.rows.len, .get = getRow };
    }

    fn getRow(context: *const anyopaque, allocator: Allocator, index: usize) !ui.text_selection.ProjectedRow {
        const self: *const Document = @ptrCast(@alignCast(context));
        return .{
            .text = try self.rowText(allocator, index),
            .info = self.rows[index].copy_info,
            .indent = self.rows[index].indent,
        };
    }

    pub fn rowCount(self: *const Document) usize {
        return self.rows.len;
    }

    pub fn maxScroll(self: *const Document, viewport_rows: usize, scroll_beyond_last_line: bool) usize {
        if (scroll_beyond_last_line) return self.rows.len -| 1;
        return self.rows.len -| viewport_rows;
    }

    pub fn anchorElement(self: *const Document, fragment: []const u8) ?*const Element {
        const value = if (fragment.len > 0 and fragment[0] == '#') fragment[1..] else fragment;
        if (value.len == 0) return null;
        var iterator = self.anchors.iterator();
        while (iterator.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, value)) {
                return &self.elements[entry.value_ptr.*];
            }
        }
        return null;
    }

    /// Reproject after a completed summary click. Rebuild before releasing
    /// the old layout so allocation failure leaves a consistent document.
    pub fn toggleDisclosure(self: *Document, content: *const markdown.Content, options: BuildOptions, row: usize, column: usize) !bool {
        if (row >= self.rows.len or self.rows[row].tag != .summary or
            column >= self.width or self.linkAt(row, column) != null) return false;
        const details = self.rows[row].details orelse return false;
        details.open = !details.open;
        errdefer details.open = !details.open;
        const next = try build(self.arena.child_allocator, content, self.width, options);
        self.deinit();
        self.* = next;
        return true;
    }

    pub fn linkAt(self: *const Document, row: usize, column: usize) ?[]const u8 {
        for (self.images) |image| {
            if (row >= image.row and row < image.row + image.rows and column >= image.col and column < image.col + image.cols)
                return image.href;
        }
        for (self.links) |link| {
            if (link.row == row and column >= link.start and column < link.end) return link.href;
        }
        return null;
    }
};

pub fn build(
    parent: Allocator,
    content: *const markdown.Content,
    width: usize,
    options: BuildOptions,
) !Document {
    const arena = try parent.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(parent);
    errdefer {
        arena.deinit();
        parent.destroy(arena);
    }
    const allocator = arena.allocator();

    // Reuse a per-line scratch arena for `ui.text_layout.layoutRun` and
    // temporary wrapping buffers so `Document.arena` keeps only the final
    // projected rows, elements, links, and images.
    var scratch_arena = std.heap.ArenaAllocator.init(parent);
    defer scratch_arena.deinit();

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(parent);
    var links: std.ArrayList(LinkHit) = .empty;
    defer links.deinit(parent);
    var images: std.ArrayList(ImagePlacement) = .empty;
    defer images.deinit(parent);
    var code_blocks: std.ArrayList(CodeBlock) = .empty;
    defer code_blocks.deinit(parent);
    var open_code_block: ?OpenCodeBlock = null;
    defer if (open_code_block) |*open| open.text.deinit(parent);
    const layout_width = @max(width, 1);
    var line_index: usize = 0;
    var table_index: usize = 0;
    while (line_index < content.lines.len) {
        if (!content.lines[line_index].visible()) {
            line_index += 1;
            continue;
        }
        while (table_index < content.tables.len and content.tables[table_index].start_line < line_index) : (table_index += 1) {}
        if (table_index < content.tables.len and content.tables[table_index].start_line == line_index) {
            try finishOpenCodeBlock(parent, allocator, parent, &rows, &code_blocks, &open_code_block);
            // Re-lay the table at the preview width: the parsed rows know
            // their min-content and max-content widths, so a table narrower
            // than the preview can fill it and a wider one wraps its cells.
            const table = content.tables[table_index];
            var table_lines: std.ArrayList(Line) = .empty;
            try markdown.appendTableLines(allocator, parent, &table_lines, table, layout_width);
            for (table_lines.items) |table_line| {
                _ = scratch_arena.reset(.retain_capacity);
                try appendLineRows(allocator, parent, scratch_arena.allocator(), &rows, &links, &images, table_line, layout_width, options);
            }
            line_index += table.line_count;
            table_index += 1;
            continue;
        }
        const line = content.lines[line_index];
        const is_code_block = line.block.kind == .code_block and line.block.id != 0;
        const is_mermaid = line.block.kind == .mermaid and line.block.id != 0;
        if (open_code_block != null and (!is_code_block or open_code_block.?.block.id != line.block.id)) {
            try finishOpenCodeBlock(parent, allocator, parent, &rows, &code_blocks, &open_code_block);
        }
        if (is_mermaid) {
            try appendMermaidPaddingRow(&rows, parent, line.block);
            const image_start = images.items.len;
            _ = scratch_arena.reset(.retain_capacity);
            try appendLineRows(allocator, parent, scratch_arena.allocator(), &rows, &links, &images, line, layout_width -| 2 * code_block_padding, options);
            for (images.items[image_start..]) |*placement| {
                placement.col += code_block_padding;
                placement.container_col += code_block_padding;
            }
            try appendMermaidPaddingRow(&rows, parent, line.block);
        } else if (is_code_block) {
            if (open_code_block == null) {
                const start_row = rows.items.len;
                try appendCodePaddingRow(&rows, parent, line.block);
                open_code_block = .{
                    .block = line.block,
                    .indent = options.prefixInset(line) + continuationWidth(line),
                    .start_row = start_row,
                    .content_start_row = rows.items.len,
                };
            }
            const code_line = try stripCodeBlockIndent(allocator, line);
            if (open_code_block.?.line_count > 0) try open_code_block.?.text.append(parent, '\n');
            try appendCodeLineText(parent, &open_code_block.?.text, code_line.spans);
            open_code_block.?.line_count += 1;
            const content_row_start = rows.items.len;
            const image_start = images.items.len;
            _ = scratch_arena.reset(.retain_capacity);
            try appendLineRows(allocator, parent, scratch_arena.allocator(), &rows, &links, &images, code_line, layout_width -| 2 * code_block_padding, options);
            for (rows.items[content_row_start..]) |*row| row.indent += code_block_padding;
            for (images.items[image_start..]) |*placement| placement.col += code_block_padding;
        } else {
            _ = scratch_arena.reset(.retain_capacity);
            try appendLineRows(allocator, parent, scratch_arena.allocator(), &rows, &links, &images, line, layout_width, options);
        }
        line_index += 1;
    }
    try finishOpenCodeBlock(parent, allocator, parent, &rows, &code_blocks, &open_code_block);

    var elements: std.ArrayList(Element) = .empty;
    defer elements.deinit(parent);
    try elements.append(parent, .{
        .line = -1,
        .top = 0,
        .height = 0,
        .content_top = 0,
        .content_height = 0,
        .source_end_line = -1,
        .block_id = 0,
    });

    var index: usize = 0;
    while (index < rows.items.len) {
        const block = rows.items[index].block;
        if (block.id == 0) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < rows.items.len and rows.items[index].block.id == block.id) : (index += 1) {}
        const end = index;
        const source_line: f64 = @floatFromInt(block.source_line);
        const source_end: f64 = @floatFromInt(block.source_end_line orelse block.source_line);
        const is_code = block.kind == .code_block;
        const is_mermaid = block.kind == .mermaid;
        var content_start = start;
        var content_end = end;
        if ((is_code or is_mermaid) and end - start >= 2 * code_block_padding) {
            content_start += code_block_padding;
            content_end -= code_block_padding;
        }
        try elements.append(parent, .{
            .line = source_line,
            .top = @floatFromInt(start),
            .height = @floatFromInt(end - start),
            .content_top = @floatFromInt(content_start),
            .content_height = @floatFromInt(content_end - content_start),
            .source_end_line = source_end,
            .block_id = block.id,
            .code = is_code,
            .kind = block.kind,
            .anchor = block.anchor,
        });
    }

    const owned_elements = try allocator.dupe(Element, elements.items);
    var anchors = std.StringHashMap(usize).init(allocator);
    for (owned_elements, 0..) |element, element_index| {
        if (element.anchor) |anchor| {
            const entry = try anchors.getOrPut(anchor);
            if (!entry.found_existing) entry.value_ptr.* = element_index;
        }
    }

    return .{
        .arena = arena,
        .rows = try allocator.dupe(Row, rows.items),
        .elements = owned_elements,
        .links = try allocator.dupe(LinkHit, links.items),
        .images = try allocator.dupe(ImagePlacement, images.items),
        .code_blocks = try allocator.dupe(CodeBlock, code_blocks.items),
        .anchors = anchors,
        .source_map = SourceLineMap(Element).init(owned_elements),
        .width = @max(width, 1),
    };
}

const OpenCodeBlock = struct {
    block: BlockInfo,
    indent: usize,
    start_row: usize,
    content_start_row: usize,
    line_count: usize = 0,
    text: std.ArrayList(u8) = .empty,
};

fn appendCodePaddingRow(rows: *std.ArrayList(Row), list_allocator: Allocator, block: BlockInfo) !void {
    try rows.append(list_allocator, .{
        .tag = .pre,
        .indent = code_block_padding,
        .block = block,
        .padding = true,
        .copy_info = .{ .decorative = true },
    });
}

fn appendMermaidPaddingRow(rows: *std.ArrayList(Row), list_allocator: Allocator, block: BlockInfo) !void {
    try rows.append(list_allocator, .{
        .block = block,
        .padding = true,
        .copy_info = .{ .decorative = true },
    });
}

fn finishOpenCodeBlock(
    parent: Allocator,
    arena: Allocator,
    list_allocator: Allocator,
    rows: *std.ArrayList(Row),
    code_blocks: *std.ArrayList(CodeBlock),
    open: *?OpenCodeBlock,
) !void {
    var current = open.* orelse return;
    const text = try arena.dupe(u8, current.text.items);
    const content_end_row = rows.items.len;
    current.text.deinit(parent);
    open.* = null;
    try appendCodePaddingRow(rows, list_allocator, current.block);
    try code_blocks.append(parent, .{
        .block_id = current.block.id,
        .indent = current.indent,
        .start_row = current.start_row,
        .content_start_row = current.content_start_row,
        .content_end_row = content_end_row,
        .end_row = rows.items.len,
        .text = text,
    });
}

/// Replace the shared renderer's two-space code-line indent prefix with the
/// preview's cell padding geometry.
fn stripCodeBlockIndent(allocator: Allocator, line: Line) !Line {
    var count: usize = 0;
    for (line.spans) |span| {
        if (!(span.role == .indent and span.is_code)) count += 1;
    }
    if (count == line.spans.len) return line;
    const spans = try allocator.alloc(Span, count);
    var index: usize = 0;
    for (line.spans) |span| {
        if (span.role == .indent and span.is_code) continue;
        spans[index] = span;
        index += 1;
    }
    var result = line;
    result.spans = spans;
    return result;
}

/// The code text for one source line, excluding block prefixes such as list
/// markers, quote bars and description indentation.
fn appendCodeLineText(allocator: Allocator, out: *std.ArrayList(u8), spans: []const Span) !void {
    var start: usize = 0;
    while (start < spans.len) : (start += 1) {
        switch (spans[start].role) {
            .marker, .quote, .indent, .disclosure => {},
            else => break,
        }
    }
    for (spans[start..]) |span| try out.appendSlice(allocator, span.text);
}

fn appendLineRows(
    allocator: Allocator,
    list_allocator: Allocator,
    scratch: Allocator,
    rows: *std.ArrayList(Row),
    links: *std.ArrayList(LinkHit),
    images: *std.ArrayList(ImagePlacement),
    line: Line,
    total_width: usize,
    options: BuildOptions,
) !void {
    const inset = options.prefixInset(line);
    const width = @max(total_width -| inset, 1);
    if (!line.rule and !line.no_wrap and hasDisplayableImage(line, options.images)) {
        try appendInlineRows(allocator, list_allocator, scratch, rows, links, images, line, width, inset, options);
        return;
    }
    if (line.rule) {
        const row_index = rows.items.len;
        try rows.append(list_allocator, .{
            .spans = line.spans,
            .continuation = line.continuation,
            .indent = line.indent,
            .rule = true,
            .block = line.block,
            .list_item = line.list_item,
            .tag = line.tag,
            .alignments = line.alignments,
            .details = line.details,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(list_allocator, links, row_index, inset, line.spans);
        return;
    }
    if (line.no_wrap or (!options.word_wrap and (line.block.kind == .code_block or line.tag == .pre))) {
        const row_index = rows.items.len;
        var copy_info: ui.text_selection.RowInfo = .{};
        if (line.table_row) |fragment| copy_info.decorative = switch (fragment.kind) {
            .top, .middle, .bottom => true,
            else => false,
        };
        try rows.append(list_allocator, .{
            .spans = line.spans,
            .continuation = line.continuation,
            .indent = inset,
            .no_wrap = true,
            .table_row = line.table_row,
            .block = line.block,
            .list_item = line.list_item,
            .tag = line.tag,
            .alignments = line.alignments,
            .details = line.details,
            .text_align = line.text_align,
            .background = line.background,
            .copy_info = copy_info,
        });
        try collectLinks(list_allocator, links, row_index, inset, line.spans);
        return;
    }

    if (markdown.canBorrowSingleRow(line, width)) {
        const row_index = rows.items.len;
        try rows.append(list_allocator, .{
            .spans = line.spans,
            .copy_info = .{ .join = .newline, .synthetic_prefix = 0 },
            .continuation = line.continuation,
            .indent = inset,
            .block = line.block,
            .list_item = line.list_item,
            .tag = line.tag,
            .alignments = line.alignments,
            .details = line.details,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(list_allocator, links, row_index, inset, line.spans);
        return;
    }

    var joins: std.ArrayList(ui.text_selection.Join) = .empty;
    const wrapped = try markdown.wrapLineWithJoinsScratch(allocator, scratch, line, width, &joins);
    for (wrapped, 0..) |spans, row_index_in_line| {
        const row_spans = if (row_index_in_line == 0)
            spans
        else
            try continuationRow(allocator, line, spans);
        const row_index = rows.items.len;
        try rows.append(list_allocator, .{
            .spans = row_spans,
            .copy_info = .{ .join = joins.items[row_index_in_line], .synthetic_prefix = if (row_index_in_line == 0) 0 else continuationWidth(line) },
            .continuation = line.continuation,
            .indent = inset,
            .block = line.block,
            .list_item = line.list_item,
            .tag = line.tag,
            .alignments = line.alignments,
            .details = line.details,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(list_allocator, links, row_index, inset, row_spans);
    }
}

fn hasDisplayableImage(line: Line, specs: []const ImageSpec) bool {
    for (line.spans) |span| {
        const image = span.image orelse continue;
        if (findSpec(specs, image.url) != null) return true;
    }
    return false;
}

fn findSpec(specs: []const ImageSpec, url: []const u8) ?*const ImageSpec {
    for (specs) |*spec| {
        if (std.mem.eql(u8, spec.url, url)) return spec;
    }
    return null;
}

/// The list marker or quote prefix is outside the wrapping width. Its first
/// line and continuation forms occupy the same columns on the text baseline.
fn appendInlineRows(
    allocator: Allocator,
    list_allocator: Allocator,
    scratch: Allocator,
    rows: *std.ArrayList(Row),
    links: *std.ArrayList(LinkHit),
    images: *std.ArrayList(ImagePlacement),
    line: Line,
    width: usize,
    inset: usize,
    options: BuildOptions,
) !void {
    const spans = line.spans[line.continuation.len..];
    const indent = continuationWidth(line);
    const available = @max(1, width -| indent);
    const Unit = ui.LayoutUnit;
    const prose = ui.TextStyle{ .overflow_wrap = .break_word };
    const leaves = try scratch.alloc(ui.text_layout.Leaf, spans.len);
    for (spans, leaves) |span, *leaf| {
        if (span.image) |image| {
            if (findSpec(options.images, image.url)) |spec| {
                const cells = image.size.fit(spec.width, spec.height, options.cell, available);
                leaf.* = .{ .atomic = .{
                    .width = Unit.fromUsize(cells.width),
                    .height = Unit.fromUsize(cells.height),
                    .baseline = Unit.fromUsize(cells.height),
                } };
                continue;
            }
        }
        leaf.* = span.inlineLeaf(prose);
    }
    const wrapped = try ui.text_layout.layoutRun(.{
        .allocator = scratch,
        .tables = &ui.linebreak.LineBreakTables.value(),
        .text_style = prose,
        .text_align = line.text_align,
        .max_width = Unit.fromUsize(available),
        .tab_size = 4,
        .origin_x = Unit.fromUsize(indent),
        .origin_y = Unit.zero,
    }, leaves);

    const start = rows.items.len;
    var join: ui.text_selection.Join = .newline;
    for (wrapped.lines, 0..) |box, index| {
        const baseline = start + box.y.snap() + box.text_top.snap();
        var projected: std.ArrayList(Span) = .empty;
        if (index == 0) try line.appendPrefix(scratch, &projected) else try projected.appendSlice(scratch, line.continuation);
        // Text and image placeholders share one cell coordinate system for
        // painting, selection, hit testing and scroll synchronization.
        var col = indent;
        for (box.segments) |segment| {
            const span = spans[segment.leaf_index];
            const x = segment.x.snap();
            const cells = segment.width.snap();
            if (x > col) try appendGap(allocator, scratch, &projected, x - col);
            switch (segment.kind) {
                .text => {
                    if (segment.text.len != 0) {
                        var part = span;
                        part.text = try allocator.dupe(u8, segment.text);
                        part.image = null;
                        try projected.append(scratch, part);
                        if (span.link) |href| {
                            if (href.len != 0) try links.append(list_allocator, .{ .row = baseline, .start = inset + x, .end = inset + x + cells, .href = href });
                        }
                    }
                },
                .atomic => {
                    const image = span.image.?;
                    try images.append(list_allocator, .{
                        .row = start + segment.y.snap(),
                        .col = inset + x,
                        .cols = cells,
                        .rows = segment.height.snap(),
                        .url = image.url,
                        .alt = image.alt,
                        .href = span.link,
                        .mermaid = image.mermaid,
                        .block_id = line.block.id,
                        .container_col = inset + indent,
                        .container_cols = available,
                        .padding = if (image.mermaid) code_block_padding else 0,
                    });
                    try appendGap(allocator, scratch, &projected, cells);
                },
                .edge => try projected.append(scratch, span),
            }
            col = x + cells;
        }
        const owned_projected = if (projected.items.len > 0) try allocator.dupe(Span, projected.items) else &[_]Span{};
        for (0..box.height.snap()) |_| {
            const is_baseline = rows.items.len == baseline;
            try rows.append(list_allocator, .{
                .spans = if (is_baseline) owned_projected else &.{},
                .block = line.block,
                .list_item = line.list_item,
                .tag = line.tag,
                .alignments = line.alignments,
                .details = line.details,
                .indent = inset,
                .background = line.background,
                .copy_info = .{
                    .join = join,
                    .synthetic_prefix = if (is_baseline and index != 0) indent else 0,
                },
            });
            join = .contiguous;
        }
        if (box.trailing_space) join = .space;
    }
}

fn appendGap(allocator: Allocator, scratch: Allocator, spans: *std.ArrayList(Span), cells: usize) !void {
    const spaces = try allocator.alloc(u8, cells);
    @memset(spaces, ' ');
    try spans.append(scratch, .{ .text = spaces });
}

fn continuationWidth(line: Line) usize {
    var width: usize = 0;
    for (line.continuation) |span| width += markdown.textWidth(span.text);
    return @max(width, line.indent);
}

fn continuationRow(allocator: Allocator, line: Line, spans: []const Span) ![]const Span {
    var continuation_width: usize = 0;
    for (line.continuation) |span| continuation_width += markdown.textWidth(span.text);
    const padding = line.indent -| continuation_width;
    const total = line.continuation.len + (if (padding > 0) @as(usize, 1) else 0) + spans.len;
    const result = try allocator.alloc(Span, total);
    var offset: usize = 0;
    @memcpy(result[offset .. offset + line.continuation.len], line.continuation);
    offset += line.continuation.len;
    if (padding > 0) {
        const spaces = try allocator.alloc(u8, padding);
        @memset(spaces, ' ');
        result[offset] = .{ .text = spaces };
        offset += 1;
    }
    @memcpy(result[offset .. offset + spans.len], spans);
    return result;
}

fn collectLinks(
    list_allocator: Allocator,
    links: *std.ArrayList(LinkHit),
    row: usize,
    inset: usize,
    spans: []const Span,
) !void {
    var column = inset;
    for (spans) |span| {
        const width = markdown.textWidth(span.text);
        if (span.link) |href| {
            if (href.len > 0) {
                try links.append(list_allocator, .{
                    .row = row,
                    .start = column,
                    .end = column + width,
                    .href = href,
                });
            }
        }
        column += width;
    }
}

test "previewDocument: blocks map to rows and source lines" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\# Title
        \\
        \\paragraph
        \\
        \\- item
    , .{});
    defer content.deinit();

    var document = try build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();

    try std.testing.expect(document.rowCount() > 0);
    try std.testing.expect(document.elements.len >= 4);
    const heading = document.elements[1];
    try std.testing.expectEqual(@as(f64, 0), heading.line);
    try std.testing.expectEqualStrings("title", heading.anchor.?);
}

test "previewDocument: an align=center wrapper centers its images" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\<div align="center">
        \\
        \\<img src="images/logo.jpg" alt="logo">
        \\
        \\</div>
        \\
        \\![left](images/other.png)
    , .{});
    defer content.deinit();

    const specs = [_]ImageSpec{
        .{ .url = "images/logo.jpg", .width = 80, .height = 40 },
        .{ .url = "images/other.png", .width = 80, .height = 40 },
    };
    var document = try build(std.testing.allocator, &content, 40, .{
        .images = &specs,
        .cell = .{ .width_px = 8, .height_px = 16 },
    });
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 2), document.images.len);
    for (document.images) |placement| {
        if (std.mem.eql(u8, placement.url, "images/logo.jpg")) {
            try std.testing.expectEqual(@as(usize, 10), placement.cols);
            try std.testing.expectEqual(@as(usize, 15), placement.col);
        } else if (std.mem.eql(u8, placement.url, "images/other.png")) {
            try std.testing.expectEqual(@as(usize, 0), placement.col);
        } else {
            return error.UnexpectedImage;
        }
    }
}

test "previewDocument: a table is laid out once" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\| Path | Role |
        \\| --- | --- |
        \\| a | one |
        \\| b | two |
    , .{});
    defer content.deinit();
    try std.testing.expectEqual(@as(usize, 1), content.tables.len);
    // The original parse-time lines are all skipped; only the re-laid table
    // is emitted, so the header does not appear twice.
    try std.testing.expect(content.tables[0].line_count >= 6);

    var document = try build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();
    var headers: usize = 0;
    for (0..document.rows.len) |row_index| {
        const text = try document.rowText(std.testing.allocator, row_index);
        defer std.testing.allocator.free(text);
        if (std.mem.indexOf(u8, text, "Path") != null and std.mem.indexOf(u8, text, "Role") != null) headers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), headers);
}

test "previewDocument: table borders stay out of row text and copy" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\| Tool | Score |
        \\| --- | ---: |
        \\| alpha | 31 |
    , .{});
    defer content.deinit();
    var document = try build(t.allocator, &content, 30, .{});
    defer document.deinit();

    var saw_decorative = false;
    var saw_header = false;
    for (document.rows, 0..) |row, row_index| {
        const text = try document.rowText(t.allocator, row_index);
        defer t.allocator.free(text);
        try t.expect(std.mem.indexOfAny(u8, text, "┌┬┐├┼┤└┴┘─│") == null);
        if (row.table_row) |fragment| {
            switch (fragment.kind) {
                .top, .middle, .bottom => {
                    saw_decorative = true;
                    try t.expect(row.copy_info.decorative);
                },
                .header => {
                    saw_header = true;
                    try t.expect(!row.copy_info.decorative);
                },
                .body => try t.expect(!row.copy_info.decorative),
            }
        }
    }
    try t.expect(saw_decorative);
    try t.expect(saw_header);

    var projection: ui.text_selection.Projection = .{};
    projection.selection.begin(.{ .row = 0, .column = 0 }, false);
    projection.selection.update(.{ .row = document.rows.len - 1, .column = std.math.maxInt(usize) });
    const copied = try projection.copyText(document.rowSource(), t.allocator);
    defer t.allocator.free(copied);
    try t.expect(std.mem.indexOfAny(u8, copied, "┌┬┐├┼┤└┴┘─│") == null);
    try t.expect(std.mem.indexOf(u8, copied, "Tool") != null);
    try t.expect(std.mem.indexOf(u8, copied, "alpha") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, copied, "\n"));
}

test "previewDocument: tables fill the preview width" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\| Editor | Notes |
        \\|---|---|
        \\| TextMate highlighting and VS Code themes, soft wrap, folding and a long tail | short |
    , .{});
    defer content.deinit();
    try std.testing.expectEqual(@as(usize, 1), content.tables.len);

    const widths = [_]usize{ 60, 120, 34 };
    for (widths) |width| {
        var document = try build(std.testing.allocator, &content, width, .{});
        defer document.deinit();

        var saw_marker = false;
        var table_width: ?usize = null;
        for (0..document.rows.len) |row_index| {
            const text = try document.rowText(std.testing.allocator, row_index);
            defer std.testing.allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "…") == null or saw_marker);
            if (std.mem.indexOf(u8, text, "…") != null) saw_marker = true;
            try std.testing.expect(std.mem.indexOfAny(u8, text, "┌┬┐├┼┤└┴┘─│") == null);
            if (document.rows[row_index].table_row) |fragment| {
                var total: usize = 1;
                for (fragment.widths) |column_width| total += column_width + 3;
                if (table_width) |expected| {
                    try std.testing.expectEqual(expected, total);
                } else table_width = total;
            }
        }
        // The table grid fills the preview's content width exactly.
        try std.testing.expectEqual(width, table_width.?);
    }
}

test "previewDocument: narrow tables keep short columns near their content width" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\| Tests | What they verify |
        \\| --- | --- |
        \\| Two-factor authentication | The enrolled agent reaches verification and signs in with a valid authenticator code. |
        \\| Password policy | Expiration, minimum length, weak and reused passwords, wrong-password rejection, lockout and administrator unlock in cleanup. |
    , .{});
    defer content.deinit();
    var document = try build(t.allocator, &content, 52, .{});
    defer document.deinit();

    var widths: ?[]const usize = null;
    for (document.rows) |row| {
        if (row.table_row) |fragment| {
            widths = fragment.widths;
            break;
        }
    }
    try t.expectEqualSlices(usize, &.{ 16, 29 }, widths orelse return error.TestUnexpectedResult);
}

test "previewDocument: a quoted table re-lays inside its prefix" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\> | Name | Notes |
        \\> |---|---|
        \\> | alpha | a long note that has to wrap inside the quoted table column |
    , .{});
    defer content.deinit();
    try std.testing.expectEqual(@as(usize, 1), content.tables.len);
    try std.testing.expect(content.tables[0].line_count > 0);

    var document = try build(std.testing.allocator, &content, 48, .{});
    defer document.deinit();
    var table_width: ?usize = null;
    for (document.rows) |row| {
        if (row.table_row) |fragment| {
            var total: usize = 1;
            for (fragment.widths) |column_width| total += column_width + 3;
            table_width = total;
        }
    }
    // The two-cell quote prefix plus the box grid fill the width.
    try std.testing.expectEqual(@as(usize, 48), table_width.? + 2);
}

test "previewDocument: links survive wrapping and heading anchors are indexed" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io, "# Usage\n\nsee [the section](#usage) for details", .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 14, .{});
    defer document.deinit();

    try std.testing.expect(document.anchors.contains("usage"));
    var saw_link = false;
    for (document.links) |link| {
        if (std.mem.eql(u8, link.href, "#usage")) saw_link = true;
    }
    try std.testing.expect(saw_link);
    try std.testing.expect(document.anchorElement("#USAGE") != null);
}

test "previewDocument: long lines wrap and keep block geometry" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io, "one two three four five six seven eight nine ten", .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 10, .{});
    defer document.deinit();
    try std.testing.expect(document.rowCount() > 1);
    try std.testing.expect(document.elements[1].height > 1);
}

test "previewDocument: Quick Open icons share the list marker, link and shortcut row" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\- <img src="linux.png" width=16 height=16/> <a href="https://example.com/linux">Linux</a> `Ctrl+P`
        \\- <img src="apple.ico" width=16 height=16/> <a href="https://example.com/mac">macOS</a> `⌘P`
        \\- <img src="windows.ico" width=16 height=16/> <a href="https://example.com/win">Windows</a> `Ctrl+P`
    , .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 40, .{ .images = &.{
        .{ .url = "linux.png", .width = 64, .height = 64 },
        .{ .url = "apple.ico", .width = 64, .height = 64 },
        .{ .url = "windows.ico", .width = 128, .height = 128 },
    } });
    defer document.deinit();
    try std.testing.expectEqual(3, document.images.len);
    try std.testing.expectEqual(3, document.rowCount());
    for (document.images, 0..) |icon, index| {
        try std.testing.expectEqual(index, icon.row);
        try std.testing.expectEqual(2, icon.col);
        try std.testing.expectEqual(2, icon.cols);
        try std.testing.expectEqual(1, icon.rows);
    }
    const text = try document.rowText(std.testing.allocator, 0);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("•    Linux Ctrl+P", text);
    try std.testing.expect(document.linkAt(0, 4) == null);
    try std.testing.expectEqualStrings("https://example.com/linux", document.linkAt(0, 5).?);
    try std.testing.expect(document.linkAt(0, 10) == null);
}

test "previewDocument: an HTML width scales the auto height before cell rounding" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\<img src="images/logo.jpg" alt="logo" width="300">
    , .{});
    defer content.deinit();

    const specs = [_]ImageSpec{.{
        .url = "images/logo.jpg",
        .width = 80,
        .height = 40,
    }};
    var document = try build(std.testing.allocator, &content, 40, .{
        .images = &specs,
        .cell = .{ .width_px = 8, .height_px = 16 },
    });
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 1), document.images.len);
    // 300 × 150 pixels in 8 × 16 cells.
    try std.testing.expectEqual(38, document.images[0].cols);
    try std.testing.expectEqual(10, document.images[0].rows);
}

test "previewDocument: text shares the baseline of a tall linked image" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\before [![shot](images/shot.png)](https://example.com/) after
        \\
        \\paragraph
    , .{});
    defer content.deinit();

    const specs = [_]ImageSpec{.{
        .url = "images/shot.png",
        .width = 80,
        .height = 40,
    }};
    var document = try build(std.testing.allocator, &content, 40, .{
        .images = &specs,
        .cell = .{ .width_px = 8, .height_px = 16 },
    });
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 1), document.images.len);
    const placement = document.images[0];
    try std.testing.expectEqual(@as(usize, 10), placement.cols);
    try std.testing.expectEqual(@as(usize, 3), placement.rows);
    try std.testing.expectEqual(0, placement.row);
    try std.testing.expectEqual(7, placement.col);
    for (placement.row..placement.row + placement.rows) |row| {
        try std.testing.expect(document.linkAt(row, placement.col - 1) == null);
        try std.testing.expectEqualStrings("https://example.com/", document.linkAt(row, placement.col).?);
        try std.testing.expectEqualStrings("https://example.com/", document.linkAt(row, placement.col + placement.cols - 1).?);
        try std.testing.expect(document.linkAt(row, placement.col + placement.cols) == null);
        try std.testing.expectEqual(document.elements[1].block_id, document.rows[row].block.id);
    }
    // The preview publishes the upstream `src` and `alt` attributes on the
    // image element, including the alt-text fallback.
    try std.testing.expectEqualStrings("images/shot.png", placement.url);
    try std.testing.expectEqualStrings("shot", placement.alt);

    try std.testing.expectEqual(@as(f64, 3), document.elements[1].height);
    const text = try document.rowText(std.testing.allocator, 2);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("before            after", text);
}

test "previewDocument: a list wraps around an atomic image and keeps its hanging indent" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\- abc [![icon](img)](icon-link) [more](text-link)
    , .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 8, .{
        .images = &.{.{ .url = "img", .width = 32, .height = 16 }},
    });
    defer document.deinit();
    try std.testing.expectEqual(3, document.rowCount());
    try std.testing.expectEqual(1, document.images[0].row);
    try std.testing.expectEqual(2, document.images[0].col);
    try std.testing.expectEqualStrings("icon-link", document.linkAt(1, 2).?);
    try std.testing.expectEqualStrings("text-link", document.linkAt(2, 2).?);
    try std.testing.expectEqual(ui.text_selection.Join.space, document.rows[2].copy_info.join);
    try std.testing.expectEqual(2, document.rows[2].copy_info.synthetic_prefix);
    const text = try document.rowText(std.testing.allocator, 2);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("  more", text);
}

test "previewDocument: centered images share a line with text and align at the bottom" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\<p align="center"><img src="one" height="16"> <a href="link">ok</a> <img src="two" width="32"></p>
    , .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 20, .{ .images = &.{
        .{ .url = "one", .width = 128, .height = 128 },
        .{ .url = "two", .width = 64, .height = 64 },
    } });
    defer document.deinit();
    try std.testing.expectEqual(2, document.rowCount());
    try std.testing.expectEqual(2, document.images.len);
    try std.testing.expectEqual(5, document.images[0].col);
    try std.testing.expectEqual(1, document.images[0].row);
    try std.testing.expectEqual(11, document.images[1].col);
    try std.testing.expectEqual(0, document.images[1].row);
    try std.testing.expectEqualStrings("link", document.linkAt(1, 8).?);
}

test "previewDocument: Mermaid images are centered without code-block chrome" {
    const renderer = struct {
        fn lookup(_: *anyopaque, source: []const u8) ?markdown.Rendered {
            return if (std.mem.eql(u8, source, "A --> B"))
                .{ .image = "data:image/svg+xml;base64,PHN2Zy8+" }
            else
                null;
        }
    };
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io,
        \\before
        \\
        \\```mermaid
        \\A --> B
        \\```
        \\
        \\after
    , .{ .mermaid = .{ .context = undefined, .lookup = renderer.lookup } });
    defer content.deinit();

    var document = try build(std.testing.allocator, &content, 40, .{
        .images = &.{.{ .url = "data:image/svg+xml;base64,PHN2Zy8+", .width = 80, .height = 40 }},
        .cell = .{ .width_px = 8, .height_px = 16 },
    });
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 0), document.code_blocks.len);
    try std.testing.expectEqual(@as(usize, 1), document.images.len);
    const placement = document.images[0];
    try std.testing.expect(placement.mermaid);
    try std.testing.expect(placement.block_id != 0);
    try std.testing.expectEqual(@as(usize, 3), placement.row);
    try std.testing.expectEqual(@as(usize, 15), placement.col);
    try std.testing.expectEqual(@as(usize, 10), placement.cols);
    try std.testing.expectEqual(@as(usize, 3), placement.rows);
    try std.testing.expectEqual(@as(usize, 1), placement.padding);
    try std.testing.expectEqual(@as(usize, 1), placement.container_col);
    try std.testing.expectEqual(@as(usize, 38), placement.container_cols);
    var saw_mermaid = false;
    for (document.elements) |element| {
        if (element.kind == .mermaid) {
            saw_mermaid = true;
            try std.testing.expect(!element.code);
            try std.testing.expectEqual(@as(f64, 5), element.height);
            try std.testing.expectEqual(@as(f64, 3), element.content_top);
            try std.testing.expectEqual(@as(f64, 3), element.content_height);
        }
    }
    try std.testing.expect(saw_mermaid);
}

test "previewDocument: images without a catalog spec keep their alt text" {
    var content = try markdown.parseDocument(std.testing.allocator, std.testing.io, "![alttext](missing.png)", .{});
    defer content.deinit();
    var document = try build(std.testing.allocator, &content, 40, .{});
    defer document.deinit();
    try std.testing.expectEqual(@as(usize, 0), document.images.len);
    var saw_alt = false;
    for (document.rows) |row| {
        for (row.spans) |span| {
            if (std.mem.indexOf(u8, span.text, "alttext") != null) saw_alt = true;
        }
    }
    try std.testing.expect(saw_alt);
}

test "markdown selection flashes copied prose across wraps without introducing line breaks" {
    const a = std.testing.allocator;
    var content = try markdown.parseDocument(a, std.testing.io, "alpha beta gamma extraordinarilylongword", .{});
    defer content.deinit();
    var document = try build(a, &content, 10, .{});
    defer document.deinit();
    var projection: ui.text_selection.Projection = .{};
    projection.selection.begin(.{ .row = 0, .column = 0 }, false);
    projection.selection.update((try ui.text_selection.Projection.positionAt(document.rowSource(), a, document.rows.len - 1, 100)).?);
    const Probe = struct {
        fn write(_: *anyopaque, text: []const u8) !void {
            try std.testing.expectEqualStrings("alpha beta gamma extraordinarilylongword", text);
        }
        fn repaint(_: *anyopaque) void {}
    };
    var runtime = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    defer projection.clear();
    const event: ui.KeyEvent = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const feedback: ui.SelectionFlash.Feedback = .{ .host = .{
        .scheduler = &runtime,
        .repaint = .{ .context = &projection, .notify = Probe.repaint },
    } };
    projection.feedback = feedback;
    try std.testing.expect(try projection.handleKey(document.rowSource(), a, &event, .{ .context = &projection, .write = Probe.write }));
    // Mount just one continuation row after copying the entire document.
    // Moving the selection must leave the copy highlight on this row.
    projection.selection.begin(.{ .row = 0, .column = 0 }, false);
    var surface = try ui.Window.init(a, .{ .cols = 10, .rows = 1 });
    defer surface.deinit();
    const doc = surface.document();
    const row = try doc.createElement(.div);
    try row.setStyle(.{ .user_select = .text });
    doc.setRoot(row);
    const text = try document.rowText(a, 1);
    defer a.free(text);
    _ = try row.appendText(text);
    const normal: ui.Color = .{ .r = 0, .g = 0, .b = 0 };
    try projection.paintProjectedRow(row, 1, 0, 10, normal, document.rows[1].copy_info);
    try surface.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(feedback.colors.background), surface.grid().bg[0]);
}

test "previewDocument: html alignment and background rows" {
    const testing = std.testing;
    var content = try markdown.parseDocument(testing.allocator, testing.io, "<div align=\"center\" style=\"background-color:#112233\">shaded</div>", .{});
    defer content.deinit();
    var document = try build(testing.allocator, &content, 30, .{});
    defer document.deinit();

    var found = false;
    for (document.rows) |row| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (row.spans) |span| try text.appendSlice(testing.allocator, span.text);
        if (std.mem.indexOf(u8, text.items, "shaded") == null) continue;
        found = true;
        try testing.expectEqual(ui.TextAlign.center, row.text_align);
        try testing.expectEqual(ui.Color{ .r = 0x11, .g = 0x22, .b = 0x33 }, row.background.?);
    }
    try testing.expect(found);
}

test "markdownPreviewDocument: a viewport starting on a continuation keeps the correct list ancestors" {
    const testing = std.testing;
    var content = try markdown.parseDocument(testing.allocator, testing.io,
        \\<ol start="9"><li>first</li><li>two words<ul><li>sub</li></ul></li><li>end</li></ol>
    , .{});
    defer content.deinit();
    var document = try build(testing.allocator, &content, 10, .{});
    defer document.deinit();

    const expected = [_][]const u8{ " 9. first", "10. two", "    words", "    ◦ sub", "11. end" };
    try testing.expectEqual(expected.len, document.rowCount());
    for (expected, 0..) |label, i| {
        const text = try document.rowText(testing.allocator, i);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(label, text);
    }
    try testing.expectEqual(document.rows[1].list_item, document.rows[2].list_item);

    var doc = try ui.Document.init(testing.allocator, .{ .cols = 10, .rows = 3 });
    defer doc.deinit();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var lists: markdown.ListDom = .{};
    const visible = try lists.parentFor(root, document.rows[2].list_item);
    try testing.expectEqualStrings("10", visible.parent.?.getAttribute("start").?);
    const nested = try lists.parentFor(root, document.rows[3].list_item);
    try testing.expectEqual(visible, nested.parent.?.parent.?);
    const last = try lists.parentFor(root, document.rows[4].list_item);
    try testing.expectEqual(last, visible.nextSibling().?);
}

// Check blank cells too. The presented grid's rowText omits unpainted padding.
fn expectProjectedCells(window: *ui.Window, text: []const u8) !void {
    const grid = window.grid();
    var offset: usize = 0;
    for (0..grid.cols) |column| {
        const actual = grid.cluster[grid.index(column, 0)];
        const expected = if (offset == text.len) ' ' else blk: {
            const decoded = ui.dom.decodeAt(text, offset);
            offset += decoded.len;
            break :blk decoded.cp;
        };
        try std.testing.expectEqual(@as(u32, expected), if (actual == 0) @as(u32, ' ') else actual);
    }
    try std.testing.expectEqual(text.len, offset);
}

test "previewDocument: keycap edges and footnote links align with visible text" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\Press <kbd>Ctrl</kbd> [go](#usage) here[^a]
        \\
        \\[^a]: Note
    , .{});
    defer content.deinit();
    var document = try build(t.allocator, &content, 40, .{});
    defer document.deinit();
    const text = try document.rowText(t.allocator, 0);
    defer t.allocator.free(text);
    try t.expectEqualStrings("Press  Ctrl  go here[a]", text);
    try t.expectEqualStrings("#usage", document.linkAt(0, 13).?);
    try t.expectEqualStrings("#fn-a", document.linkAt(0, 21).?);
    try t.expect(document.anchorElement("#fn-a") != null);
    var window = try ui.Window.init(t.allocator, .{ .cols = 40, .rows = 5 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var renderer: markdown.Dom = .{};
    for (document.rows) |row| {
        const mounted = try renderer.mount(root, row, row.spans, .{ .white_space = .pre, .height = .{ .cells = 1 } }, markdown.rule_color);
        try mounted.append();
    }
    try window.paintFrame();
    try expectProjectedCells(&window, text);
}

test "previewDocument: mounting a visible table row keeps list and cell ancestors" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\- List
        \\
        \\  | Tool | Score |
        \\  | --- | ---: |
        \\  | [alpha](#alpha) | 31 |
    , .{});
    defer content.deinit();
    var document = try build(t.allocator, &content, 26, .{});
    defer document.deinit();
    try t.expectEqual(1, document.links.len);
    const link = document.links[0];
    const row = document.rows[link.row];
    try t.expect(row.table_row != null and row.list_item != null);
    var window = try ui.Window.init(t.allocator, .{ .cols = 26, .rows = 1 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    var renderer: markdown.Dom = .{};
    const mounted = try renderer.mount(root, row, row.spans, .{ .white_space = .pre }, markdown.rule_color);
    try mounted.append();
    try window.paintFrame();
    try t.expect(root.firstChild().?.isTag(.ul));
    try t.expect(mounted.body.isTag(.tr));
    const anchor = mounted.body.firstChild().?.firstChild().?;
    try t.expect(anchor.isTag(.a));
    try t.expectEqual(link.start, anchor.boundingRect().x.snap());
    const projected = try document.rowText(t.allocator, link.row);
    defer t.allocator.free(projected);
    try t.expect(std.mem.indexOf(u8, projected, "alpha") != null);
    try t.expect(std.mem.indexOfAny(u8, projected, "┌┬┐├┼┤└┴┘─│") == null);
}

test "markdownPreviewDocument: nested disclosures remember their state and summary links take precedence" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\<details open><summary><a href="https://example.org">Outer</a></summary><details><summary>Inner</summary><p>Contents</p></details></details>
    , .{});
    defer content.deinit();
    var doc = try build(t.allocator, &content, 40, .{});
    defer doc.deinit();
    try t.expect(doc.linkAt(0, 2) != null);
    try t.expect(!try doc.toggleDisclosure(&content, .{}, 0, 2));
    const inner = doc.rowCount() - 1;
    try t.expect(try doc.toggleDisclosure(&content, .{}, inner, 0));
    const expanded_rows = doc.rowCount();
    try t.expect(expanded_rows > inner + 1);
    try t.expect(try doc.toggleDisclosure(&content, .{}, 0, 0));
    try t.expectEqual(1, doc.rowCount());
    try t.expect(try doc.toggleDisclosure(&content, .{}, 0, 0));
    try t.expectEqual(expanded_rows, doc.rowCount());
    const body = try doc.rowText(t.allocator, expanded_rows - 1);
    defer t.allocator.free(body);
    try t.expectEqualStrings("Contents", body);
}

test "markdownPreviewDocument: a wrapped summary has one marker and both rows toggle it" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\<details><summary>Show notes</summary><p>Body</p></details>
    , .{});
    defer content.deinit();
    var doc = try build(t.allocator, &content, 8, .{});
    defer doc.deinit();
    try t.expectEqual(2, doc.rowCount());
    var window = try ui.Window.init(t.allocator, .{ .cols = 8, .rows = 3 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);
    var renderer: markdown.Dom = .{};
    for (doc.rows) |row| {
        const mounted = try renderer.mount(root, row, row.spans, .{ .height = .{ .cells = 1 }, .white_space = .pre }, markdown.rule_color);
        try mounted.append();
    }
    try window.paintFrame();
    for ([_][]const u8{ "▸ Show", "  notes" }, 0..) |expected, i| {
        // rowText omits unpainted cells. Check the marker gutter and
        // continuation indent at their actual columns in the grid.
        const grid = window.grid();
        var chars = (try std.unicode.Utf8View.init(expected)).iterator();
        for (0..grid.cols) |x| {
            const cell = grid.cluster[grid.index(x, i)];
            try t.expectEqual(@as(u32, chars.nextCodepoint() orelse ' '), if (cell == 0) @as(u32, ' ') else cell);
        }
        const projected = try doc.rowText(t.allocator, i);
        defer t.allocator.free(projected);
        try t.expectEqualStrings(expected, projected);
    }
    try t.expect(try doc.toggleDisclosure(&content, .{}, 1, 3));
    try t.expect(doc.rowCount() > 2);
    try t.expect(try doc.toggleDisclosure(&content, .{}, 0, 0));
    try t.expectEqual(2, doc.rowCount());
}

test "markdownPreviewDocument: compact Span layout and zero-leak scratch arena on large document" {
    const t = std.testing;
    // Guard against regressing `Span` back to embedding 360-byte `ui.Style` + 80-byte `Image`.
    try t.expect(@sizeOf(markdown.Span) <= 104);

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    for (0..64) |i| {
        try src.print(t.allocator, "## Heading {d}\n\nShort line.\n\nA longer paragraph with [a link](https://example.org/{d}) and `inline code` that wraps across sixty-five columns cleanly.\n\n```zig\nconst x: usize = {d};\n```\n\n", .{ i, i, i });
    }
    var content = try markdown.parseDocument(t.allocator, t.io, src.items, .{});
    defer content.deinit();
    var doc = try build(t.allocator, &content, 65, .{});
    defer doc.deinit();

    try t.expect(doc.rowCount() > 200);
    try t.expectEqual(@as(usize, 64), doc.links.len);
}

test "previewDocument: code blocks get one-cell padding and copy text" {
    const t = std.testing;
    var content = try markdown.parseDocument(t.allocator, t.io,
        \\before
        \\
        \\```zig
        \\const a = 1;
        \\
        \\const b = 2;
        \\```
        \\
        \\after
    , .{});
    defer content.deinit();
    var document = try build(t.allocator, &content, 24, .{});
    defer document.deinit();

    try t.expectEqual(@as(usize, 1), document.code_blocks.len);
    const block = document.code_blocks[0];
    try t.expectEqualStrings("const a = 1;\n\nconst b = 2;", block.text);
    try t.expectEqual(block.start_row + 1, block.content_start_row);
    try t.expectEqual(block.content_start_row + 3, block.content_end_row);
    try t.expectEqual(block.content_end_row + 1, block.end_row);
    try t.expect(document.rows[block.start_row].padding);
    try t.expect(document.rows[block.end_row - 1].padding);
    try t.expect(document.rows[block.start_row].copy_info.decorative);

    const top_text = try document.rowText(t.allocator, block.start_row);
    defer t.allocator.free(top_text);
    try t.expectEqualStrings("", top_text);
    const first = try document.rowText(t.allocator, block.content_start_row);
    defer t.allocator.free(first);
    try t.expectEqualStrings("const a = 1;", first);
    const second = try document.rowText(t.allocator, block.content_start_row + 1);
    defer t.allocator.free(second);
    try t.expectEqualStrings("", second);
    const third = try document.rowText(t.allocator, block.content_start_row + 2);
    defer t.allocator.free(third);
    try t.expectEqualStrings("const b = 2;", third);
    try t.expectEqual(@as(usize, code_block_padding), document.rows[block.content_start_row].indent);

    var found_code_element = false;
    for (document.elements) |element| {
        if (element.block_id != block.block_id) continue;
        found_code_element = true;
        try t.expect(element.code);
        try t.expectEqual(@as(f64, @floatFromInt(block.start_row)), element.top);
        try t.expectEqual(@as(f64, 5), element.height);
        try t.expectEqual(@as(f64, @floatFromInt(block.content_start_row)), element.content_top);
        try t.expectEqual(@as(f64, 3), element.content_height);
    }
    try t.expect(found_code_element);

    // Selecting the code rows copies the decoded text without the padding
    // rows or the renderer's synthetic indent.
    var projection: ui.text_selection.Projection = .{};
    projection.selection.begin(.{ .row = block.content_start_row, .column = 0 }, false);
    projection.selection.update(.{ .row = block.content_end_row - 1, .column = std.math.maxInt(usize) });
    const selected = try projection.copyText(document.rowSource(), t.allocator);
    defer t.allocator.free(selected);
    try t.expectEqualStrings(block.text, selected);
}
