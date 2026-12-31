//! Markdown: headings, inline images, links, shortcuts, lists, block quotes, code,
//! thematic breaks and a GFM table built from UI DOM elements. Click the
//! Full-Markdown.md summary to collapse or reopen the embedded document.
//! Hover over a code block to copy its source to the terminal clipboard.
//! Scroll with the wheel. The scrollbar tracks the laid-out document height.
//!
//! Run with `zig build ui-example-markdown` from the checkout root.

const std = @import("std");
const ui = @import("ui");
const markdown = @import("markdown");
const common = @import("common.zig");

const panel_background = common.rgb(24, 26, 34);
const gui_outer_background = common.rgb(20, 20, 24);
const gui_card_background = common.rgb(26, 26, 31);
const gui_border_color = common.rgb(48, 48, 58);
const gui_code_background = common.rgb(20, 20, 25);
const gui_inline_code_bg = common.rgb(40, 40, 49);
const gui_text_color = common.rgb(228, 228, 234);
const gui_heading_color = common.rgb(245, 245, 250);
const gui_link_color = common.rgb(74, 158, 255);
const gui_track_color = common.rgb(24, 24, 29);
const gui_thumb_color = common.rgb(72, 74, 88);
const text_color = common.rgb(204, 204, 204);
const dim = common.rgb(140, 140, 160);
const heading_color = common.rgb(235, 235, 235);
const code_color = common.rgb(215, 186, 125);
const code_background = common.rgb(30, 30, 30);
const link_color = common.rgb(55, 148, 255);
const rule_color = common.rgb(90, 90, 90);
const scrollbar_track_color = common.rgb(34, 36, 46);
const scrollbar_thumb_color = common.rgb(96, 102, 128);

const key_style = ui.Style{ .color = text_color, .background = common.rgb(48, 53, 62) };

// These small SVGs are local to the example. The pixel dimensions belong to
// the icons; the line boxes get their height from the inline layout.
const svg = "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16' viewBox='0 0 32 32'>";
const shortcuts = [_]struct { label: []const u8, key: []const u8, src: []const u8 }{
    .{
        .label = "Linux",
        .key = "Ctrl+P",
        .src = svg ++
            \\<path fill='black' d='M9 11Q8 1 16 1T23 11C23 15 31 21 27 26Q16 32 5 26C1 21 9 15 9 11'/>
            \\<g fill='white'><ellipse cx='16' cy='21' rx='8' ry='7'/><ellipse cx='13' cy='9' rx='2' ry='3'/><ellipse cx='19' cy='9' rx='2' ry='3'/></g>
            \\<circle cx='14' cy='10' r='1'/><circle cx='18' cy='10' r='1'/>
            \\<path fill='gold' d='M10 12L16 10L22 12L16 16Z M1 28L6 23L13 29L10 31Z M31 28L26 23L19 29L22 31Z'/></svg>
        ,
    },
    .{
        .label = "macOS",
        .key = "⌘P",
        .src = svg ++
            \\<circle cx='16' cy='16' r='16' fill='%23dcecff'/>
            \\<path fill='%230078ff' d='M16 10Q16 6 20 5Q20 9 16 10 M16 12Q22 9 24 13Q19 17 24 20Q21 27 17 24Q16 23 14 24C9 27 5 15 10 12Q12 10 16 12'/></svg>
        ,
    },
    .{
        .label = "Windows",
        .key = "Ctrl+P",
        .src = svg ++
            \\<path fill='%23f35325' d='M0 0h15v15H0z'/><path fill='%2381bc06' d='M17 0h15v15H17z'/>
            \\<path fill='%2305a6f0' d='M0 17h15v15H0z'/><path fill='%23ffba08' d='M17 17h15v15H17z'/></svg>
        ,
    },
};

const Scene = struct {
    allocator: std.mem.Allocator,
    images: ui.image.Runtime,
    io: ?std.Io = null,
    scroll_view: ui.ScrollView = undefined,
    initialized: bool = false,
    expanded: bool = true,

    fn toggled(context: ?*anyopaque, event: *ui.UiEvent) void {
        const scene: *Scene = @ptrCast(@alignCast(context orelse return));
        const details = event.target orelse return;
        scene.expanded = details.getAttribute("open") != null;
        const content = details.parent orelse return;
        const window = details.ownerDocument().defaultView() orelse return;
        window.ensureLayout() catch return;
        scene.scroll_view.setContentSize(scene.scroll_view.viewportWidth(), contentRows(details.ownerDocument(), content));
    }
};

