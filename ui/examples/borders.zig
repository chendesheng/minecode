//! Border, padding and margin boxes, including an absolute child placed inside
//! the parent's padding box.
//!
//! Run with `cd ui && zig build example-borders`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const example = try bordersExample(allocator);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn bordersExample(allocator: std.mem.Allocator) !common.Example {
    _ = allocator;
    return .{ .title = "borders", .build = build };
}

fn build(
    _: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    if (doc.viewport.mode == .gui) {
        try buildGui(doc, parent);
        return;
    }

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = common.rgb(18, 18, 24),
    });

    _ = try common.addLabel(doc, root, "box model", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 1 },
    }, .{ .color = common.rgb(255, 255, 255), .bold = true });

    // Outer box: 26x8 content + 1 padding + 1 border on every side.
    const outer = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 26 },
        .height = .{ .cells = 8 },
        .padding = ui.EdgeDecl.all(1),
        .border = ui.EdgeDecl.all(1),
        .border_color = common.rgb(120, 220, 160),
        .background = common.rgb(28, 32, 44),
    });
    _ = try common.addText(doc, outer, "border + padding", .{
        .color = common.rgb(255, 255, 255),
        .bold = true,
    });

    // Absolute child: left/top resolve against the parent's padding box; the
    // margin box is what gets anchored.
    const inner = try common.addBox(doc, outer, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 18 },
        .height = .{ .cells = 2 },
        .margin = ui.MarginDecl.all(1),
        .padding = ui.EdgeDecl.all(1),
        .border = ui.EdgeDecl.all(1),
        .border_color = common.rgb(230, 170, 100),
        .background = common.rgb(42, 46, 60),
    });
    _ = try common.addText(doc, inner, "margin + border", .{
        .color = common.rgb(230, 200, 140),
    });

    // Margin box anchored by left/top: border starts after the margin.
    const shifted = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 36 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 18 },
        .height = .{ .cells = 8 },
        .margin = ui.MarginDecl.all(2),
        .padding = ui.EdgeDecl.all(1),
        .border = ui.EdgeDecl.all(1),
        .border_color = common.rgb(200, 140, 220),
        .background = common.rgb(34, 28, 42),
        .overflow = .hidden,
    });
    _ = try common.addText(doc, shifted, "left/top anchor the margin box", .{
        .color = common.rgb(220, 190, 240),
    });

    _ = try common.addLabel(doc, root, "outer content 26x8; inner is absolute; shifted clips overflow", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = @floatFromInt(size.height -| 2) },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 1 },
    }, .{ .color = common.rgb(140, 140, 160) });
}

