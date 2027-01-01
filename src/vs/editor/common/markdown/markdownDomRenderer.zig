//! Semantic DOM + CSS builder for parsed Markdown (`markdown.Content`).
//!
//! Instead of pre-wrapping lines into 1-cell-high `position: .absolute` rows,
//! flattening tables offscreen, or computing cell coordinates for images, this
//! module mounts real semantic `ui.Node` trees (`h1`..`h6`, `p`, `ul`/`ol`/`li`,
//! `blockquote`, `hr`, `table`/`thead`/`tbody`/`tr`/`th`/`td`,
//! `details`/`summary`, `pre`/`code`, `a`, `img`, `dl`/`dt`/`dd`) and lets the
//! `ui` layout engine solve wrapping, margins, padding, list markers, table
//! columns, disclosure visibility, image sizing, and native DOM text selection.
//!
//! Block geometry for scroll synchronization (`data-line` / `source_end_line`)
//! is read from each mounted block's `node.boundingRect()` after layout,
//! matching upstream `preview-src/scroll-sync.ts` and remaining independent of
//! whether the `ui` backend renders terminal cells or desktop pixels.
//!
//! For unwrapped blocks we measure the longest line. After layout the
//! preview can mount a horizontal ScrollView inside pre for overflow:auto,
//! keeping the copy and wrap buttons outside the scrolling content.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const markdown = @import("markdownTerminalRenderer.zig");
const css = @import("markdown_css.zig");

const Span = markdown.Span;
const Line = markdown.Line;
const BlockInfo = markdown.BlockInfo;
const BlockKind = markdown.BlockKind;
const Details = markdown.Details;

pub const LinkHandler = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, href: []const u8) void,
};

pub const ToggleHandler = struct {
    context: *anyopaque,
    toggled: *const fn (context: *anyopaque, details: *Details, open: bool) void,
};

pub const CodeCopyOptions = struct {
    action: ui.CopyButton.Action,
    hover_background: ?ui.Color = null,
    feedback: *ui.CopyButton.State,
};

pub const ImageResolver = struct {
    context: *anyopaque,
    /// Called for each `<img>` node after `src`/`alt` attributes are set.
    /// Hosts can call `node.setSrc(url, io)` or bind a host-owned `ImageStore`.
    attach: *const fn (context: *anyopaque, node: *ui.Node, image: markdown.Image) anyerror!void,
};

pub const MermaidNodes = struct {
    outer: *ui.Node,
    content: *ui.Node,
};

pub const MermaidMount = struct {
    context: *anyopaque,
    /// Mounts a Mermaid diagram block inside `parent`. Returns the outer wrapper
    /// and inner content node (for scroll-sync content bounds).
    mount: *const fn (
        context: *anyopaque,
        parent: *ui.Node,
        block: BlockInfo,
        image: markdown.Image,
        gap_top: bool,
    ) anyerror!MermaidNodes,
};

pub const RenderOptions = struct {
    /// The preview's body.wordWrap class applies only to preformatted blocks.
    word_wrap: bool = true,
    foreground: ui.Color = .{ .r = 204, .g = 204, .b = 204 },
    divider: ui.Color = markdown.rule_color,
    code_background: ?ui.Color = .{ .r = 30, .g = 30, .b = 30 },
    /// Checkbox artwork for task-list inputs. The preview passes the palette's
    /// Nerd Font theme; the default keeps the plain text glyphs.
    checkbox_theme: ui.Checkbox.Theme = ui.Checkbox.plain_theme,
    active_block_id: u32 = 0,
    active_line_border: ?ui.Color = null,
    link_handler: ?LinkHandler = null,
    /// Optional predicate restricting which `href` values become interactive `<a>` links.
    link_filter: ?*const fn ([]const u8) bool = null,
    /// Optional 1-based attribute stamped on each interactive `<a>` element.
    link_index_attribute: ?[]const u8 = null,
    toggle_handler: ?ToggleHandler = null,
    copy_button: ?CodeCopyOptions = null,
    image_resolver: ?ImageResolver = null,
    image_io: ?Io = null,
    mermaid: ?MermaidMount = null,
    /// When true, mount body children of closed `<details>` too so native
    /// `<summary>` clicks toggle without rebuilding the tree.
    mount_closed_details: bool = true,
};

pub const MountedBlock = struct {
    node: *ui.Node,
    content_node: *ui.Node,
    block: BlockInfo,
    details: ?*Details = null,
};

pub const MountedCodeBlock = struct {
    block_id: u32,
    pre: *ui.Node,
    code: *ui.Node,
    text: []u8,
    unwrapped_width: usize,
    scroll_view: ?*ui.ScrollView = null,
};

