//! Terminal layout projection for the Markdown preview.
//!
//! The portable source of this behavior is
//! `vscode/extensions/markdown-language-features/preview/documentRenderer.ts`
//! plus the block geometry used by `preview-src/scroll-sync.ts`. Upstream
//! renders HTML blocks with `code-line`/`data-line` attributes and reads their
//! DOM rectangles. Here the renderer's block metadata is wrapped into cell rows
//! and grouped into `Element`s with the same geometry contract: `top`,
//! `height`, `line`, and code content bounds.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("ui");
const markdown = @import("../../../../editor/common/markdown/markdownTerminalRenderer.zig");
const Span = markdown.Span;
const Line = markdown.Line;
const BlockInfo = markdown.BlockInfo;
const BlockKind = markdown.BlockKind;
const SourceLineMap = @import("./sourceLineMap.zig").SourceLineMap;

pub const Row = struct {
    spans: []const Span = &.{},
    continuation: []const Span = &.{},
    indent: usize = 0,
    rule: bool = false,
    no_wrap: bool = false,
    block: BlockInfo = .{},
    copy_info: ui.text_selection.RowInfo = .{},
    /// Raw HTML alignment (`align`/`text-align`) for this row.
    text_align: ui.TextAlign = .left,
    /// Row background from a raw HTML block container (document mode).
    background: ?ui.Color = null,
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

pub const CellSize = struct {
    width_px: usize = 8,
    height_px: usize = 16,
};

pub const BuildOptions = struct {
    images: []const ImageSpec = &.{},
    cell: CellSize = .{},
};

/// A block of rows reserved for an image. `row` is the document row of the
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
};