fn buildGui(doc: *ui.Document, parent: *ui.Node) !void {
    const in_gallery = parent.getAttribute("data-gallery-chrome") != null;
    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .flex_direction = .column,
        .padding = .{ .top = if (in_gallery) 20 else 24, .right = 28, .bottom = 24, .left = 28, .unit = .px },
        .background = common.rgb(18, 18, 22),
        .font_family = .system_ui,
        .font_size = 13.5,
        .overflow = .hidden,
    });

    if (!in_gallery) {
        const title = try doc.createElement(.h1);
        try title.setStyle(.{
            .margin = .{ .bottom = .{ .px = 16 } },
            .color = common.rgb(242, 242, 248),
            .font_family = .system_ui,
            .flex_shrink = 0,
        });
        _ = try title.appendText("Borders, Radius & Shadows");
        _ = try root.appendChild(title);
    }

    // Row 1: Border widths (1px, 2px, 4px, asymmetric accent)
    try addSectionTitle(doc, root, "Border widths");
    const widths_row = try addRow(doc, root);
    try addCard(doc, widths_row, "1px solid", .{
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .solid,
        .border_color = common.rgb(100, 110, 134),
        .border_radius = ui.CornerRadiiDecl.all(6),
    });
    try addCard(doc, widths_row, "2px solid", .{
        .border = ui.EdgeDecl.allPx(2),
        .border_style = .solid,
        .border_color = common.rgb(86, 156, 246),
        .border_radius = ui.CornerRadiiDecl.all(6),
    });
    try addCard(doc, widths_row, "4px solid", .{
        .border = ui.EdgeDecl.allPx(4),
        .border_style = .solid,
        .border_color = common.rgb(104, 210, 156),
        .border_radius = ui.CornerRadiiDecl.all(8),
    });
    try addCard(doc, widths_row, "4px left + 1px", .{
        .border = .{ .top = 1, .right = 1, .bottom = 1, .left = 4, .unit = .px },
        .border_style = .solid,
        .border_color = common.rgb(242, 184, 96),
        .border_radius = ui.CornerRadiiDecl.all(6),
    });

    // Row 2: CSS border styles (solid, dashed, dotted, double)
    try addSectionTitle(doc, root, "Border styles");
    const styles_row = try addRow(doc, root);
    try addCard(doc, styles_row, "solid", .{
        .border = ui.EdgeDecl.allPx(2),
        .border_style = .solid,
        .border_color = common.rgb(140, 148, 174),
        .border_radius = ui.CornerRadiiDecl.all(8),
    });
    try addCard(doc, styles_row, "dashed", .{
        .border = ui.EdgeDecl.allPx(2),
        .border_style = .dashed,
        .border_color = common.rgb(130, 186, 255),
        .border_radius = ui.CornerRadiiDecl.all(8),
    });
    try addCard(doc, styles_row, "dotted", .{
        .border = ui.EdgeDecl.allPx(2),
        .border_style = .dotted,
        .border_color = common.rgb(208, 146, 240),
        .border_radius = ui.CornerRadiiDecl.all(8),
    });
    try addCard(doc, styles_row, "double (4px)", .{
        .border = ui.EdgeDecl.allPx(4),
        .border_style = .double,
        .border_color = common.rgb(112, 212, 172),
        .border_radius = ui.CornerRadiiDecl.all(8),
    });

    // Row 3: Border radius & box shadows
    try addSectionTitle(doc, root, "Border radius & box-shadow");
    const radii_row = try addRow(doc, root);
    try addCard(doc, radii_row, "radius 0px", .{
        .border = ui.EdgeDecl.allPx(1),
        .border_color = common.rgb(80, 84, 100),
        .border_radius = ui.CornerRadiiDecl.all(0),
    });
    try addCard(doc, radii_row, "radius 12px + shadow", .{
        .border = ui.EdgeDecl.allPx(1),
        .border_color = common.rgb(74, 78, 96),
        .border_radius = ui.CornerRadiiDecl.all(12),
        .box_shadow = .{ .offset_y = 6, .blur_radius = 20, .color = .{ .r = 0, .g = 0, .b = 0, .a = 135 } },
    });
    try addCard(doc, radii_row, "pill (24px)", .{
        .border = ui.EdgeDecl.allPx(1),
        .border_color = common.rgb(78, 138, 246),
        .border_radius = ui.CornerRadiiDecl.all(24),
        .box_shadow = .{ .offset_y = 4, .blur_radius = 16, .color = .{ .r = 47, .g = 129, .b = 247, .a = 72 } },
    });
    try addCard(doc, radii_row, "asymmetric corners", .{
        .border = ui.EdgeDecl.allPx(2),
        .border_color = common.rgb(230, 168, 98),
        .border_radius = .{ .top_left = 18, .top_right = 4, .bottom_right = 18, .bottom_left = 4 },
        .box_shadow = .{ .offset_x = 3, .offset_y = 6, .blur_radius = 16, .color = .{ .r = 0, .g = 0, .b = 0, .a = 120 } },
    });
}

fn addSectionTitle(doc: *ui.Document, parent: *ui.Node, label: []const u8) !void {
    const box = try doc.createElement(.h3);
    try box.setStyle(.{
        .margin = .{ .bottom = .{ .px = 10 } },
        .color = common.rgb(164, 168, 186),
        .font_family = .system_ui,
        .font_size = 13.0,
        .flex_shrink = 0,
    });
    _ = try box.appendText(label);
    _ = try parent.appendChild(box);
}

fn addRow(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    return common.addBox(doc, parent, .{
        .display = .flex,
        .flex_direction = .row,
        .gap = ui.GapDecl.allPx(16),
        .margin = .{ .bottom = .{ .px = 22 } },
        .flex_shrink = 0,
    });
}

fn addCard(doc: *ui.Document, row: *ui.Node, text: []const u8, extra: ui.Style) !void {
    const base = ui.Style{
        .width = .{ .px = 148 },
        .height = .{ .px = 48 },
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .background = common.rgb(28, 30, 38),
        .flex_shrink = 0,
    };
    const card = try common.addBox(doc, row, base.merge(extra));
    _ = try common.addText(doc, card, text, .{
        .color = common.rgb(232, 234, 244),
        .font_family = .system_ui,
        .font_size = 12.5,
    });
}