fn contentRows(doc: *const ui.Document, content: *const ui.Node) usize {
    const h = content.boundingRect().h;
    if (doc.viewport.mode == .gui) {
        // Include top/bottom card margins (16px + 20px) so the bottom edge is never clipped.
        const total = h.add(ui.LayoutUnit.fromFloat(36.0));
        return @intCast(@max(1, total.div(doc.viewport.cell_height).ceil()));
    }
    return h.snap();
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var example = try markdownExample(allocator);
    example.placeholder_hint = common.terminalPlaceholderHint(init.environ_map);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runInteractive(allocator, init.io, example);
}

pub fn markdownExample(allocator: std.mem.Allocator) !common.Example {
    const scene = try allocator.create(Scene);
    scene.* = .{ .allocator = allocator, .images = ui.image.Runtime.init(allocator) };
    return .{
        .title = "markdown",
        .context = scene,
        .build = build,
        .images = &scene.images,
        .provide_io = provideIo,
        .deinit = sceneDeinit,
    };
}

fn provideIo(context: ?*anyopaque, io: std.Io) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    scene.io = io;
}

fn sceneDeinit(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));
    scene.images.deinit();
    scene.allocator.destroy(scene);
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const scene: *Scene = @ptrCast(@alignCast(context orelse return));

    const is_gui = doc.viewport.mode == .gui;
    const previous_scroll = if (scene.initialized) scene.scroll_view.scrollTop() else 0;
    try scene.scroll_view.init(doc, parent, .{
        .width = size.width,
        .height = size.height,
        // Reserve the scrollbar before measuring the wrapping document.
        .content_width = ui.ScrollView.contentWidth(size.width, size.height, size.height + 1),
        .content_height = size.height + 1,
        .background = if (is_gui) gui_outer_background else panel_background,
        .track_color = if (is_gui) gui_track_color else scrollbar_track_color,
        .thumb_color = if (is_gui) gui_thumb_color else scrollbar_thumb_color,
    });
    scene.initialized = true;

    const content = try common.addBox(doc, scene.scroll_view.contentNode(), if (is_gui) .{
        .margin = .{ .top = .{ .px = 16 }, .right = .{ .px = 24 }, .bottom = .{ .px = 20 }, .left = .{ .px = 24 } },
        .padding = .{ .top = 24, .right = 32, .bottom = 28, .left = 32, .unit = .px },
        .background = gui_card_background,
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .rounded,
        .border_color = gui_border_color,
        .border_radius = ui.CornerRadiiDecl.all(10),
        .color = gui_text_color,
        .line_height = .{ .multiplier = 1.45 },
        .user_select = .text,
        .pointer = .text,
    } else .{
        .margin = .{ .left = .{ .cells = 1 }, .right = .{ .cells = 1 } },
        .color = text_color,
        .user_select = .text,
        .pointer = .text,
    });
    try addContent(scene, doc, content);
    try doc.defaultView().?.ensureLayout();
    scene.scroll_view.setContentSize(scene.scroll_view.viewportWidth(), contentRows(doc, content));
    _ = scene.scroll_view.scrollTo(previous_scroll);
}

fn addQuickOpen(scene: *Scene, doc: *ui.Document, content: *ui.Node) !void {
    const heading = try addRow(content, 1);
    try addRun(heading, "Launch ", .{});
    try addRun(try element(heading, .em, 0), "Quick Open", .{ .italic = true });

    const platforms = try addList(content, .ul, 1);
    for (shortcuts) |shortcut| {
        const row = try addItem(platforms);
        if (doc.supportsImages()) {
            const icon = try doc.createElement(.img);
            try icon.setStyle(.{ .margin = .{ .right = .{ .cells = 1 } } });
            if (scene.io) |io| try icon.setSrc(shortcut.src, io);
            _ = try row.appendChild(icon);
        }
        try addRun(try element(row, .a, 0), shortcut.label, .{ .color = link_color, .underline = true });
        try addRun(row, " ", .{});
        try addRun(try element(row, .code, 0), shortcut.key, key_style);
    }

    const hint = try addRow(content, 1);
    try addRun(hint, "Type a file name and press ", .{});
    try addRun(try element(hint, .code, 0), "Enter", key_style);
    try addRun(hint, ".", .{});
}

fn element(parent: *ui.Node, tag: ui.dom.Tag, gap: usize) !*ui.Node {
    const node = try parent.ownerDocument().createElement(tag);
    if (gap > 0) try node.setStyle(.{ .margin = .{ .top = .{ .cells = @floatFromInt(gap) } } });
    return parent.appendChild(node);
}

