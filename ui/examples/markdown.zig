//! Markdown: headings, inline images, links, shortcuts, lists, block quotes, code,
//! thematic breaks and a GFM table rendered with the `ui` cell primitives.
//! Scroll with the wheel. The scrollbar tracks the laid-out document height.
//!
//! Run with `zig build ui-example-markdown` from the checkout root.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const background = common.rgb(18, 18, 24);
const panel_background = common.rgb(24, 26, 34);
const text_color = common.rgb(204, 204, 204);
const dim = common.rgb(140, 140, 160);
const heading_color = common.rgb(235, 235, 235);
const code_color = common.rgb(215, 186, 125);
const code_background = common.rgb(30, 30, 30);
const link_color = common.rgb(55, 148, 255);
const rule_color = common.rgb(90, 90, 90);
const scrollbar_track_color = common.rgb(34, 36, 46);
const scrollbar_thumb_color = common.rgb(96, 102, 128);

const rule_text = "────────────────────────────────────────────────────";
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
};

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

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
    });

    const panel_width: usize = @max(@min(size.width -| 4, 58), 1);
    const panel_height: usize = @max(@min(size.height -| 2, 24), 1);
    const previous_scroll = if (scene.initialized) scene.scroll_view.scrollTop() else 0;
    try scene.scroll_view.init(doc, root, .{
        .left = 2,
        .top = 1,
        .width = panel_width,
        .height = panel_height,
        // Reserve the scrollbar before measuring the wrapping document.
        .content_height = panel_height + 1,
        .background = panel_background,
        .track_color = scrollbar_track_color,
        .thumb_color = scrollbar_thumb_color,
    });
    scene.initialized = true;

    const content = try common.addBox(doc, scene.scroll_view.contentNode(), .{
        .margin = .{ .left = .{ .cells = 1 }, .right = .{ .cells = 1 } },
        .color = text_color,
        .user_select = .text,
        .pointer = .text,
    });
    try addContent(scene, doc, content, scene.scroll_view.viewportWidth() -| 2);
    try doc.defaultView().?.ensureLayout();
    scene.scroll_view.setContentSize(scene.scroll_view.viewportWidth(), content.boundingRect().h.snap());
    _ = scene.scroll_view.scrollTo(previous_scroll);
}

fn addQuickOpen(scene: *Scene, doc: *ui.Document, content: *ui.Node) !void {
    const heading = try addRow(doc, content, 1);
    try addRun(heading, "Launch ", .{});
    try addRun(heading, "Quick Open", .{ .italic = true });

    const platforms = try addList(content, .ul, 1);
    for (shortcuts) |shortcut| {
        const row = try addItem(platforms);
        if (scene.images.enabled()) {
            const icon = try doc.createElement(.img);
            try icon.setStyle(.{ .margin = .{ .right = .{ .cells = 1 } } });
            if (scene.io) |io| try icon.setSrc(shortcut.src, io);
            _ = try row.appendChild(icon);
        }
        try addRun(row, shortcut.label, .{ .color = link_color, .underline = true });
        try addRun(row, " ", .{});
        try addRun(row, shortcut.key, key_style);
    }

    const hint = try addRow(doc, content, 1);
    try addRun(hint, "Type a file name and press ", .{});
    try addRun(hint, "Enter", key_style);
    try addRun(hint, ".", .{});
}