pub const BlockGeometry = struct {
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

pub const MountedDocument = struct {
    allocator: Allocator,
    root: *ui.Node,
    blocks: std.ArrayList(MountedBlock) = .empty,
    code_blocks: std.ArrayList(MountedCodeBlock) = .empty,
    anchors: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn deinit(self: *MountedDocument) void {
        for (self.code_blocks.items) |entry| {
            if (entry.scroll_view) |view| self.allocator.destroy(view);
            self.allocator.free(entry.text);
        }
        self.code_blocks.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.anchors.deinit(self.allocator);
    }

    pub fn codeBlockText(self: *const MountedDocument, index: usize) ?[]const u8 {
        if (index >= self.code_blocks.items.len) return null;
        return self.code_blocks.items[index].text;
    }

    /// Reads solved layout rectangles from the live `ui` box tree and produces
    /// the scroll-sync `BlockGeometry` array (index 0 is the body sentinel).
    pub fn collectGeometry(self: *const MountedDocument, allocator: Allocator) ![]BlockGeometry {
        const origin_y = self.root.boundingRect().floatY();
        var out: std.ArrayList(BlockGeometry) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, .{
            .line = -1,
            .top = 0,
            .height = 0,
            .content_top = 0,
            .content_height = 0,
            .source_end_line = -1,
            .block_id = 0,
        });
        for (self.blocks.items) |entry| {
            if (entry.block.id == 0) continue;
            if (entry.details) |details| {
                if (!detailsVisible(details)) continue;
            }
            const rect = entry.node.boundingRect();
            const content_rect = entry.content_node.boundingRect();
            if (rect.floatH() <= 0) continue;
            try out.append(allocator, .{
                .line = @floatFromInt(entry.block.source_line),
                .top = rect.floatY() - origin_y,
                .height = rect.floatH(),
                .content_top = content_rect.floatY() - origin_y,
                .content_height = content_rect.floatH(),
                .source_end_line = @floatFromInt(entry.block.source_end_line orelse entry.block.source_line),
                .block_id = entry.block.id,
                .code = entry.block.kind == .code_block,
                .kind = entry.block.kind,
                .anchor = entry.block.anchor,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn anchorNode(self: *const MountedDocument, fragment: []const u8) ?*ui.Node {
        const value = if (fragment.len > 0 and fragment[0] == '#') fragment[1..] else fragment;
        if (value.len == 0) return null;
        var it = self.anchors.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, value)) {
                return self.blocks.items[entry.value_ptr.*].node;
            }
        }
        return null;
    }
};

fn detailsVisible(details: *const Details) bool {
    var current: ?*const Details = details;
    while (current) |item| : (current = item.parent) {
        if (!item.open) return false;
    }
    return true;
}

/// Mounts `content` as a real normal-flow semantic DOM tree under `parent`.
pub fn renderContent(
    allocator: Allocator,
    doc: *ui.Document,
    parent: *ui.Node,
    content: *const markdown.Content,
    options: RenderOptions,
) !MountedDocument {
    _ = try doc.registerSheet(css.sheet);
    const body = try doc.createElement(.div);
    try body.addClass(css.Class.markdown_body);
    try body.setStyle(.{ .color = options.foreground });
    _ = try parent.appendChild(body);

    var mounted = MountedDocument{ .allocator = allocator, .root = body };
    errdefer mounted.deinit();

    var builder = Builder{
        .allocator = allocator,
        .doc = doc,
        .root = body,
        .options = options,
        .mounted = &mounted,
    };
    defer builder.deinit();

    var line_index: usize = 0;
    var table_index: usize = 0;
    while (line_index < content.lines.len) {
        const line = content.lines[line_index];
        if (!options.mount_closed_details and !line.visible()) {
            line_index += 1;
            continue;
        }
        while (table_index < content.tables.len and content.tables[table_index].start_line < line_index) : (table_index += 1) {}
        if (table_index < content.tables.len and content.tables[table_index].start_line == line_index) {
            try builder.flushCodeBlock();
            const table = content.tables[table_index];
            const table_end = @min(content.lines.len, line_index + @max(table.line_count, 1));
            try builder.appendTable(table, content.lines[line_index..table_end]);
            line_index += @max(table.line_count, 1);
            table_index += 1;
            continue;
        }

        // Blank separator line between blocks -> CSS margin-top on next block.
        if (isBlankSeparator(line)) {
            try builder.flushCodeBlock();
            builder.pending_gap = true;
            line_index += 1;
            continue;
        }

        const is_code = (line.block.kind == .code_block and line.block.id != 0) or line.tag == .pre;
        if (builder.open_code != null and (!is_code or (line.block.id != 0 and builder.open_code.?.block.id != line.block.id))) {
            try builder.flushCodeBlock();
        }

        if (is_code) {
            try builder.appendCodeLine(line);
        } else if (line.block.kind == .mermaid and line.block.id != 0) {
            try builder.appendMermaidLine(line);
        } else {
            try builder.appendLine(line);
        }
        line_index += 1;
    }
    try builder.flushCodeBlock();
    return mounted;
}

fn isBlankSeparator(line: Line) bool {
    if (line.rule or line.tag == .summary or line.tag == .pre or line.block.kind == .code_block or line.block.kind == .mermaid) return false;
    const stripped = stripPrefixSpans(line.spans);
    for (stripped.spans) |span| {
        if (span.checkbox != null or span.image != null or span.role == .break_) return false;
        if (std.mem.trim(u8, span.text, " \t").len > 0) return false;
    }
    return true;
}

const ToggleListenerCtx = struct {
    details: *Details,
    handler: ?ToggleHandler,

    fn onToggle(context: ?*anyopaque, event: *ui.UiEvent) void {
        const self: *ToggleListenerCtx = @ptrCast(@alignCast(context orelse return));
        const open = event.target.?.getAttribute("open") != null;
        self.details.open = open;
        if (self.handler) |h| h.toggled(h.context, self.details, open);
    }
};

const LinkListenerCtx = struct {
    handler: LinkHandler,
    href: []const u8,

    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *LinkListenerCtx = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.handler.open(self.handler.context, self.href);
    }

    fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const activate = switch (event.key) {
            .enter => true,
            .char => |ch| ch == ' ',
            .text => |text| std.mem.eql(u8, text, " "),
            else => false,
        };
        if (!activate) return;
        const self: *LinkListenerCtx = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.handler.open(self.handler.context, self.href);
    }
};