fn addContent(scene: *Scene, doc: *ui.Document, content: *ui.Node) !void {
    const is_gui = doc.viewport.mode == .gui;
    var row = try element(content, .h1, 0);
    try addRun(row, if (is_gui) "Markdown" else "Terminal Markdown", .{
        .color = if (is_gui) gui_heading_color else heading_color,
        .bold = true,
        .underline = !is_gui,
    });

    try addQuickOpen(scene, doc, content);

    const details = try element(content, .details, 1);
    if (scene.expanded) try details.setAttribute("open", "");
    try details.addEventListener(.{ .context = scene, .toggle = Scene.toggled });
    const summary = try element(details, .summary, 0);
    try addRun(summary, "Full-Markdown.md", .{ .bold = true, .color = link_color });
    try FullMarkdown.append(scene.allocator, details);

    row = try addRow(content, 1);
    try addRun(row, "Hover contents render as ", .{ .color = text_color });
    try addRun(try element(row, .strong, 0), "bold", .{ .color = text_color, .bold = true });
    try addRun(row, ", ", .{ .color = text_color });
    try addRun(try element(row, .em, 0), "italic", .{ .color = text_color, .italic = true });
    try addRun(row, ", ", .{ .color = text_color });
    try addRun(try element(row, .code, 0), "code", .{ .color = code_color });
    try addRun(row, " and ", .{ .color = text_color });
    try addRun(try element(row, .a, 0), "links", .{ .color = link_color, .underline = true });

    row = try addRow(content, 0);
    try addRun(row, "see ", .{ .color = text_color });
    const docs_link = try element(row, .a, 0);
    try docs_link.setAttribute("href", "https://example.com");
    try addRun(docs_link, "docs", .{ .color = link_color, .underline = true });
    try addRun(row, " (https://example.com)", .{ .color = link_color, .dim = true });

    const items = try addList(content, .ul, 1);
    const first = try addItem(items);
    try addTextRow(first, 0, "first item", .{ .color = text_color });
    const nested = try addList(first, .ul, 0);
    try addRun(try addItem(nested), "nested item", .{});
    const tasks = try addList(content, .ul, 0);
    try addTaskRow(tasks, true, "done");
    try addTaskRow(tasks, false, "todo");

    const quote = try element(content, .blockquote, 1);
    try quote.setStyleField(.border_color, rule_color);
    try addRun(quote, "Quoted text", .{ .color = text_color });

    try addCodeBlock(content, 1, "const answer = 42;\nrender(markdown);");

    const rule = try element(content, .hr, 1);
    try rule.setStyleField(.color, rule_color);
    const table = try element(content, .table, 1);
    try table.setStyleField(.border_color, rule_color);
    for ([_][2][]const u8{ .{ "name", "value" }, .{ "alpha", "1" } }, 0..) |values, index| {
        const group = try element(table, if (index == 0) .thead else .tbody, 0);
        const tr = try element(group, .tr, 0);
        for (values) |value| {
            const cell = try element(tr, if (index == 0) .th else .td, 0);
            try addRun(cell, value, .{ .color = if (index == 0) heading_color else text_color });
        }
    }

    row = try element(content, .h2, 1);
    try addRun(row, "More Markdown", .{ .color = heading_color, .bold = true });

    try addTextRow(content, 0, "Scroll with the wheel to read the rest.", .{ .color = dim });
    const topics = try addList(content, .ol, 0);
    for ([_][]const u8{ "headings", "lists", "tables" }) |topic| {
        try addRun(try addItem(topics), topic, .{});
    }
    try addCodeBlock(content, 1, "const scroll = true;\nreveal(more);");

    const note = try element(content, .blockquote, 1);
    try note.setStyleField(.border_color, rule_color);
    try addRun(note, "The scrollbar tracks", .{ .color = text_color });
    _ = try element(note, .br, 0);
    try addRun(note, "wrapped content.", .{ .color = text_color });
    try addTextRow(content, 1, "End of document.", .{ .color = dim });
}

// Block flow lets each row grow around its inline content. Keep literal
// spaces in code samples and wrap prose in narrow galleries.
fn addRow(parent: *ui.Node, gap: usize) !*ui.Node {
    const node = try element(parent, .p, gap);
    try node.setStyleField(.white_space, .pre_wrap);
    try node.setStyleField(.overflow, .clip);
    return node;
}

fn addRun(row: *ui.Node, text: []const u8, style: ui.Style) !void {
    const run = try row.appendText(text);
    try run.setStyle(style);
}

fn addTextRow(parent: *ui.Node, gap: usize, text: []const u8, style: ui.Style) !void {
    const row = try addRow(parent, gap);
    try addRun(row, text, style);
}

