const std = @import("std");
const ui = @import("ui");
const Color = ui.style.Color;
const Dimension = ui.style.Dimension;
const Pointer = ui.style.Pointer;
const Display = ui.style.Display;
const TextAlign = ui.style.TextAlign;
const Visibility = ui.style.Visibility;
const WhiteSpace = ui.style.WhiteSpace;
const Margin = ui.style.Margin;
const Gap = ui.style.Gap;
const Style = ui.style.Style;
const ComputedStyle = ui.style.ComputedStyle;
const Rect = ui.style.Rect;

test "Rect intersects and clamps" {
    const r = Rect.intersect(
        ui.Rect.fromFloats(0, 0, 10, 5),
        ui.Rect.fromFloats(5, 3, 10, 5),
    );
    try std.testing.expectEqual(@as(f64, 5), r.floatX());
    try std.testing.expectEqual(@as(f64, 3), r.floatY());
    try std.testing.expectEqual(@as(f64, 5), r.floatW());
    try std.testing.expectEqual(@as(f64, 2), r.floatH());
}

test "Margin and Gap helpers" {
    const margin = Margin.all(2);
    try std.testing.expectEqual(@as(f64, 4), margin.horizontal());
    try std.testing.expectEqual(@as(f64, 4), margin.vertical());
    try std.testing.expect(!margin.hasAuto());

    const auto_margin = Margin{ .auto = .{ .left = true, .right = true } };
    try std.testing.expect(auto_margin.hasAuto());
    try std.testing.expectEqual(@as(f64, 0), auto_margin.edge(.left).resolve());

    const gap = Gap.all(1);
    try std.testing.expectEqual(@as(f64, 1), gap.row.toFloat());
    try std.testing.expectEqual(@as(f64, 1), gap.column.toFloat());
}

test "Style.merge: later class wins and unset fields keep the base" {
    const base = Style{
        .color = .{ .r = 1, .g = 2, .b = 3 },
        .margin = .{ .left = .{ .cells = 2 } },
        .bold = true,
    };
    const over = Style{
        .color = .{ .r = 4, .g = 5, .b = 6 },
        .margin = .{ .top = .{ .cells = 1 } },
    };
    const merged = Style.merge(base, over);
    try std.testing.expect(merged.color.?.eql(.{ .r = 4, .g = 5, .b = 6 }));
    try std.testing.expectEqual(@as(f64, 2), merged.margin.?.left.?.resolve());
    try std.testing.expectEqual(@as(f64, 1), merged.margin.?.top.?.resolve());
    try std.testing.expectEqual(@as(?bool, true), merged.bold);
}

test "Style.resolve: inherited and initial values" {
    const parent = (Style{
        .text_align = .center,
        .visibility = .hidden,
        .white_space = .pre,
        .text_overflow = .ellipsis,
        .pointer = .pointer,
        .width = .{ .cells = 20 },
        .color = .{ .r = 9, .g = 8, .b = 7 },
    }).resolve(ComputedStyle.initial(.block), .block);

    const child = (Style{}).resolve(parent, .inline_);
    try std.testing.expectEqual(TextAlign.center, child.text_align);
    try std.testing.expectEqual(Visibility.hidden, child.visibility);
    try std.testing.expectEqual(WhiteSpace.pre, child.white_space);
    try std.testing.expectEqual(Pointer.pointer, child.pointer);
    // Non-inherited properties use their initial value.
    try std.testing.expectEqual(ui.style.ComputedDimension.auto, child.width());
    try std.testing.expectEqual(Display.inline_, child.display);
    try std.testing.expectEqual(ui.TextOverflow.ellipsis, parent.text_overflow);
    try std.testing.expectEqual(ui.TextOverflow.clip, child.text_overflow);
    // Paint stays a declaration for the painter.
    try std.testing.expectEqual(@as(?Color, null), child.color);

    const overridden = (Style{ .text_align = .left, .pointer = .default }).resolve(parent, .block);
    try std.testing.expectEqual(TextAlign.left, overridden.text_align);
    try std.testing.expectEqual(Pointer.default, overridden.pointer);
}

test "Style.resolve: per-side box declarations" {
    const child = (Style{
        .margin = .{ .left = .{ .cells = 2 } },
        .padding = .{ .top = 1 },
        .border = .{ .bottom = 3 },
        .gap = .{ .column = 4 },
    }).resolve(ComputedStyle.initial(.block), .block);
    try std.testing.expectEqual(@as(f64, 2), child.margin.edge(.left).resolve());
    try std.testing.expectEqual(@as(f64, 0), child.margin.edge(.top).resolve());
    try std.testing.expectEqual(@as(f64, 1), child.padding.top.toFloat());
    try std.testing.expectEqual(@as(f64, 0), child.padding.left.toFloat());
    try std.testing.expectEqual(@as(f64, 3), child.border.bottom.toFloat());
    try std.testing.expectEqual(@as(f64, 4), child.gap.column.toFloat());
    try std.testing.expectEqual(@as(f64, 0), child.gap.row.toFloat());
}