pub const Document = struct {
    arena: *std.heap.ArenaAllocator,
    rows: []Row,
    elements: []Element,
    links: []LinkHit,
    images: []ImagePlacement,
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
    pub fn rowSource(self: *const Document, indented: bool) ui.text_selection.RowSource {
        return .{ .context = self, .count = self.rows.len, .get = if (indented) getIndentedRow else getRow };
    }

    fn getRow(context: *const anyopaque, allocator: Allocator, index: usize) !ui.text_selection.ProjectedRow {
        const self: *const Document = @ptrCast(@alignCast(context));
        return .{ .text = try self.rowText(allocator, index), .info = self.rows[index].copy_info };
    }

    fn getIndentedRow(context: *const anyopaque, allocator: Allocator, index: usize) !ui.text_selection.ProjectedRow {
        const self: *const Document = @ptrCast(@alignCast(context));
        var row = try getRow(context, allocator, index);
        row.indent = self.rows[index].indent;
        return row;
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

    var rows = std.array_list.Managed(Row).init(allocator);
    var links = std.array_list.Managed(LinkHit).init(allocator);
    var images = std.array_list.Managed(ImagePlacement).init(allocator);
    const layout_width = @max(width, 1);
    var line_index: usize = 0;
    var table_index: usize = 0;
    while (line_index < content.lines.len) {
        while (table_index < content.tables.len and content.tables[table_index].start_line < line_index) : (table_index += 1) {}
        if (table_index < content.tables.len and content.tables[table_index].start_line == line_index) {
            // Re-lay the table at the preview width: the parsed rows know
            // their min-content and max-content widths, so a table narrower
            // than the preview can fill it and a wider one wraps its cells.
            const table = content.tables[table_index];
            const widths = try markdown.resolveTableWidths(allocator, table, layout_width);
            var table_lines: std.ArrayList(Line) = .empty;
            try markdown.appendTableLines(allocator, &table_lines, table, widths);
            for (table_lines.items) |table_line| {
                try appendLineRows(allocator, &rows, &links, &images, table_line, layout_width, options);
            }
            line_index += table.line_count;
            table_index += 1;
            continue;
        }
        try appendLineRows(allocator, &rows, &links, &images, content.lines[line_index], layout_width, options);
        line_index += 1;
    }

    var elements = std.array_list.Managed(Element).init(allocator);
    try elements.append(.{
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
        try elements.append(.{
            .line = source_line,
            .top = @floatFromInt(start),
            .height = @floatFromInt(end - start),
            .content_top = @floatFromInt(start),
            .content_height = @floatFromInt(end - start),
            .source_end_line = source_end,
            .block_id = block.id,
            .code = block.kind == .code_block,
            .kind = block.kind,
            .anchor = block.anchor,
        });
    }

    const owned_elements = try elements.toOwnedSlice();
    var anchors = std.StringHashMap(usize).init(allocator);
    for (owned_elements, 0..) |element, element_index| {
        if (element.anchor) |anchor| {
            const entry = try anchors.getOrPut(anchor);
            if (!entry.found_existing) entry.value_ptr.* = element_index;
        }
    }

    return .{
        .arena = arena,
        .rows = try rows.toOwnedSlice(),
        .elements = owned_elements,
        .links = try links.toOwnedSlice(),
        .images = try images.toOwnedSlice(),
        .anchors = anchors,
        .source_map = SourceLineMap(Element).init(owned_elements),
        .width = @max(width, 1),
    };
}

fn appendLineRows(
    allocator: Allocator,
    rows: *std.array_list.Managed(Row),
    links: *std.array_list.Managed(LinkHit),
    images: *std.array_list.Managed(ImagePlacement),
    line: Line,
    width: usize,
    options: BuildOptions,
) !void {
    if (!line.rule and !line.no_wrap and hasDisplayableImage(line, options.images)) {
        try appendLineSegments(allocator, rows, links, images, line, width, options);
        return;
    }
    if (line.rule) {
        const row_index = rows.items.len;
        try rows.append(.{
            .spans = line.spans,
            .continuation = line.continuation,
            .indent = line.indent,
            .rule = true,
            .block = line.block,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(allocator, links, row_index, line.spans);
        return;
    }
    if (line.no_wrap) {
        const row_index = rows.items.len;
        try rows.append(.{
            .spans = line.spans,
            .continuation = line.continuation,
            .indent = line.indent,
            .no_wrap = true,
            .block = line.block,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(allocator, links, row_index, line.spans);
        return;
    }

    var joins: std.ArrayList(ui.text_selection.Join) = .empty;
    const wrapped = try markdown.wrapLineWithJoins(allocator, line, width, &joins);
    for (wrapped, 0..) |spans, row_index_in_line| {
        const row_spans = if (row_index_in_line == 0)
            spans
        else
            try continuationRow(allocator, line, spans);
        const row_index = rows.items.len;
        try rows.append(.{
            .spans = row_spans,
            .copy_info = .{ .join = joins.items[row_index_in_line], .synthetic_prefix = if (row_index_in_line == 0) 0 else continuationWidth(line) },
            .continuation = line.continuation,
            .indent = line.indent,
            .block = line.block,
            .text_align = line.text_align,
            .background = line.background,
        });
        try collectLinks(allocator, links, row_index, row_spans);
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

/// Splits a line at displayable images: text before an image wraps as usual,
/// the image reserves a block of blank rows at the content left edge, and text
/// after it continues on the next row. The browser flows an `<img>` inline; the
/// preview body is a text-row projection for scroll sync rather than a ui box
/// tree, so it uses a block substitution and publishes the ui replaced `img`
/// element over the reserved grid (documented in docs/terminal-ui.md).
fn appendLineSegments(
    allocator: Allocator,
    rows: *std.array_list.Managed(Row),
    links: *std.array_list.Managed(LinkHit),
    images: *std.array_list.Managed(ImagePlacement),
    line: Line,
    width: usize,
    options: BuildOptions,
) !void {
    var segment: std.ArrayList(Span) = .empty;
    defer segment.deinit(allocator);

    for (line.spans) |span| {
        if (span.image) |image| {
            if (findSpec(options.images, image.url)) |spec| {
                if (segment.items.len > 0) {
                    try flushLineSegment(allocator, rows, links, line, segment.items, width);
                    segment.clearRetainingCapacity();
                }
                try appendImageBlock(rows, images, line, image, span.link, spec, width, options);
                continue;
            }
        }
        try segment.append(allocator, span);
    }
    if (segment.items.len > 0) {
        try flushLineSegment(allocator, rows, links, line, segment.items, width);
    }
}

fn flushLineSegment(
    allocator: Allocator,
    rows: *std.array_list.Managed(Row),
    links: *std.array_list.Managed(LinkHit),
    line: Line,
    spans: []const Span,
    width: usize,
) !void {
    var segment_line = line;
    segment_line.spans = try allocator.dupe(Span, spans);
    segment_line.rule = false;
    segment_line.no_wrap = false;
    var joins: std.ArrayList(ui.text_selection.Join) = .empty;
    const wrapped = try markdown.wrapLineWithJoins(allocator, segment_line, width, &joins);
    for (wrapped, 0..) |row_spans, row_index_in_line| {
        const row_spans_final = if (row_index_in_line == 0)
            row_spans
        else
            try continuationRow(allocator, segment_line, row_spans);
        const row_index = rows.items.len;
        try rows.append(.{
            .spans = row_spans_final,
            .copy_info = .{ .join = joins.items[row_index_in_line], .synthetic_prefix = if (row_index_in_line == 0) 0 else continuationWidth(segment_line) },
            .continuation = segment_line.continuation,
            .indent = segment_line.indent,
            .block = segment_line.block,
            .text_align = segment_line.text_align,
            .background = segment_line.background,
        });
        try collectLinks(allocator, links, row_index, row_spans_final);
    }
}

fn appendImageBlock(
    rows: *std.array_list.Managed(Row),
    images: *std.array_list.Managed(ImagePlacement),
    line: Line,
    image: markdown.Image,
    href: ?[]const u8,
    spec: *const ImageSpec,
    width: usize,
    options: BuildOptions,
) !void {
    const cells = imageCells(spec, width, options);
    const col = if (width > cells.cols) switch (line.text_align) {
        .center => (width - cells.cols) / 2,
        .right => width - cells.cols,
        else => 0,
    } else 0;
    const start_row = rows.items.len;
    var index: usize = 0;
    while (index < cells.rows) : (index += 1) {
        try rows.append(.{
            .spans = &.{},
            .block = line.block,
            .text_align = line.text_align,
            .background = line.background,
        });
    }
    try images.append(.{
        .row = start_row,
        .col = col,
        .cols = cells.cols,
        .rows = cells.rows,
        .url = image.url,
        .alt = image.alt,
        .href = href,
    });
}

const ImageCells = struct { cols: usize, rows: usize };

/// Uses the ui image element's placement rule so the reserved row grid and the
/// `img` element the preview publishes cannot drift apart.
fn imageCells(spec: *const ImageSpec, width: usize, options: BuildOptions) ImageCells {
    const cells = ui.image.fitCells(spec.width, spec.height, options.cell.width_px, options.cell.height_px, width);
    return .{ .cols = cells.width, .rows = cells.height };
}

fn continuationWidth(line: Line) usize {
    var width: usize = 0;
    for (line.continuation) |span| width += markdown.textWidth(span.text);
    return @max(width, line.indent);
}

fn continuationRow(allocator: Allocator, line: Line, spans: []const Span) ![]const Span {
    var result: std.ArrayList(Span) = .empty;
    try result.appendSlice(allocator, line.continuation);
    var continuation_width: usize = 0;
    for (line.continuation) |span| continuation_width += markdown.textWidth(span.text);
    const padding = line.indent -| continuation_width;
    if (padding > 0) {
        const spaces = try allocator.alloc(u8, padding);
        @memset(spaces, ' ');
        try result.append(allocator, .{ .text = spaces });
    }
    try result.appendSlice(allocator, spans);
    return try result.toOwnedSlice(allocator);
}

fn collectLinks(
    allocator: Allocator,
    links: *std.array_list.Managed(LinkHit),
    row: usize,
    spans: []const Span,
) !void {
    var column: usize = 0;
    for (spans) |span| {
        const width = markdown.textWidth(span.text);
        if (span.link) |href| {
            if (href.len > 0) {
                try links.append(.{
                    .row = row,
                    .start = column,
                    .end = column + width,
                    .href = try allocator.dupe(u8, href),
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
        \\<img src="images/logo.jpg" alt="logo" width="300">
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

        var saw_top = false;
        var saw_marker = false;
        for (0..document.rows.len) |row_index| {
            const text = try document.rowText(std.testing.allocator, row_index);
            defer std.testing.allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "…") == null or saw_marker);
            if (std.mem.indexOf(u8, text, "…") != null) saw_marker = true;
            if (std.mem.indexOf(u8, text, "┌") == null) continue;
            saw_top = true;
            // The box grid fills the preview's content width exactly.
            try std.testing.expectEqual(width, ui.text.width(text));
        }
        try std.testing.expect(saw_top);
    }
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
    var saw_top = false;
    for (0..document.rows.len) |row_index| {
        const text = try document.rowText(std.testing.allocator, row_index);
        defer std.testing.allocator.free(text);
        if (std.mem.indexOf(u8, text, "┌") == null) continue;
        saw_top = true;
        // The two-cell quote prefix plus the box grid fill the width.
        try std.testing.expectEqual(@as(usize, 48), ui.text.width(text));
    }
    try std.testing.expect(saw_top);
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

test "previewDocument: a raw HTML image reserves a block" {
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
    try std.testing.expectEqual(@as(usize, 10), document.images[0].cols);
}

test "previewDocument: displayable images reserve block rows and placements" {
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
    try std.testing.expect(placement.row > 0);
    for (placement.row..placement.row + placement.rows) |row| {
        try std.testing.expectEqualStrings("https://example.com/", document.linkAt(row, placement.cols - 1).?);
        try std.testing.expect(document.linkAt(row, placement.cols) == null);
    }
    // The preview publishes the upstream `src` and `alt` attributes on the
    // image element, including the alt-text fallback.
    try std.testing.expectEqualStrings("images/shot.png", placement.url);
    try std.testing.expectEqualStrings("shot", placement.alt);

    // The text before and after the image survives on separate rows, and the
    // image rows carry the paragraph block for source-line mapping.
    var saw_before = false;
    var saw_after = false;
    for (document.rows, 0..) |row, index| {
        for (row.spans) |span| {
            if (std.mem.indexOf(u8, span.text, "before") != null) saw_before = true;
            if (std.mem.indexOf(u8, span.text, "after") != null) saw_after = true;
        }
        if (index >= placement.row and index < placement.row + placement.rows) {
            try std.testing.expectEqual(placement.row > 0, row.block.id != 0);
        }
    }
    try std.testing.expect(saw_before);
    try std.testing.expect(saw_after);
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
    projection.selection.update((try ui.text_selection.Projection.positionAt(document.rowSource(false), a, document.rows.len - 1, 100)).?);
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
    try std.testing.expect(try projection.handleKey(document.rowSource(false), a, &event, .{ .context = &projection, .write = Probe.write }));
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