fn addList(parent: *ui.Node, tag: ui.dom.Tag, gap: usize) !*ui.Node {
    const list = try parent.ownerDocument().createElement(tag);
    try list.setStyle(.{
        .margin = .{ .top = .{ .cells = @floatFromInt(gap) } },
        .white_space = .pre_wrap,
        .overflow = .clip,
    });
    return parent.appendChild(list);
}

fn addItem(list: *ui.Node) !*ui.Node {
    return list.appendChild(try list.ownerDocument().createElement(.li));
}

fn addTaskRow(parent: *ui.Node, checked: bool, label: []const u8) !void {
    const row = try addItem(parent);
    try addCheckbox(row, checked);
    try addRun(row, label, .{ .color = if (checked) text_color else dim });
}

fn addCheckbox(row: *ui.Node, checked: bool) !void {
    // The checkbox takes the place of the generated bullet.
    try row.setStyle(.{ .display = .block });
    const color = if (checked) text_color else dim;
    _ = try ui.Checkbox.create(row, .{
        .checked = checked,
        .disabled = true,
        .theme = ui.Checkbox.plain_theme,
        .style = .{
            .display = .inline_,
            .color = color,
            .margin = .{ .right = .{ .cells = 1 } },
            .user_select = .none,
            .pointer = .default,
        },
    });
}

fn addCodeBlock(parent: *ui.Node, gap: usize, text: []const u8) !void {
    const is_gui = parent.ownerDocument().viewport.mode == .gui;
    const pre = try element(parent, .pre, gap);
    try pre.setStyleField(.position, .relative);
    try pre.setStyleField(.background, if (is_gui) gui_code_background else code_background);
    if (is_gui) {
        try pre.setStyleField(.border, ui.EdgeDecl.allPx(1));
        try pre.setStyleField(.border_style, .rounded);
        try pre.setStyleField(.border_color, gui_border_color);
        try pre.setStyleField(.border_radius, ui.CornerRadiiDecl.all(8));
        try pre.setStyleField(.padding, .{ .top = 14, .right = 16, .bottom = 14, .left = 16, .unit = .px });
        try pre.setStyleField(.font_size, 13.0);
    } else {
        try pre.setStyleField(.padding, .{ .left = 1, .right = 1, .top = 1, .bottom = 1 });
    }
    try pre.setStyleField(.white_space, .pre_wrap);
    try addRun(try element(pre, .code, 0), text, .{ .color = code_color });
    _ = try ui.CopyButton.create(pre, .{
        .label = "Copy code block",
        .hover_background = common.rgb(48, 53, 62),
    }, .{ .callback = copyCode });
}

fn copyCode(_: ?*anyopaque, button: *ui.CopyButton) void {
    const doc = button.node.ownerDocument();
    const clipboard = doc.selection_clipboard orelse doc.copy_support.clipboard orelse return;
    const code = button.node.previousSibling() orelse return;
    const text = code.textContentAlloc(doc.allocator) catch return;
    defer doc.allocator.free(text);
    clipboard.write(clipboard.context, text) catch return;
    button.didCopy();
}