test "compact layout and style payloads" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ui.Rect));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ui.style.Edges));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Dimension));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(ui.style.ComputedDimension));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(Margin));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Gap));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ui.box.TextFragment));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ui.box.InlineFragment));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(ui.box.LineEllipsis));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(ui.style.CompactPaint));
    // StoredStyle/Style/ComputedStyle/ElementLayoutBox include GUI typography,
    // border-radius, opacity, box-shadow (8B PackedShadow), and RGBA alpha
    // fields while keeping TUI hot structs (Rect, Dimension, TextFragment,
    // CompactPaint, LayoutBox) unchanged.
    try std.testing.expect(@sizeOf(ui.style.StoredStyle) <= 192);
    try std.testing.expect(@sizeOf(Style) <= 488);
    try std.testing.expect(@sizeOf(ComputedStyle) <= 216);
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(ui.LayoutBox));
    try std.testing.expect(@sizeOf(ui.box.TextLayoutBox) <= 104);
    try std.testing.expect(@sizeOf(ui.box.ElementLayoutBox) <= 336);
}

test "StoredStyle round-trips all Style fields losslessly" {
    const sample = Style{
        .position = .absolute,
        .top = .{ .cells = 1.5 },
        .right = .{ .percent = 25 },
        .bottom = .auto,
        .left = .{ .cells = -2 },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 10 },
        .min_width = .{ .cells = 4 },
        .max_width = .{ .percent = 80 },
        .margin = .{ .top = .auto, .right = .{ .cells = 1 }, .bottom = null, .left = .{ .cells = 2.5 } },
        .padding = .{ .top = 1, .right = null, .bottom = 2, .left = 3 },
        .border = .{ .top = 1, .right = 1, .bottom = 1, .left = 1 },
        .border_style = .rounded,
        .border_color = .{ .r = 10, .g = 20, .b = 30 },
        .display = .flex,
        .overflow = .clip,
        .text_overflow = .ellipsis,
        .text_align = .right,
        .visibility = .hidden,
        .white_space = .pre_wrap,
        .word_break = .keep_all,
        .overflow_wrap = .anywhere,
        .flex_direction = .column_reverse,
        .flex_wrap = .wrap_reverse,
        .justify_content = .space_evenly,
        .align_items = .baseline,
        .align_self = .center,
        .align_content = .space_around,
        .flex_grow = 2,
        .flex_shrink = 0.5,
        .flex_basis = .{ .cells = 12 },
        .order = -3,
        .gap = .{ .row = 1, .column = 2 },
        .color = .{ .r = 255, .g = 128, .b = 0 },
        .background = .{ .r = 1, .g = 2, .b = 3 },
        .background_pattern = .diagonal,
        .bold = true,
        .italic = false,
        .underline = true,
        .underline_style = .curly,
        .strikethrough = false,
        .dim = true,
        .reverse = false,
        .pointer = .pointer,
        .pointer_events = .none,
        .user_select = .text,
        .z_index = 42,
        .translate_x = -3.5,
        .translate_y = 4.25,
    };
    const stored = ui.style.StoredStyle.fromStyle(sample);
    try std.testing.expectEqualDeep(sample, stored.toStyle());
    var a = ComputedStyle.initial(.block);
    var b = ComputedStyle.initial(.block);
    sample.applyTo(&a);
    stored.applyToMasked(sample.computeMask(), &b);
    try std.testing.expectEqualDeep(a, b);
}

test "Style.applyToMasked converts authored lengths without losing cascade" {
    const unit = ui.LayoutUnit;
    const base = Style{ .width = .{ .cells = 12.5 }, .padding = .{ .left = 1.25, .top = 1 }, .margin = .{ .right = .auto }, .translate_x = -0.5 };
    const override = Style{ .flex_basis = .{ .cells = 4.25 }, .padding = .{ .top = 2.5 }, .margin = .{ .left = .{ .cells = 0.5 } }, .gap = .{ .row = 0.25 } };
    var resolved = ComputedStyle.initial(.block);
    base.applyToMasked(base.computeMask(), &resolved);
    override.applyToMasked(override.computeMask(), &resolved);
    try std.testing.expectEqual(unit.fromFloat(12.5), resolved.width().cells);
    try std.testing.expectEqual(unit.fromFloat(4.25), resolved.flexBasis().cells);
    try std.testing.expectEqual(unit.fromFloat(1.25), resolved.padding.left);
    try std.testing.expectEqual(unit.fromFloat(2.5), resolved.padding.top);
    try std.testing.expectEqual(unit.fromFloat(-0.5), resolved.translate_x);
    try std.testing.expectEqual(unit.fromFloat(0.25), resolved.gap.row);
    try std.testing.expectEqual(unit.half, resolved.margin.left);
    try std.testing.expect(resolved.margin.auto.right);

    var unmasked = ComputedStyle.initial(.block);
    base.applyTo(&unmasked);
    override.applyTo(&unmasked);
    try std.testing.expectEqualDeep(resolved, unmasked);
}

test "Rect float convenience accessors preserve fixed geometry" {
    const rect = ui.Rect.fromFloats(-0.5, 2.25, 3.5, 4.75);
    try std.testing.expectEqual(@as(f64, -0.5), rect.floatX());
    try std.testing.expectEqual(@as(f64, 2.25), rect.floatY());
    try std.testing.expectEqual(@as(f64, 3.5), rect.floatW());
    try std.testing.expectEqual(@as(f64, 4.75), rect.floatH());
    try std.testing.expectEqual(@as(f64, 3), rect.floatRight());
    try std.testing.expectEqual(@as(f64, 7), rect.floatBottom());
    const a = ui.Rect.fromFloats(0, 0, 100.0 / 3.0, 1);
    const b = ui.Rect.fromFloats(100.0 / 3.0, 0, 100.0 / 3.0, 1);
    try std.testing.expectEqual(a.right(), b.x);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ui.Rect));
}