fn addContent(scene: *Scene, doc: *ui.Document, content: *ui.Node, row_width: usize) !void {
    var row = try addRow(doc, content, 0);
    try addRun(row, "Terminal Markdown", .{
        .color = heading_color,
        .bold = true,
        .underline = true,
    });

    try addQuickOpen(scene, doc, content);

    row = try addRow(doc, content, 1);
    try addRun(row, "Hover contents render as ", .{ .color = text_color });
    try addRun(row, "bold", .{ .color = text_color, .bold = true });
    try addRun(row, ", ", .{ .color = text_color });
    try addRun(row, "italic", .{ .color = text_color, .italic = true });
    try addRun(row, ", ", .{ .color = text_color });
    try addRun(row, "code", .{ .color = code_color });
    try addRun(row, " and ", .{ .color = text_color });
    try addRun(row, "links", .{ .color = link_color, .underline = true });

    row = try addRow(doc, content, 0);
    try addRun(row, "see ", .{ .color = text_color });
    try addRun(row, "docs", .{ .color = link_color, .underline = true });
    try addRun(row, " (https://example.com)", .{ .color = link_color, .dim = true });

    const items = try addList(content, .ul, 1);
    const first = try addItem(items);
    try addTextRow(doc, first, 0, "first item", .{ .color = text_color });
    const nested = try addList(first, .ul, 0);
    try addRun(try addItem(nested), "nested item", .{});
    const tasks = try addList(content, .ul, 0);
    try addTaskRow(doc, tasks, true, "done");
    try addTaskRow(doc, tasks, false, "todo");

    row = try addRow(doc, content, 1);
    try addRun(row, "│ ", .{ .color = rule_color, .dim = true });
    try addRun(row, "Quoted text", .{ .color = text_color });

    try addCodeRow(doc, content, 1, "  const answer = 42;");
    try addCodeRow(doc, content, 0, "  render(markdown);");

    row = try addRow(doc, content, 1);
    const rule_bytes = @min(rule_text.len, row_width * "─".len);
    try addRun(row, rule_text[0..rule_bytes], .{ .color = rule_color });

    try addTextRow(doc, content, 1, "┌───────┬───────┐", .{ .color = rule_color });
    row = try addRow(doc, content, 0);
    try addRun(row, "│ ", .{ .color = rule_color });
    try addRun(row, "name", .{ .color = heading_color, .bold = true });
    try addRun(row, "  │ ", .{ .color = rule_color });
    try addRun(row, "value", .{ .color = heading_color, .bold = true });
    try addRun(row, " │", .{ .color = rule_color });
    try addTextRow(doc, content, 0, "├───────┼───────┤", .{ .color = rule_color });
    row = try addRow(doc, content, 0);
    try addRun(row, "│ ", .{ .color = rule_color });
    try addRun(row, "alpha", .{ .color = text_color });
    try addRun(row, " │ ", .{ .color = rule_color });
    try addRun(row, "1", .{ .color = text_color });
    try addRun(row, "     │", .{ .color = rule_color });
    try addTextRow(doc, content, 0, "└───────┴───────┘", .{ .color = rule_color });

    row = try addRow(doc, content, 1);
    try addRun(row, "More Markdown", .{ .color = heading_color, .bold = true });

    try addTextRow(doc, content, 0, "Scroll with the wheel to read the rest.", .{ .color = dim });
    const topics = try addList(content, .ol, 0);
    for ([_][]const u8{ "headings", "lists", "tables" }) |topic| {
        try addRun(try addItem(topics), topic, .{});
    }
    try addCodeRow(doc, content, 1, "  const scroll = true;");
    try addCodeRow(doc, content, 0, "  reveal(more);");

    row = try addRow(doc, content, 1);
    try addRun(row, "│ ", .{ .color = rule_color, .dim = true });
    try addRun(row, "The scrollbar tracks", .{ .color = text_color });
    row = try addRow(doc, content, 0);
    try addRun(row, "│ ", .{ .color = rule_color, .dim = true });
    try addRun(row, "wrapped content.", .{ .color = text_color });
    try addTextRow(doc, content, 1, "End of document.", .{ .color = dim });
}

// Block flow lets each row grow around its inline content. Keep literal
// spaces in the table and code samples, and wrap prose in narrow galleries.
fn addRow(doc: *ui.Document, parent: *ui.Node, gap: usize) !*ui.Node {
    return common.addBox(doc, parent, .{
        .margin = .{ .top = .{ .cells = @floatFromInt(gap) } },
        .white_space = .pre_wrap,
        .overflow = .clip,
    });
}

fn addRun(row: *ui.Node, text: []const u8, style: ui.Style) !void {
    const run = try row.appendText(text);
    try run.setStyle(style);
}

fn addTextRow(doc: *ui.Document, parent: *ui.Node, gap: usize, text: []const u8, style: ui.Style) !void {
    const row = try addRow(doc, parent, gap);
    try addRun(row, text, style);
}

fn addList(parent: *ui.Node, tag: ui.dom.Tag, gap: usize) !*ui.Node {
    const list = try parent.document.createElement(tag);
    try list.setStyle(.{
        .margin = .{ .top = .{ .cells = @floatFromInt(gap) } },
        .white_space = .pre_wrap,
        .overflow = .clip,
    });
    return parent.appendChild(list);
}

fn addItem(list: *ui.Node) !*ui.Node {
    return list.appendChild(try list.document.createElement(.li));
}

fn addTaskRow(doc: *ui.Document, parent: *ui.Node, checked: bool, label: []const u8) !void {
    const row = try addItem(parent);
    // The checkbox takes the place of the generated bullet.
    try row.setStyle(.{ .display = .block });
    const color = if (checked) text_color else dim;
    const input = try doc.createElement(.input);
    try input.setAttribute("type", "checkbox");
    if (checked) try input.setAttribute("checked", "");
    try input.setDisabled(true);
    try input.setStyle(.{
        .display = .inline_,
        .color = color,
        .margin = .{ .right = .{ .cells = 1 } },
        .user_select = .none,
        .pointer = .default,
    });
    _ = try row.appendChild(input);
    try addRun(row, label, .{ .color = color });
}

fn addCodeRow(doc: *ui.Document, parent: *ui.Node, gap: usize, text: []const u8) !void {
    const row = try addRow(doc, parent, gap);
    var style = row.style().*;
    style.background = code_background;
    try row.setStyle(style);
    try addRun(row, text, .{ .color = code_color });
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
    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 24 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    try example.build(example.context, doc, root, .{ .width = doc.cols, .height = doc.rows });
    try window.paintFrame();

    // "Type a file name and" wraps before "press Enter." on this viewport.
    try expectDrag(&window, 10, 10, 3, 9, "Type a file name and press E");
    try expectDrag(&window, 12, 1, 20, 3, "Markdown\nLaunch Quick Open");
}