/// Offline example of a CommonMark/GFM tree mounted on the standalone UI.
/// The pinned source is allysonsilva's Full-Markdown.md, revision
/// fa8048a906ebed3c445d08b20c9173afd1b4a1e5. The example has no editor
/// services or HTML engine. Raw HTML stays readable and remote images
/// use their alt text without making requests from the gallery.
const FullMarkdown = struct {
    definitions: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn append(allocator: std.mem.Allocator, parent: *ui.Node) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const root = try markdown.parse(scratch, @embedFile("Full-Markdown.md"), .{ .gfm = true });
        var sample: FullMarkdown = .{};
        try sample.collect(scratch, root);
        try sample.children(parent, root);
    }

    fn collect(self: *FullMarkdown, allocator: std.mem.Allocator, node: *const markdown.Node) !void {
        if (node.data == .definition) {
            const def = node.data.definition;
            const entry = try self.definitions.getOrPut(allocator, def.identifier);
            if (!entry.found_existing) entry.value_ptr.* = def.url;
        }
        var child = node.first_child;
        while (child) |item| : (child = item.next) try self.collect(allocator, item);
    }

    fn children(self: *const FullMarkdown, parent: *ui.Node, node: *const markdown.Node) anyerror!void {
        var child = node.first_child;
        var dest = parent;
        while (child) |item| : (child = item.next) {
            if (item.data == .html) {
                const raw = item.data.html;
                if (std.ascii.eqlIgnoreCase(raw, "<del>")) {
                    dest = try element(parent, .del, 0);
                } else if (std.ascii.eqlIgnoreCase(raw, "</del>")) {
                    dest = parent;
                } else if (node.data == .root) {
                    try addCodeBlock(parent, 1, std.mem.trimEnd(u8, raw, "\n"));
                } else try addRun(parent, raw, .{ .color = code_color });
                continue;
            }
            try self.render(dest, item);
        }
    }

    fn render(self: *const FullMarkdown, parent: *ui.Node, node: *const markdown.Node) !void {
        const gap: usize = if (node.parent.?.data == .root or (node.data == .paragraph and node.prev != null)) 1 else 0;
        const target = switch (node.data) {
            .heading => |heading| blk: {
                const is_gui = parent.ownerDocument().viewport.mode == .gui;
                const tags = [_]ui.dom.Tag{ .h1, .h2, .h3, .h4, .h5, .h6 };
                const title = try element(parent, tags[heading.depth - 1], gap);
                try title.setStyleField(.color, if (is_gui) gui_heading_color else heading_color);
                if (heading.depth <= 2 and !is_gui) try title.setStyleField(.underline, true);
                break :blk title;
            },
            .paragraph => try element(parent, .p, gap),
            .text => |value| return addRun(parent, value, .{}),
            .emphasis => try element(parent, .em, 0),
            .strong => try element(parent, .strong, 0),
            .delete => try element(parent, .del, 0),
            .break_ => try element(parent, .br, 0),
            .inline_code => |value| {
                const is_gui = parent.ownerDocument().viewport.mode == .gui;
                const code = try element(parent, .code, 0);
                if (is_gui) {
                    try code.setStyle(.{
                        .background = gui_inline_code_bg,
                        .border_radius = ui.CornerRadiiDecl.all(4),
                        .padding = .{ .left = 4, .right = 4, .unit = .px },
                        .font_size = 13.0,
                    });
                    return addRun(code, value, .{ .color = gui_text_color });
                }
                return addRun(code, value, key_style);
            },
            .code => |code| {
                // Drop just the parser's final line break, preserving blank lines.
                const value = std.mem.cutSuffix(u8, code.value, "\n") orelse code.value;
                if (value.len != 0) try addCodeBlock(parent, gap, value);
                return;
            },
            .blockquote, .thematic_break => blk: {
                const block = try element(parent, if (node.data == .blockquote) .blockquote else .hr, gap);
                try block.setStyleField(.border_color, rule_color);
                break :blk block;
            },
            .list => |list| blk: {
                const group = try addList(parent, if (list.ordered) .ol else .ul, gap);
                var buffer: [24]u8 = undefined;
                if (list.start) |start| try group.setAttribute("start", try std.fmt.bufPrint(&buffer, "{d}", .{start}));
                break :blk group;
            },
            .list_item => |item| blk: {
                const li = try addItem(parent);
                if (item.checked) |checked| {
                    try addCheckbox(li, checked);
                    if (node.first_child) |first| {
                        if (first.data == .paragraph) {
                            try self.children(li, first);
                            var rest = first.next;
                            while (rest) |block| : (rest = block.next) try self.render(li, block);
                            return;
                        }
                    }
                }
                break :blk li;
            },
            .link, .link_reference => blk: {
                const href = if (node.data == .link) node.data.link.url else self.definitions.get(node.data.link_reference.identifier) orelse "";
                const link = try element(parent, .a, 0);
                try link.setAttribute("href", href);
                try link.setStyle(.{ .color = link_color, .underline = true });
                break :blk link;
            },
            .image, .image_reference => {
                const image = try element(parent, .img, 0);
                const alt = if (node.data == .image) node.data.image.alt else node.data.image_reference.alt;
                try image.setAttribute("alt", alt);
                return;
            },
            .footnote_definition, .footnote_reference => blk: {
                const definition = node.data == .footnote_definition;
                const label = if (definition) node.data.footnote_definition.label else node.data.footnote_reference.label;
                const host = if (definition) try element(parent, .div, gap) else parent;
                const sup = try element(host, .sup, 0);
                try sup.setStyle(.{ .color = link_color });
                _ = try sup.appendText("[");
                _ = try sup.appendText(label);
                _ = try sup.appendText("]");
                break :blk host;
            },
            .table => |table| {
                const grid = try element(parent, .table, gap);
                try grid.setStyleField(.border_color, rule_color);
                const head = try element(grid, .thead, 0);
                const body = try element(grid, .tbody, 0);
                var row = node.first_child;
                while (row) |item| : (row = item.next) {
                    const header = item == node.first_child;
                    const tr = try element(if (header) head else body, .tr, 0);
                    var column: usize = 0;
                    var cell = item.first_child;
                    while (cell) |value| : (cell = value.next) {
                        const td = try element(tr, if (header) .th else .td, 0);
                        const align_ = if (column < table.align_.len) table.align_[column] else .none;
                        try td.setStyleField(.text_align, switch (align_) {
                            .center => .center,
                            .right => .right,
                            else => .left,
                        });
                        try self.children(td, value);
                        column += 1;
                    }
                }
                return;
            },
            else => return,
        };
        try self.children(target, node);
    }
};

