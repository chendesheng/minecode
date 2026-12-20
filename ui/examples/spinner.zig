//! Built-in `<spinner>` activity indicator with both glyph variants.
//!
//! Each spinner is a normal special element created with
//! `doc.createElement(.spinner)`. Setting `variant` and `animate` is all the
//! scene does; the window owns the wake timer and advances frames. The host
//! runner repaints animation wakes without rebuilding the scene, so the
//! retained spinner nodes keep their phase.
//!
//! Run with `cd ui && zig build example-spinner`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const background = common.rgb(16, 16, 22);
const panel = common.rgb(28, 30, 42);
const foreground = common.rgb(232, 232, 242);
const dim = common.rgb(140, 140, 160);
const braille_color = common.rgb(120, 210, 180);
const circle_color = common.rgb(242, 188, 102);
const label_background = common.rgb(38, 44, 64);

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const example = try spinnerExample(allocator);
    defer if (example.deinit) |deinit| deinit(example.context);
    try common.runStatic(allocator, init.io, example);
}

pub fn spinnerExample(allocator: std.mem.Allocator) !common.Example {
    _ = allocator;
    return .{ .title = "spinner", .build = build };
}

fn addSpinner(
    doc: *ui.Document,
    parent: *ui.Node,
    variant: ui.SpinnerVariant,
    animate: bool,
    style: ui.Style,
) !*ui.Node {
    const node = try doc.createElement(.spinner);
    try node.setStyle(style);
    _ = try parent.appendChild(node);
    try node.setSpinnerVariant(variant);
    try node.setAnimate(animate);
    return node;
}

fn build(
    _: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    _: common.Size,
) !void {
    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
    });

    _ = try common.addLabel(doc, root, "spinner — built-in activity indicator", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 76 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{
        .color = foreground,
        .bold = true,
    });

    _ = try common.addLabel(doc, root, "The window owns the hidden timer; the scene only sets variant and animate. q quits.", .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 76 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{
        .color = dim,
    });

    // Both variants animate in place.
    const variants = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 70 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try common.addText(doc, variants, "braille  ", .{ .color = dim });
    _ = try addSpinner(doc, variants, .braille, true, .{ .color = braille_color });
    _ = try common.addText(doc, variants, "   circle  ", .{ .color = dim });
    _ = try addSpinner(doc, variants, .circle, true, .{ .color = circle_color });
    _ = try common.addText(doc, variants, "   (both animate=true)", .{ .color = dim });

    // The same special element flows inline between text runs in a label.
    const inline_row = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 6 },
        .width = .{ .cells = 70 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .background = label_background,
        .overflow = .hidden,
    });
    _ = try common.addText(doc, inline_row, " ", .{ .color = foreground });
    _ = try addSpinner(doc, inline_row, .circle, true, .{ .color = foreground });
    _ = try common.addText(doc, inline_row, " Sync Changes  2", .{ .color = foreground });
    _ = try addSpinner(doc, inline_row, .braille, true, .{ .color = braille_color });
    _ = try common.addText(doc, inline_row, "  inline flow with text runs  ", .{ .color = dim });

    // An inactive spinner renders its first frame and schedules no wakeup.
    const idle_row = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 8 },
        .width = .{ .cells = 70 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try common.addText(doc, idle_row, "animate=false  ", .{ .color = dim });
    _ = try addSpinner(doc, idle_row, .circle, false, .{ .color = circle_color });
    _ = try common.addText(doc, idle_row, "  ", .{ .color = dim });
    _ = try addSpinner(doc, idle_row, .braille, false, .{ .color = braille_color });
    _ = try common.addText(doc, idle_row, "   (frame 0, no timer)", .{ .color = dim });

    // Explicit paints compose with the inherited text style.
    const styled_row = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 10 },
        .width = .{ .cells = 70 },
        .height = .{ .cells = 1 },
        .background = panel,
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try common.addText(doc, styled_row, " styled  ", .{ .color = dim });
    _ = try addSpinner(doc, styled_row, .braille, true, .{ .color = foreground, .background = panel, .bold = true });
    _ = try common.addText(doc, styled_row, "  ", .{ .color = dim });
    _ = try addSpinner(doc, styled_row, .circle, true, .{ .color = foreground, .background = panel, .bold = true });
    _ = try common.addText(doc, styled_row, "  color, background and attribute inheritance", .{ .color = dim });
}
