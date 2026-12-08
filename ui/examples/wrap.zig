//! Text flow: normal wrapping, nowrap clipping/ellipsis, preformatted spaces and
//! per-line alignment.
//!
//! Run with `cd ui && zig build example-wrap`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const example = try wrapExample(allocator);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn wrapExample(allocator: std.mem.Allocator) !common.Example {
    _ = allocator;
    return .{ .title = "wrap", .build = build };
}

fn panel(
    doc: *ui.Document,
    root: *ui.Node,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    fill: ui.Color,
) !*ui.Node {
    return common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = @floatCast(x) },
        .top = .{ .cells = @floatCast(y) },
        .width = .{ .cells = @floatCast(width) },
        .height = .{ .cells = @floatCast(height) },
        .padding = ui.EdgeDecl.all(1),
        .background = fill,
        .overflow = .hidden,
    });
}

fn build(
    _: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    // The gallery reserves its own sidebar. Size every panel against the
    // scene's viewport, not an assumed 80-column terminal.
    const margin = 2;
    const gap = 1;
    const area = size.width -| (margin * 2);
    const two_columns = area >= 49;
    const left_width = @min(36, if (two_columns) ((area -| gap) / 2) -| 2 else area -| 2);
    const right_x = if (two_columns) margin + left_width + 2 + gap else margin;
    const right_area = size.width -| (right_x + margin);

    // A panel's declared width excludes its two padding cells. The two
    // comparison panels must fit within the *same* right-hand viewport.
    const pair_width = @min(18, (right_area -| (gap + 4)) / 2);
    const stack_pair = pair_width < 8;
    const comparison_width = if (stack_pair) @min(18, right_area -| 2) else pair_width;
    const comparison_top = 2;
    const comparison_bottom = comparison_top + if (stack_pair) @as(usize, 11) else 5;

    const normal_top = if (two_columns) 2 else comparison_bottom + gap;
    const normal_height: usize = if (two_columns) 7 else 5;
    const pre_top = normal_top + normal_height + 2 + gap;
    const pre_height: usize = if (two_columns) 5 else 2;
    const centered_top = if (two_columns) comparison_bottom + gap else pre_top + pre_height + 2 + gap;
    const centered_height: usize = if (two_columns) 5 else 3;
    const word_top = centered_top + centered_height + 2 + gap;

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = common.rgb(18, 18, 24),
    });

    _ = try common.addLabel(doc, root, "text flow", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(@min(60, area)) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = common.rgb(255, 255, 255), .bold = true });

    // normal: wrap at UAX #14 opportunities and grow the box height.
    const normal = try panel(doc, root, margin, @floatFromInt(normal_top), @floatFromInt(left_width), @floatFromInt(normal_height), common.rgb(30, 34, 48));
    _ = try common.addLabel(doc, normal, "normal text wraps at the last break opportunity that fits and lets a long unbreakable word overflow.", .{
        .width = .{ .percent = 100 },
        .white_space = .normal,
    }, .{
        .color = common.rgb(220, 220, 235),
        .white_space = .normal,
    });

    // The same overflowing label in two clipping blocks, using the initial
    // text-overflow: clip and explicit text-overflow: ellipsis.
    for ([_]ui.TextOverflow{ .clip, .ellipsis }, 0..) |mode, index| {
        const x = if (stack_pair) right_x else right_x + index * (comparison_width + 2 + gap);
        const y = comparison_top + if (stack_pair) index * 6 else 0;
        const clipped = try panel(doc, root, @floatFromInt(x), @floatFromInt(y), @floatFromInt(comparison_width), 3, common.rgb(42, 30, 30));
        _ = try common.addLabel(doc, clipped, @tagName(mode), .{
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
        }, .{ .color = common.rgb(235, 200, 200), .bold = true });
        for ([_][]const u8{ "gallery_qualification.zig", "文件 👩‍💻 — long label" }) |value| {
            _ = try common.addLabel(doc, clipped, value, .{
                .width = .{ .percent = 100 },
                .height = .{ .cells = 1 },
                .white_space = .nowrap,
                .overflow = .hidden,
                .text_overflow = mode,
                .color = common.rgb(235, 200, 200),
            }, .{});
        }
    }

    // pre: indentation and runs of spaces survive.
    const pre = try panel(doc, root, margin, @floatFromInt(pre_top), @floatFromInt(left_width), @floatFromInt(pre_height), common.rgb(26, 40, 32));
    _ = try common.addLabel(doc, pre, "  indented\n    code   keeps   spaces", .{
        .width = .{ .percent = 100 },
        .white_space = .pre,
    }, .{
        .color = common.rgb(200, 230, 205),
        .white_space = .pre,
    });

    // text-align applies to each wrapped line.
    const centered = try panel(doc, root, @floatFromInt(right_x), @floatFromInt(centered_top), @floatFromInt(@min(38, right_area -| 2)), @floatFromInt(centered_height), common.rgb(36, 32, 52));
    _ = try common.addLabel(doc, centered, "each wrapped line is centered independently", .{
        .width = .{ .percent = 100 },
        .text_align = .center,
    }, .{
        .color = common.rgb(220, 210, 245),
        .white_space = .normal,
    });

    // The long word has no break opportunity, so it spills out of its box.
    const word = try panel(doc, root, @floatFromInt(right_x), @floatFromInt(word_top), @floatFromInt(@min(20, right_area -| 2)), 3, common.rgb(48, 42, 24));
    _ = try common.addLabel(doc, word, "supercalifragilisticexpialidocious", .{
        .width = .{ .percent = 100 },
        .white_space = .normal,
    }, .{
        .color = common.rgb(240, 225, 160),
        .white_space = .normal,
    });
}

test "wrap example keeps both ellipsis markers inside the gallery preview" {
    const allocator = std.testing.allocator;
    const sidebar = 16;
    for ([_]usize{ 96, 90, 80, 50, 36 }) |cols| {
        var surface = try ui.Surface.init(allocator, .{ .cols = cols, .rows = 30 });
        defer surface.deinit();
        const doc = surface.document();
        const root = try doc.createElement(.div);
        try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
        doc.setRoot(root);
        const content = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .cells = @floatCast(sidebar) },
            .width = .{ .cells = @floatFromInt(cols - sidebar) },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        try build(null, doc, content, .{ .width = cols - sidebar, .height = 30 });
        try surface.paintFrame();
        const grid = surface.grid();
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u32, grid.cluster, &.{0x2026}));
    }
}