test "Markdown fills the gallery pane and keeps the scrollbar at its right edge on resize" {
    const t = std.testing;
    const example = try markdownExample(t.allocator);
    defer example.deinit.?(example.context);
    const scene: *Scene = @ptrCast(@alignCast(example.context.?));
    var window = try ui.Window.init(t.allocator, .{ .cols = 100, .rows = 42 });
    defer window.deinit();
    const doc = window.document();
    const sidebar = 16;
    for ([_]common.Size{ .{ .width = 100, .height = 42 }, .{ .width = 64, .height = 20 } }) |size| {
        try window.resize(size.width, size.height);
        doc.clear();
        const root = try doc.createElement(.div);
        doc.setRoot(root);
        const pane = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = sidebar },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(size.width - sidebar) },
            .height = .{ .cells = @floatFromInt(size.height) },
        });
        try example.build(example.context, doc, pane, .{ .width = size.width - sidebar, .height = size.height });
        try window.paintFrame();
        const grid = window.grid();
        try t.expectEqual(size.width - sidebar - 1, scene.scroll_view.viewportWidth());
        try t.expectEqual(size.height, scene.scroll_view.viewport_height);
        try t.expectEqual(ui.cell.packColor(panel_background), grid.bg[grid.index(sidebar, 0)]);
        try t.expectEqual(ui.cell.packColor(scrollbar_track_color), grid.bg[grid.index(size.width - 1, size.height - 1)]);
    }
}

test "Quick Open icons stay inline with their labels and keys as cell size changes" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const example = try markdownExample(allocator);
    defer example.deinit.?(example.context);
    example.provide_io.?(example.context, std.testing.io);
    const images = example.images.?;
    images.setProtocol(.unicode_placeholders);
    var window = try ui.Window.init(allocator, .{ .cols = 48, .rows = 24, .image_runtime = images });
    defer window.deinit();
    const doc = window.document();

    for ([_]struct { cell_w: usize, cell_h: usize, cols: usize, rows: usize }{
        .{ .cell_w = 6, .cell_h = 12, .cols = 3, .rows = 2 },
        .{ .cell_w = 18, .cell_h = 36, .cols = 1, .rows = 1 },
    }) |size| {
        images.setCellSize(size.cell_w, size.cell_h);
        doc.clear();
        const root = try doc.createElement(.div);
        doc.setRoot(root);
        try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
        try window.paintFrame();

        const grid = window.grid();
        const marker = ui.image.placeholder_codepoint;
        try std.testing.expectEqual(shortcuts.len * size.cols * size.rows, std.mem.count(u32, grid.cluster, &.{marker}));
        const first = std.mem.indexOfScalar(u32, grid.cluster, marker) orelse return error.MissingIcon;
        for ([_][]const u8{ "Linux Ctrl+P", "macOS ⌘P", "Windows Ctrl+P" }, 1..) |label, i| {
            const baseline = first / grid.cols + i * size.rows - 1;
            const line = try grid.rowText(allocator, baseline);
            defer allocator.free(line);
            try std.testing.expect(std.mem.indexOf(u8, line, "• ") != null);
            try std.testing.expect(std.mem.indexOf(u8, line, label) != null);
            try std.testing.expectEqual(marker, grid.cluster[grid.index(first % grid.cols, baseline)]);
        }

        // Drag across the label following the image, stopping before the key.
        const x = first % grid.cols + size.cols + 1;
        const y = first / grid.cols + size.rows - 1;
        try expectDrag(&window, x, y, x + "Linux".len, y, "Linux");
        const selected = ui.cell.packColor(.{ .r = 38, .g = 79, .b = 120 });
        try std.testing.expectEqual(selected, grid.bg[grid.index(x, y)]);
        try std.testing.expectEqual(selected, grid.bg[grid.index(x + 4, y)]);
        try std.testing.expect(grid.bg[grid.index(x + 5, y)] != selected);
        const bullet_x = first % grid.cols - 2;
        const windows_y = first / grid.cols + shortcuts.len * size.rows - 1;
        try expectDrag(&window, bullet_x, y, x + "Windows Ctrl+P".len, windows_y, "• Linux Ctrl+P\n• macOS ⌘P\n• Windows Ctrl+P");
    }
}