const ListLevel = struct {
    list_ptr: *const anyopaque,
    list_node: *ui.Node,
    item_ptr: *const markdown.ListItem,
    item_node: *ui.Node,
};

const DetailsLevel = struct {
    details: *Details,
    node: *ui.Node,
};

const OpenCode = struct {
    block: BlockInfo,
    details: ?*Details,
    pre: *ui.Node,
    code: *ui.Node,
    line_count: usize = 0,
    width: usize = 0,
    text: std.ArrayList(u8) = .empty,
};

const Builder = struct {
    allocator: Allocator,
    doc: *ui.Document,
    root: *ui.Node,
    options: RenderOptions,
    mounted: *MountedDocument,
    pending_gap: bool = false,
    has_emitted: bool = false,

    details_stack: std.ArrayList(DetailsLevel) = .empty,
    list_stack: std.ArrayList(ListLevel) = .empty,
    quote_stack: std.ArrayList(*ui.Node) = .empty,
    dl_node: ?*ui.Node = null,
    open_code: ?OpenCode = null,
    link_index: usize = 0,

    fn deinit(self: *Builder) void {
        if (self.open_code) |*code| code.text.deinit(self.allocator);
        self.details_stack.deinit(self.allocator);
        self.list_stack.deinit(self.allocator);
        self.quote_stack.deinit(self.allocator);
    }

    fn takeGap(self: *Builder) bool {
        const gap = self.pending_gap and self.has_emitted;
        self.pending_gap = false;
        self.has_emitted = true;
        return gap;
    }

    fn syncDetails(self: *Builder, target: ?*Details) !*ui.Node {
        if (target == null) {
            if (self.details_stack.items.len > 0) {
                self.details_stack.clearRetainingCapacity();
                self.list_stack.clearRetainingCapacity();
                self.quote_stack.clearRetainingCapacity();
                self.dl_node = null;
            }
            return self.root;
        }
        // Build ancestor chain root -> target.
        var chain: [64]*Details = undefined;
        var depth: usize = 0;
        var cur: ?*Details = target;
        while (cur) |d| : (cur = d.parent) {
            if (depth >= chain.len) break;
            chain[depth] = d;
            depth += 1;
        }
        std.mem.reverse(*Details, chain[0..depth]);

        var common: usize = 0;
        while (common < depth and common < self.details_stack.items.len and self.details_stack.items[common].details == chain[common]) : (common += 1) {}
        if (common < self.details_stack.items.len) {
            self.details_stack.items.len = common;
            self.list_stack.clearRetainingCapacity();
            self.quote_stack.clearRetainingCapacity();
            self.dl_node = null;
        }
        var parent: *ui.Node = if (common > 0) self.details_stack.items[common - 1].node else self.root;
        while (common < depth) : (common += 1) {
            const d = chain[common];
            const node = try self.doc.createElement(.details);
            if (d.open) try node.setAttribute("open", "");
            if (self.takeGap()) try node.setStyleField(.margin, .{ .top = .{ .cells = 1 } });
            const ctx = try self.doc.arena.allocator().create(ToggleListenerCtx);
            ctx.* = .{ .details = d, .handler = self.options.toggle_handler };
            try node.addEventListener(.{ .context = ctx, .toggle = ToggleListenerCtx.onToggle });
            _ = try parent.appendChild(node);
            try self.details_stack.append(self.allocator, .{ .details = d, .node = node });
            parent = node;
        }
        return parent;
    }

    fn syncLists(self: *Builder, base: *ui.Node, target: ?*const markdown.ListItem, is_task: bool) !*ui.Node {
        if (target == null) {
            if (self.list_stack.items.len > 0) {
                self.list_stack.clearRetainingCapacity();
                self.quote_stack.clearRetainingCapacity();
            }
            return base;
        }
        var chain: [64]*const markdown.ListItem = undefined;
        var depth: usize = 0;
        var cur: ?*const markdown.ListItem = target;
        while (cur) |item| : (cur = item.list.parent) {
            if (depth >= chain.len) break;
            chain[depth] = item;
            depth += 1;
        }
        std.mem.reverse(*const markdown.ListItem, chain[0..depth]);

        var common: usize = 0;
        while (common < depth and common < self.list_stack.items.len and self.list_stack.items[common].item_ptr == chain[common]) : (common += 1) {}
        // Check if the innermost list container itself is shared even when the item changed.
        var shared_list: ?*ui.Node = null;
        if (common < depth and common < self.list_stack.items.len and self.list_stack.items[common].list_ptr == @as(*const anyopaque, @ptrCast(chain[common].list))) {
            shared_list = self.list_stack.items[common].list_node;
        }
        if (common < self.list_stack.items.len) {
            self.list_stack.items.len = common;
            self.quote_stack.clearRetainingCapacity();
        }
        var parent: *ui.Node = if (common > 0) self.list_stack.items[common - 1].item_node else base;
        while (common < depth) : (common += 1) {
            const item = chain[common];
            const list_node = if (shared_list) |existing| blk: {
                shared_list = null;
                break :blk existing;
            } else blk: {
                const node = try self.doc.createElement(if (item.list.ordered) .ol else .ul);
                try node.addClass(css.Class.markdown_list);
                if (common == 0 and self.takeGap()) try node.setStyleField(.margin, .{ .top = .{ .cells = 1 } });
                if (item.ordinal) |number| {
                    var buf: [16]u8 = undefined;
                    try node.setAttribute("start", std.fmt.bufPrint(&buf, "{d}", .{number}) catch unreachable);
                }
                if (item.list.reversed) try node.setAttribute("reversed", "");
                _ = try parent.appendChild(node);
                break :blk node;
            };
            const li = try self.doc.createElement(.li);
            if (common + 1 == depth and is_task) {
                try li.addClass(css.Class.markdown_task_item);
            } else if (item.ordinal) |number| {
                var buf: [16]u8 = undefined;
                try li.setAttribute("value", std.fmt.bufPrint(&buf, "{d}", .{number}) catch unreachable);
            }
            _ = try list_node.appendChild(li);
            try self.list_stack.append(self.allocator, .{
                .list_ptr = @ptrCast(item.list),
                .list_node = list_node,
                .item_ptr = item,
                .item_node = li,
            });
            parent = li;
        }
        return parent;
    }

    fn syncQuotes(self: *Builder, base: *ui.Node, quote_depth: usize) !*ui.Node {
        if (quote_depth == 0) {
            self.quote_stack.clearRetainingCapacity();
            return base;
        }
        if (quote_depth < self.quote_stack.items.len) {
            self.quote_stack.items.len = quote_depth;
        }
        var parent: *ui.Node = if (self.quote_stack.items.len > 0)
            self.quote_stack.items[self.quote_stack.items.len - 1]
        else
            base;
        while (self.quote_stack.items.len < quote_depth) {
            const quote = try self.doc.createElement(.blockquote);
            try quote.addClass(css.Class.markdown_blockquote);
            var qstyle: ui.Style = .{ .border_color = self.options.divider };
            if (self.quote_stack.items.len == 0 and self.takeGap()) qstyle.margin = .{ .top = .{ .cells = 1 } };
            try quote.setStyle(qstyle);
            _ = try parent.appendChild(quote);
            try self.quote_stack.append(self.allocator, quote);
            parent = quote;
        }
        return parent;
    }

    fn containerFor(self: *Builder, details: ?*Details, list_item: ?*const markdown.ListItem, quote_depth: usize, is_task: bool) !*ui.Node {
        const after_details = try self.syncDetails(details);
        const after_list = try self.syncLists(after_details, list_item, is_task);
        return self.syncQuotes(after_list, quote_depth);
    }

    fn recordBlock(self: *Builder, node: *ui.Node, content_node: *ui.Node, block: BlockInfo, details: ?*Details) !void {
        if (block.id == 0) return;
        var buf: [24]u8 = undefined;
        try node.setAttribute("data-line", std.fmt.bufPrint(&buf, "{d}", .{block.source_line}) catch unreachable);
        if (block.anchor) |anchor| {
            try node.setAttribute("id", anchor);
            const entry = try self.mounted.anchors.getOrPut(self.allocator, anchor);
            if (!entry.found_existing) entry.value_ptr.* = self.mounted.blocks.items.len;
        }
        try self.mounted.blocks.append(self.allocator, .{
            .node = node,
            .content_node = content_node,
            .block = block,
            .details = details,
        });
    }

    fn appendCodeLine(self: *Builder, line: Line) !void {
        const stripped = stripPrefixSpans(line.spans);
        if (self.open_code == null) {
            const parent = try self.containerFor(line.details, line.list_item, stripped.quotes, false);
            self.dl_node = null;
            const pre = try self.doc.createElement(.pre);
            try pre.addClass(css.Class.markdown_code_block);
            if (self.options.word_wrap) try pre.addClass(css.Class.markdown_word_wrap_pre);
            var pre_style: ui.Style = .{ .background = line.background orelse self.options.code_background };
            if (pre_style.background == null and self.options.copy_button == null) {
                pre_style.padding = ui.EdgeDecl.all(0);
            }
            if (self.takeGap()) pre_style.margin = .{ .top = .{ .cells = 1 } };
            try pre.setStyle(pre_style);
            _ = try parent.appendChild(pre);

            const code = try self.doc.createElement(.code);
            try code.setStyle(.{ .display = .block });
            _ = try pre.appendChild(code);

            self.open_code = .{
                .block = line.block,
                .details = line.details,
                .pre = pre,
                .code = code,
            };
        }
        const open = &self.open_code.?;
        if (open.line_count > 0) {
            try open.text.append(self.allocator, '\n');
        }
        open.line_count += 1;
        const line_start = open.text.items.len;
        const line_div = try self.doc.createElement(.div);
        var has_text = false;
        for (stripped.spans) |span| {
            if (span.role == .indent and span.is_code) continue;
            if (span.text.len > 0) has_text = true;
            try open.text.appendSlice(self.allocator, span.text);
            try self.appendInlineSpan(line_div, span);
        }
        if (!self.options.word_wrap) open.width = @max(open.width, self.doc.measureText(open.text.items[line_start..]));
        try line_div.setStyle(.{
            .display = .block,
            .height = if (!has_text) .{ .cells = 1 } else null,
        });
        try line_div.setSelectableTextRow(.{ .inline_flow = true });
        _ = try open.code.appendChild(line_div);
    }

    fn flushCodeBlock(self: *Builder) !void {
        var open = self.open_code orelse return;
        self.open_code = null;
        errdefer open.text.deinit(self.allocator);
        const index = self.mounted.code_blocks.items.len;
        const owned_text = try open.text.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_text);
        try self.mounted.code_blocks.append(self.allocator, .{
            .block_id = open.block.id,
            .pre = open.pre,
            .code = open.code,
            .unwrapped_width = open.width,
            .text = owned_text,
        });
        if (self.options.copy_button) |copy_opts| {
            const btn = try ui.CopyButton.create(open.pre, .{
                .label = "Copy code block",
                .foreground = self.options.foreground,
                .hover_background = copy_opts.hover_background,
                .state = copy_opts.feedback,
                .index = index,
            }, copy_opts.action);
            try btn.setAttribute("data-code-block-copy", "true");
            var buf: [24]u8 = undefined;
            try btn.setAttribute("data-code-block", std.fmt.bufPrint(&buf, "{d}", .{index}) catch unreachable);
        }
        try self.recordBlock(open.pre, open.code, open.block, open.details);
    }

    fn appendMermaidLine(self: *Builder, line: Line) !void {
        const stripped = stripPrefixSpans(line.spans);
        const parent = try self.containerFor(line.details, line.list_item, stripped.quotes, false);
        self.dl_node = null;
        for (stripped.spans) |span| {
            if (span.image) |img| {
                if (self.options.mermaid) |hook| {
                    const pair = try hook.mount(hook.context, parent, line.block, img.*, self.takeGap());
                    try self.recordBlock(pair.outer, pair.content, line.block, line.details);
                    return;
                }
                const wrapper = try self.doc.createElement(.div);
                try wrapper.addClass(css.Class.markdown_mermaid_wrapper);
                var style: ui.Style = .{ .background = self.options.code_background };
                if (self.takeGap()) style.margin = .{ .top = .{ .cells = 1 } };
                try wrapper.setStyle(style);
                _ = try parent.appendChild(wrapper);
                const img_node = try self.createImageNode(img.*);
                _ = try wrapper.appendChild(img_node);
                try self.recordBlock(wrapper, img_node, line.block, line.details);
                return;
            }
        }
        try self.appendLine(line);
    }

    fn appendTable(self: *Builder, table: markdown.Table, table_lines: []const Line) !void {
        const stripped = stripPrefixSpans(table.prototype.spans);
        const parent = try self.containerFor(table.prototype.details, table.prototype.list_item, stripped.quotes, false);
        self.dl_node = null;
        const table_node = try self.doc.createElement(.table);
        try table_node.addClass(css.Class.markdown_table);
        var style: ui.Style = .{ .border_color = self.options.divider, .background = table.prototype.background };
        if (self.takeGap()) style.margin = .{ .top = .{ .cells = 1 } };
        try table_node.setStyle(style);
        _ = try parent.appendChild(table_node);

        var line_cursor: usize = 0;
        const header_count = @min(table.header_rows, table.rows.len);
        if (header_count > 0) {
            const thead = try self.doc.createElement(.thead);
            _ = try table_node.appendChild(thead);
            for (table.rows[0..header_count]) |row_cells| {
                const projected = nextTableContentLine(table_lines, &line_cursor);
                try self.appendTableRow(thead, row_cells, table.alignments, true, projected);
            }
        }
        if (header_count < table.rows.len) {
            const tbody = try self.doc.createElement(.tbody);
            _ = try table_node.appendChild(tbody);
            for (table.rows[header_count..]) |row_cells| {
                const projected = nextTableContentLine(table_lines, &line_cursor);
                try self.appendTableRow(tbody, row_cells, table.alignments, false, projected);
            }
        }
        try self.recordBlock(table_node, table_node, table.table_block, table.prototype.details);
    }

    fn nextTableContentLine(table_lines: []const Line, cursor: *usize) ?Line {
        while (cursor.* < table_lines.len) {
            const candidate = table_lines[cursor.*];
            cursor.* += 1;
            if (candidate.table_row) |frag| switch (frag.kind) {
                .top, .middle, .bottom => continue,
                else => return candidate,
            };
        }
        return null;
    }

    fn appendTableRow(self: *Builder, section: *ui.Node, cells: []const []const Span, alignments: []const markdown.Align, is_header: bool, projected: ?Line) !void {
        const tr = try self.doc.createElement(.tr);
        _ = try section.appendChild(tr);
        try tr.setSelectableTextRow(.{});
        if (projected) |line| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.allocator);
            for (line.spans) |span| try text.appendSlice(self.allocator, if (span.checkbox != null) " " else span.text);
            try tr.setProjectedText(text.items);
        }
        for (cells, 0..) |cell_spans, col| {
            const td = try self.doc.createElement(if (is_header) .th else .td);
            const alignment = if (col < alignments.len) alignments[col] else .none;
            try td.setStyle(.{
                .white_space = .normal,
                .overflow_wrap = .break_word,
                .text_align = switch (alignment) {
                    .right => .right,
                    .center => .center,
                    else => .left,
                },
            });
            _ = try tr.appendChild(td);
            try self.appendSpans(td, cell_spans);
        }
    }

    fn appendLine(self: *Builder, line: Line) !void {
        const stripped = stripPrefixSpans(line.spans);
        const is_task = stripped.spans.len > 0 and stripped.spans[0].checkbox != null;
        var parent = try self.containerFor(line.details, line.list_item, stripped.quotes, is_task);

        if (line.tag == .dt or line.tag == .dd) {
            if (self.dl_node == null or self.dl_node.?.parent != parent) {
                const dl = try self.doc.createElement(.dl);
                if (self.takeGap()) try dl.setStyleField(.margin, .{ .top = .{ .cells = 1 } });
                _ = try parent.appendChild(dl);
                self.dl_node = dl;
            }
            parent = self.dl_node.?;
        } else {
            self.dl_node = null;
        }

        if (line.rule) {
            const hr = try self.doc.createElement(.hr);
            var style: ui.Style = .{ .border_color = self.options.divider, .user_select = .none };
            if (self.takeGap()) style.margin = .{ .top = .{ .cells = 1 } };
            try hr.setStyle(style);
            _ = try parent.appendChild(hr);
            try self.recordBlock(hr, hr, line.block, line.details);
            return;
        }

        if (line.tag == .summary) {
            const summary = try self.doc.createElement(.summary);
            try summary.setStyle(.{ .white_space = .normal, .overflow_wrap = .break_word, .text_align = line.text_align, .background = line.background });
            try summary.setSelectableTextRow(.{ .inline_flow = true });
            _ = try parent.appendChild(summary);
            try self.appendSpans(summary, stripped.spans);
            try self.recordBlock(summary, summary, line.block, if (line.details) |d| d.parent else null);
            return;
        }

        // If this is the direct body of a list item (and not a heading/sub-block),
        // mount inline content directly into the `<li>` unless a gap/tag needs a block.
        const tag: ui.dom.Tag = if (line.tag == .div) .p else line.tag;
        const elem = try self.doc.createElement(tag);
        if (isHeadingTag(tag)) {
            try elem.addClass(css.Class.markdown_heading);
        } else {
            try elem.addClass(css.Class.markdown_paragraph);
        }
        var style: ui.Style = .{
            .text_align = line.text_align,
            .background = line.background,
        };
        if (self.takeGap()) style.margin = .{ .top = .{ .cells = 1 } };
        if (tag == .h1 or tag == .h2) style.underline = true;
        try elem.setStyle(style);
        try elem.setSelectableTextRow(.{ .inline_flow = true });
        _ = try parent.appendChild(elem);
        try self.appendSpans(elem, stripped.spans);
        try self.recordBlock(elem, elem, line.block, line.details);
    }

    const InlineContainers = struct {
        container: ?*const markdown.InlineContainer = null,
        node: ?*ui.Node = null,

        fn enter(self: *InlineContainers, parent: *ui.Node, container: ?*const markdown.InlineContainer, first: bool) error{ OutOfMemory, Cycle, WrongDocument }!*ui.Node {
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

        fn resolve(self: *InlineContainers, parent: *ui.Node, span: Span) !?*ui.Node {
            const first = span.role == .opening_quote or span.role == .padding_start;
            const node = try self.enter(parent, span.container, first);
            if (first) return null;
            if (span.role == .closing_quote or span.role == .padding_end) {
                const container = span.container orelse return null;
                if (container.tag == .q) {
                    try node.setQuoteEdges(.{ .start = node.quoteEdges().start, .end = true });
                } else {
                    var padding = node.style().padding orelse ui.EdgeDecl{};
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

    fn appendSpans(self: *Builder, parent: *ui.Node, spans: []const Span) !void {
        var inlines: InlineContainers = .{};
        var active_link: ?struct { href: []const u8, host: *ui.Node, node: *ui.Node } = null;
        for (spans) |span| {
            const host = (try inlines.resolve(parent, span)) orelse continue;
            if (span.checkbox) |checked| {
                active_link = null;
                _ = try ui.Checkbox.create(host, .{
                    .checked = checked,
                    .disabled = true,
                    .theme = self.options.checkbox_theme,
                    .style = span.style.toUiStyle().merge(.{
                        .display = .inline_,
                        .user_select = .none,
                        .pointer = .default,
                    }),
                });
                continue;
            }
            if (span.role == .break_) {
                active_link = null;
                _ = try host.appendChild(try self.doc.createElement(.br));
                continue;
            }
            var dest = host;
            if (span.link) |href| {
                const allowed = href.len > 0 and (self.options.link_filter == null or self.options.link_filter.?(href));
                if (allowed) {
                    if (active_link != null and active_link.?.host == host and std.mem.eql(u8, active_link.?.href, href)) {
                        dest = active_link.?.node;
                    } else {
                        self.link_index += 1;
                        const a = try self.doc.createElement(.a);
                        try a.addClass(css.Class.markdown_link);
                        try a.setAttribute("href", href);
                        if (self.options.link_index_attribute) |attr| {
                            var buf: [24]u8 = undefined;
                            try a.setAttribute(attr, std.fmt.bufPrint(&buf, "{d}", .{self.link_index}) catch unreachable);
                        }
                        a.setFocusable(true);
                        if (self.options.link_handler) |handler| {
                            const ctx = try self.doc.arena.allocator().create(LinkListenerCtx);
                            ctx.* = .{ .handler = handler, .href = try self.doc.arena.allocator().dupe(u8, href) };
                            try a.addEventListener(.{
                                .context = ctx,
                                .click = LinkListenerCtx.onClick,
                                .key_down = LinkListenerCtx.onKey,
                            });
                        }
                        _ = try host.appendChild(a);
                        active_link = .{ .href = href, .host = host, .node = a };
                        dest = a;
                    }
                } else {
                    active_link = null;
                }
            } else {
                active_link = null;
            }
            if (span.image) |img| {
                const img_node = try self.createImageNode(img.*);
                _ = try dest.appendChild(img_node);
                continue;
            }
            try self.appendInlineSpan(dest, span);
        }
    }

    fn appendInlineSpan(self: *Builder, parent: *ui.Node, span: Span) !void {
        if (span.text.len == 0) return;
        const text = try self.doc.createText(span.text);
        try text.setStyle(span.style.toUiStyle());
        var node = text;
        if (span.tag) |tag| {
            const wrap = try self.doc.createElement(tag);
            _ = try wrap.appendChild(node);
            node = wrap;
        }
        _ = try parent.appendChild(node);
    }

    fn createImageNode(self: *Builder, img: markdown.Image) !*ui.Node {
        const node = try self.doc.createElement(.img);
        if (img.url.len > 0) try node.setAttribute("src", img.url);
        if (img.url.len > 0) try node.setAttribute("data-src", img.url);
        if (img.alt.len > 0) try node.setAttribute("alt", img.alt);
        var style: ui.Style = .{ .max_width = .{ .percent = 100 } };
        if (self.options.image_resolver == null) {
            if (img.size.width_px) |w| style.width = .{ .px = @floatFromInt(w) };
            if (img.size.height_px) |h| style.height = .{ .px = @floatFromInt(h) };
        }
        try node.setStyle(style);
        if (self.options.image_resolver) |resolver| {
            try resolver.attach(resolver.context, node, img);
        } else if (self.options.image_io) |io| {
            if (img.url.len > 0) node.setSrc(img.url, io) catch {};
        }
        return node;
    }
};

const StrippedSpans = struct {
    quotes: usize,
    spans: []const Span,
};

fn stripPrefixSpans(spans: []const Span) StrippedSpans {
    var quotes: usize = 0;
    var index: usize = 0;
    while (index < spans.len) : (index += 1) {
        switch (spans[index].role) {
            .marker, .disclosure => {},
            .quote => quotes += std.mem.count(u8, spans[index].text, ui.dom.quote_prefix),
            .indent => if (spans[index].is_code) break,
            else => break,
        }
    }
    return .{ .quotes = quotes, .spans = spans[index..] };
}

fn isHeadingTag(tag: ui.dom.Tag) bool {
    return switch (tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
}

test "markdownDomRenderer: mounts semantic blocks, lists, tables, code and disclosures" {
    const allocator = std.testing.allocator;
    var content = try markdown.parseDocument(allocator, std.testing.io,
        \\# Heading
        \\
        \\Paragraph with **bold**, `code` and [link](https://example.com).
        \\
        \\- item one
        \\- [x] done task
        \\
        \\> quoted text
        \\
        \\| Col A | Col B |
        \\| --- | ---: |
        \\| alpha | 42 |
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\<details><summary>More</summary>Hidden body</details>
    , .{});
    defer content.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 30 });
    defer window.deinit();
    const doc = window.document();
    _ = try doc.registerSheet(css.sheet);
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    var mounted = try renderContent(allocator, doc, root, &content, .{});
    defer mounted.deinit();
    try window.ensureLayout();

    try std.testing.expect(mounted.anchorNode("heading") != null);
    try std.testing.expectEqual(@as(usize, 1), mounted.code_blocks.items.len);
    try std.testing.expectEqualStrings("const x = 1;", mounted.codeBlockText(0).?);

    const geometry = try mounted.collectGeometry(allocator);
    defer allocator.free(geometry);
    try std.testing.expect(geometry.len >= 5);
    try std.testing.expectEqual(@as(f64, 0), geometry[1].line);

    try window.paintFrame();
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    for (0..window.grid().rows) |r| {
        const line = try window.grid().rowText(allocator, r);
        defer allocator.free(line);
        try all.appendSlice(allocator, line);
        try all.append(allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, all.items, "Heading") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "Paragraph with bold") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "done task") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "quoted text") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "Col A") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "const x = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.items, "More") != null);
    // Closed details hides its body natively through ui layout.
    try std.testing.expect(std.mem.indexOf(u8, all.items, "Hidden body") == null);
}
