//! Text layout for wide Unicode: CJK, combining sequences, flags and emoji ZWJ
//! clusters. The panels exercise wrapping and clipping; the overlay at the
//! bottom draws single-line labels through `ui.text.drawEllipsis` to show the
//! same cell policy at a hard edge.
//!
//! Run with `cd ui && zig build example-cjk`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const background = common.rgb(18, 18, 24);
const panel_background = common.rgb(30, 34, 48);
const text_color = common.rgb(220, 220, 235);
const dim = common.rgb(140, 140, 160);
const accent = common.rgb(120, 170, 255);

const sample = "终端 UI 需要把每个汉字算作两列，并在右边界换行。";
const mixed = "可视化 Go 编译助手：交叉编译、CGO/Zig 可移植 Linux";
const family = "👨\u{200D}👩\u{200D}👧";
const flag = "🇬🇷";
const composed = "e\u{0301}";

const Scene = struct {
    allocator: std.mem.Allocator,
    height: usize = 24,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const example = try cjkExample(allocator);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn cjkExample(allocator: std.mem.Allocator) !common.Example {
    const scene = try allocator.create(Scene);
    scene.* = .{ .allocator = allocator };
    return .{
        .title = "cjk",
        .context = scene,
        .build = build,
        .deinit = deinitScene,
        .overlay = .{ .context = scene, .paint = paintOverlay },
    };
}

fn deinitScene(context: ?*anyopaque) void {
    const scene: *Scene = @ptrCast(@alignCast(context.?));
    scene.allocator.destroy(scene);
}

fn panel(
    doc: *ui.Document,
    root: *ui.Node,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
) !*ui.Node {
    return common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = @floatCast(x) },
        .top = .{ .cells = @floatCast(y) },
        .width = .{ .cells = @floatCast(width) },
        .height = .{ .cells = @floatCast(height) },
        .padding = ui.EdgeDecl.all(1),
        .background = panel_background,
        .overflow = .hidden,
    });
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const scene: *Scene = @ptrCast(@alignCast(context.?));
    scene.height = size.height;

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
    });

    _ = try common.addLabel(doc, root, "CJK and emoji text layout", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 1 },
    }, .{ .color = accent, .bold = true });

    var summary: [160]u8 = undefined;
    const summary_text = std.fmt.bufPrint(&summary, "widths: 可视化={d}  {s}={d}  📚={d}  {s}={d}  {s}={d}", .{
        ui.text.width("可视化"),
        composed,
        ui.text.width(composed),
        ui.text.width("📚"),
        family,
        ui.text.width(family),
        flag,
        ui.text.width(flag),
    }) catch "widths unavailable";
    _ = try common.addLabel(doc, root, summary_text, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 78 },
        .height = .{ .cells = 1 },
    }, .{ .color = dim });

    const wrap_panel = try panel(doc, root, 2, 3, 24, 6);
    _ = try common.addLabel(doc, wrap_panel, "wrap: " ++ sample, .{
        .width = .{ .percent = 100 },
        .height = .{ .cells = 4 },
        .white_space = .normal,
    }, .{
        .color = text_color,
        .white_space = .normal,
    });

    const clip_panel = try panel(doc, root, 28, 3, 22, 6);
    _ = try common.addLabel(doc, clip_panel, "nowrap + overflow hidden: " ++ mixed, .{
        .width = .{ .percent = 100 },
        .height = .{ .cells = 4 },
        .white_space = .nowrap,
    }, .{
        .color = text_color,
        .white_space = .nowrap,
    });

    const cluster_panel = try panel(doc, root, 2, 10, 48, 3);
    _ = try common.addLabel(doc, cluster_panel, "graphemes: " ++ composed ++ "  " ++ family ++ "  " ++ flag ++ "  🏳\u{FE0F}\u{200D}🌈", .{
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
    }, .{
        .color = text_color,
        .white_space = .pre,
    });
}

fn paintOverlay(context: ?*anyopaque, grid: *ui.CellGrid) void {
    const scene: *Scene = @ptrCast(@alignCast(context.?));
    if (scene.height < 12) return;

    const text_style = ui.cell.PaintStyle{
        .fg = ui.cell.packColor(text_color),
        .bg = ui.cell.packColor(background),
    };
    const heading_style = ui.cell.PaintStyle{
        .fg = ui.cell.packColor(accent),
        .bg = ui.cell.packColor(background),
    };

    const top = scene.height -| 6;
    _ = ui.text.drawEllipsis(grid, 2, top, 72, "ui.text.drawEllipsis: one line clipped by terminal cells", heading_style);
    _ = ui.text.drawEllipsis(grid, 2, top + 2, 28, sample, text_style);
    _ = ui.text.drawEllipsis(grid, 32, top + 2, 24, "混合 " ++ family ++ " 与汉字不会在中间切断。", text_style);
    _ = ui.text.drawEllipsis(grid, 2, top + 3, 28, mixed, text_style);
    _ = ui.text.drawEllipsis(grid, 32, top + 3, 24, "宽字符换行从整列开始：" ++ sample, text_style);
    _ = ui.text.drawEllipsis(grid, 2, top + 4, 72, "ellipsis replaces the last cell instead of painting outside the list row", text_style);
}