fn expectDrag(window: *ui.Window, x: usize, y: usize, end_x: usize, end_y: usize, expected: []const u8) !void {
    var router = common.MouseRouter{};
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
    var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = end_x, .y = end_y };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = end_x, .y = end_y };
    try router.dispatch(window, &down);
    try router.dispatch(window, &move);
    try router.dispatch(window, &up);
    try window.paintFrame();
    const doc = window.document();
    const scope = doc.text_selection.scope orelse return error.MissingSelection;
    const value = try ui.text_selection.copy(scope, doc.text_selection.selection, std.testing.allocator);
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings(expected, value);
}

test "Markdown tasks use disabled checkbox inputs with selectable labels" {
    const allocator = std.testing.allocator;
    const example = try markdownExample(allocator);
    defer example.deinit.?(example.context);
    const scene: *Scene = @ptrCast(@alignCast(example.context.?));
    scene.expanded = false;
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 26 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();

    const grid = window.grid();
    const first = std.mem.indexOfScalar(u32, grid.cluster, '☑') orelse return error.MissingCheckbox;
    const x = first % grid.cols;
    const y = first / grid.cols;
    for ([_]bool{ true, false }, 0..) |checked, offset| {
        const input = (try window.elementFromPoint(x, y + offset)) orelse return error.MissingInput;
        try std.testing.expect(input.isCheckbox());
        try std.testing.expect(input.isDisabled());
        try std.testing.expectEqual(checked, input.isChecked());
    }
    try expectDrag(&window, x + 2, y, x + 6, y + 1, "done\ntodo");
}

test "Markdown selection spans styled runs, wrapped text and separate paragraphs" {
    const allocator = std.testing.allocator;
    const example = try markdownExample(allocator);
    defer example.deinit.?(example.context);
    var window = try ui.Window.init(allocator, .{ .cols = 26, .rows = 24 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();

    // "Type a file name and" wraps before "press Enter." on this viewport.
    try expectDrag(&window, 8, 9, 1, 8, "Type a file name and press E");
    try expectDrag(&window, 10, 0, 18, 2, "Markdown\nLaunch Quick Open");
}

test "Markdown table selection stays in the column under the pointer" {
    const allocator = std.testing.allocator;
    const example = try markdownExample(allocator);
    defer example.deinit.?(example.context);
    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 26 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    const scene: *Scene = @ptrCast(@alignCast(example.context.?));
    _ = scene.scroll_view.scrollTo(std.math.maxInt(usize));
    try window.paintFrame();

    const grid = window.grid();
    const heading = std.mem.indexOf(u32, grid.cluster, &.{ 'v', 'a', 'l', 'u', 'e' }) orelse return error.MissingTable;
    const x = heading % grid.cols;
    const y = heading / grid.cols;
    try expectDrag(&window, x, y, x + 5, y, "value");
    try expectDrag(&window, x + 5, y, x, y, "value");
    try expectDrag(&window, x, y + 2, x + 1, y + 2, "1");
}

fn clickAt(window: *ui.Window, x: usize, y: usize) !void {
    var router = common.MouseRouter{};
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };
    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = x, .y = y };
    try router.dispatch(window, &down);
    try router.dispatch(window, &up);
    try window.paintFrame();
}

fn moveTo(window: *ui.Window, x: usize, y: usize) !void {
    var router = common.MouseRouter{};
    var move = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
    try router.dispatch(window, &move);
    try window.paintFrame();
}

test "Full-Markdown Headers block copies unwrapped text and keeps the check until block exit" {
    const t = std.testing;
    const example = try markdownExample(t.allocator);
    defer example.deinit.?(example.context);
    var window = try ui.Window.init(t.allocator, .{ .cols = 44, .rows = 24 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();
    const grid = window.grid();
    const first = std.mem.indexOf(u32, grid.cluster, &.{ '#', ' ', 'h', '1' }) orelse return error.MissingHeaderCode;
    const x = first % grid.cols;
    const y = first / grid.cols;
    try t.expect(std.mem.indexOfScalar(u32, grid.cluster, '\u{ebcc}') == null);
    try moveTo(&window, x, y + 1);
    const icon = std.mem.indexOfScalar(u32, grid.cluster, '\u{ebcc}') orelse return error.MissingCopyButton;
    const column = icon % grid.cols;
    const row = icon / grid.cols;
    try t.expectEqual(y - 1, row);
    try t.expect(column >= grid.cols - 5 and column < grid.cols - 3);
    try moveTo(&window, column, row);
    try clickAt(&window, column, row);
    try t.expectEqual(@as(u32, '\u{ebcc}'), grid.cluster[icon]); // No clipboard.

    const Capture = struct {
        fn write(ctx: *anyopaque, value: []const u8) !void {
            const out: *std.Io.Writer = @ptrCast(@alignCast(ctx));
            try out.writeAll(value);
        }
    };
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    doc.selection_clipboard = .{ .context = &out.writer, .write = Capture.write };
    try clickAt(&window, column, row);
    var fences = std.mem.splitSequence(u8, @embedFile("Full-Markdown.md"), "```");
    _ = fences.next();
    const expected = try std.mem.replaceOwned(u8, t.allocator, fences.next().?, "\r\n", "\n");
    defer t.allocator.free(expected);
    try t.expectEqualStrings(std.mem.trim(u8, expected, "\n"), out.written());
    try t.expectEqual(@as(u32, '\u{eab2}'), grid.cluster[icon]);
    try t.expectEqual(ui.cell.packColor(common.rgb(0x73, 0xc9, 0x91)), grid.fg[icon]);
    try moveTo(&window, x, y);
    try t.expectEqual(@as(u32, '\u{eab2}'), grid.cluster[icon]);
    try moveTo(&window, column, row);
    try t.expectEqual(@as(u32, '\u{eab2}'), grid.cluster[icon]);
    try moveTo(&window, x, y + 1);
    try moveTo(&window, x, 0);
    try t.expectEqual(@as(u32, ' '), grid.cluster[icon]);
    try moveTo(&window, x, y);
    try t.expectEqual(@as(u32, '\u{ebcc}'), grid.cluster[icon]);
}

test "Full-Markdown disclosure reflows the scrollbar, retains state and keeps the sample selectable" {
    const t = std.testing;
    const example = try markdownExample(t.allocator);
    defer example.deinit.?(example.context);
    const scene: *Scene = @ptrCast(@alignCast(example.context.?));
    var window = try ui.Window.init(t.allocator, .{ .cols = 60, .rows = 26 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();
    const grid = window.grid();
    const marker = std.mem.indexOfScalar(u32, grid.cluster, '▾') orelse return error.MissingDisclosure;
    const x = marker % grid.cols;
    const y = marker / grid.cols;
    const expanded = scene.scroll_view.maxScroll();
    try t.expect(expanded > 300);
    const body = try root.textContentAlloc(t.allocator);
    defer t.allocator.free(body);
    for ([_][]const u8{ "Headers", "Finish my changes", "Tables", "YouTube Videos" }) |label| try t.expect(std.mem.indexOf(u8, body, label) != null);
    try expectDrag(&window, x, y + 2, x + 7, y + 2, "Headers");
    try clickAt(&window, x + 4, y);
    try t.expect(!scene.expanded);
    try t.expect(scene.scroll_view.maxScroll() < 50);
    try t.expectEqual(@as(u32, '▸'), window.grid().cluster[marker]);
    doc.clear();
    const fresh = try doc.createElement(.div);
    doc.setRoot(fresh);
    try example.build(example.context, doc, fresh, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();
    try t.expectEqual(@as(u32, '▸'), window.grid().cluster[marker]);
    try clickAt(&window, x, y);
    try t.expect(scene.expanded);
    try t.expectEqual(expanded, scene.scroll_view.maxScroll());
    try expectDrag(&window, x, y + 2, x + 7, y + 2, "Headers");
}

test "GUI Quick Open icons render at their intrinsic 16x16 logical pixel size" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const t = std.testing;
    const example = try markdownExample(t.allocator);
    defer example.deinit.?(example.context);
    example.provide_io.?(example.context, t.io);

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(t.allocator, .{ .title = "Markdown GUI", .width = 960, .height = 720 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .font_family = .system_ui,
        .font_size = 14.0,
    });
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });

    const list = try host.renderFrame();
    var image_count: usize = 0;
    for (list.items()) |cmd| {
        if (cmd == .draw_image) {
            const dest = cmd.draw_image.dest;
            try t.expectApproxEqAbs(@as(f64, 16.0), dest.floatW(), 0.01);
            try t.expectApproxEqAbs(@as(f64, 16.0), dest.floatH(), 0.01);
            image_count += 1;
        }
    }
    try t.expectEqual(shortcuts.len, image_count);
}
