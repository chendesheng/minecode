// Terminal equivalents of inside outlines, translucent fills and rules.
// The element's box supplies geometry and stacking. A protocol rule can straddle
// adjacent cells, while a text terminal needs a reserved column or row.
const std = @import("std");
const style = @import("../style/style.zig");
const cell = @import("cell.zig");
const border = @import("cell_border.zig");
const Grid = cell.CellGrid;
const Color = style.Color;
const Segment = border.Segment;

pub const Decoration = union(enum) {
    outline: struct { color: Color, background: Color, centered: bool = false, glyph_only: bool = false },
    rule: struct {
        edge: enum { top, right, bottom, left },
        color: Color,
        background: Color,
        highlighted: bool = false,
        shared: bool = false,
        preserve_text: bool = false,
    },
    tint: struct { color: Color, alpha: f32, background: Color, foreground: Color },
    focus: Color,
    focus_ring: struct { color: Color, fallback_background: ?Color = null },
    highlight_background: Color,
    text_effects: struct { blink: bool, overline: bool },
    stroke: struct { mask: u12, color: Color, width: u8 = 16 },
    hairline: struct { edge: enum { top, right, bottom, left }, color: Color, width: u8 = 16 },
    indent_guide: struct { color: Color },
    graph_connector: struct { glyph: u21, color: Color },
    rounded_frame: struct { color: Color, background: Color },
    rounded_focus_ring: Color,
    progress_underline: Color,
    underline: Color,
    dim,

    pub fn paint(self: Decoration, grid: *Grid, rect: style.Rect, clip: style.Rect, native: bool, caps: border.Capabilities) void {
        const bounds = style.Rect.intersect(rect, clip);
        const left = bounds.x.snap();
        const right = bounds.right().snap();
        const top = bounds.y.snap();
        const bottom = bounds.bottom().snap();
        if (left >= right or top >= bottom) return;
        switch (self) {
            .text_effects => {}, // Inherited by text runs in childPaint.
            .highlight_background => |color| {
                for (top..bottom) |y| {
                    for (left..right) |x| highlight(grid, x, y, cell.packColor(color));
                }
            },
            .focus => |color| {
                const stroke = border.Stroke{ .color = .{ .rgb = color }, .width = 16 };
                grid.addBorderHorizontalSpan(top, left, right, Segment.top, stroke);
                grid.addBorderHorizontalSpan(bottom - 1, left, right, Segment.bottom, stroke);
                grid.addBorderVerticalSpan(left, top, bottom, Segment.left, stroke);
                grid.addBorderVerticalSpan(right - 1, top, bottom, Segment.right, stroke);
            },
            .focus_ring => |ring| {
                if (native and caps.has(.rect)) {
                    const stroke = border.Stroke{ .color = .{ .rgb = ring.color }, .width = 16 };
                    grid.addBorderHorizontalSpan(top, left, right, Segment.top, stroke);
                    grid.addBorderHorizontalSpan(bottom - 1, left, right, Segment.bottom, stroke);
                    grid.addBorderVerticalSpan(left, top, bottom, Segment.left, stroke);
                    grid.addBorderVerticalSpan(right - 1, top, bottom, Segment.right, stroke);
                } else if (ring.fallback_background) |bg| {
                    const packed_bg = cell.packColor(bg);
                    for (top..bottom) |y| {
                        for (left..right) |x| grid.bg[grid.index(x, y)] = packed_bg;
                    }
                }
            },
            .stroke => |s| {
                for (top..bottom) |y| {
                    grid.addBorderHorizontalSpan(y, left, right, s.mask, .{ .width = s.width, .color = .{ .rgb = s.color } });
                }
            },
            .hairline => |h| {
                if (!native) return;
                const mask: u12 = switch (h.edge) {
                    .top => Segment.top,
                    .right => Segment.right,
                    .bottom => Segment.bottom,
                    .left => Segment.left,
                };
                for (top..bottom) |y| {
                    grid.addBorderHorizontalSpan(y, left, right, mask, .{ .width = h.width, .color = .{ .rgb = h.color } });
                }
            },
            .indent_guide => |g| {
                if (native and caps.has(.center)) {
                    for (top..bottom) |y| {
                        grid.addBorderHorizontalSpan(y, left, right, Segment.vertical, .{ .width = 16, .color = .{ .rgb = g.color } });
                    }
                } else {
                    const fg = cell.packColor(g.color);
                    for (top..bottom) |y| {
                        for (left..right) |x| {
                            const bg = grid.bg[grid.index(x, y)];
                            grid.putCodepoint(x, y, '│', 1, .{ .fg = fg, .bg = bg });
                        }
                    }
                }
            },
            .graph_connector => |c| {
                const mask = connectorCenterMask(c.glyph);
                if (native and caps.has(.pen) and caps.has(.center) and mask != 0) {
                    const w: u8 = if (c.glyph == '┃') 32 else 16;
                    for (top..bottom) |y| {
                        grid.addBorderHorizontalSpan(y, left, right, mask, .{ .width = w, .color = .{ .rgb = c.color } });
                    }
                } else {
                    const fg = cell.packColor(c.color);
                    for (top..bottom) |y| {
                        for (left..right) |x| {
                            const bg = grid.bg[grid.index(x, y)];
                            grid.putCodepoint(x, y, c.glyph, 1, .{ .fg = fg, .bg = bg });
                        }
                    }
                }
            },
            .rounded_frame => |o| {
                if (native and caps.has(.round)) {
                    const stroke: border.Stroke = .{ .color = .{ .rgb = o.color }, .width = 16, .placement = .inside };
                    if (top == rect.y.snap()) grid.addBorderHorizontalSpan(top, left, right, Segment.top, stroke);
                    if (bottom == rect.bottom().snap()) grid.addBorderHorizontalSpan(bottom - 1, left, right, Segment.bottom, stroke);
                    if (left == rect.x.snap()) grid.addBorderVerticalSpan(left, top, bottom, Segment.left, stroke);
                    if (right == rect.right().snap()) grid.addBorderVerticalSpan(right - 1, top, bottom, Segment.right, stroke);
                    if (std.meta.eql(bounds, rect)) {
                        const joint = border.Joint;
                        for ([_]usize{ left, right - 1, left, right - 1 }, [_]usize{ top, top, bottom - 1, bottom - 1 }, [_]u8{ joint.top_left, joint.top_right, joint.bottom_left, joint.bottom_right }, 0..) |x, y, j, i| {
                            const bg = if (i % 2 == 0) (if (left > 0) grid.bg[grid.index(left - 1, y)] else 0) else if (right < grid.cols) grid.bg[grid.index(right, y)] else 0;
                            grid.roundBorder(x, y, j, .{ .radius = if (caps.has(.radius)) 128 else null, .outside = if (!caps.has(.outside)) null else if (bg == 0) .terminal_background else .{ .rgb = cell.unpackColor(bg) } });
                        }
                    }
                } else if (std.meta.eql(bounds, rect)) {
                    grid.paintRoundedFrame(rect, .{ .fg = cell.packColor(o.color), .bg = cell.packColor(o.background) });
                }
            },
            .rounded_focus_ring => |color| {
                if (native and caps.has(.round) and std.meta.eql(bounds, rect)) {
                    if (cell.RoundedCellFrame.capture(grid, rect)) |frame| {
                        frame.paint(grid, caps, .{ .rgb = color });
                    }
                }
            },
            .progress_underline => |color| {
                if (native) {
                    grid.addBorderHorizontalSpan(bottom - 1, left, right, Segment.bottom, .{
                        .width = 48,
                        .color = .{ .rgb = color },
                        .placement = .centered,
                        .layer = .below_text,
                    });
                } else {
                    const packed_fg = cell.packColor(color);
                    for (top..bottom) |y| {
                        for (left..right) |x| {
                            const at = grid.index(x, y);
                            grid.attrs[at] |= cell.Attr.underline;
                            grid.fg[at] = packed_fg;
                            grid.underline_fg[at] = 0;
                        }
                    }
                }
            },
            .outline => |o| {
                if (!native or o.glyph_only) {
                    if (std.meta.eql(bounds, rect)) grid.paintRoundedFrame(rect, .{ .fg = cell.packColor(o.color), .bg = cell.packColor(o.background) });
                    return;
                }
                const rounded = caps.has(.round);
                const stroke: border.Stroke = .{
                    .color = .{ .rgb = o.color },
                    .width = if (rounded) 16 else 32,
                    .placement = if (!rounded and o.centered) .centered else .inside,
                };
                if (top == rect.y.snap()) grid.addBorderHorizontalSpan(top, left, right, Segment.top, stroke);
                if (bottom == rect.bottom().snap()) grid.addBorderHorizontalSpan(bottom - 1, left, right, Segment.bottom, stroke);
                if (left == rect.x.snap()) grid.addBorderVerticalSpan(left, top, bottom, Segment.left, stroke);
                if (right == rect.right().snap()) grid.addBorderVerticalSpan(right - 1, top, bottom, Segment.right, stroke);
                if (rounded and std.meta.eql(bounds, rect)) {
                    const joint = border.Joint;
                    for ([_]usize{ left, right - 1, left, right - 1 }, [_]usize{ top, top, bottom - 1, bottom - 1 }, [_]u8{ joint.top_left, joint.top_right, joint.bottom_left, joint.bottom_right }, 0..) |x, y, j, i| {
                        const bg = if (i % 2 == 0) (if (left > 0) grid.bg[grid.index(left - 1, y)] else 0) else if (right < grid.cols) grid.bg[grid.index(right, y)] else 0;
                        grid.roundBorder(x, y, j, .{ .radius = if (caps.has(.radius)) 128 else null, .outside = if (!caps.has(.outside)) null else if (bg == 0) .terminal_background else .{ .rgb = cell.unpackColor(bg) } });
                    }
                }
            },
            .rule => |r| {
                const horizontal = r.edge == .top or r.edge == .bottom;
                const stroke: border.Stroke = .{
                    .width = if (r.highlighted) 64 else 16,
                    .color = .{ .rgb = r.color },
                    .layer = if (r.highlighted) .above_text else .below_text,
                    .priority = if (r.highlighted) 3 else 0,
                    .placement = if (r.shared) .centered else .inside,
                };
                const edge: u12 = switch (r.edge) {
                    .left => Segment.left,
                    .right => Segment.right,
                    .top => Segment.top,
                    .bottom => Segment.bottom,
                };
                const color = cell.packColor(r.color);
                const background = cell.packColor(r.background);
                for ((if (horizontal) left else top)..(if (horizontal) right else bottom)) |i| {
                    const x = if (horizontal) i else if (r.edge == .right) right - 1 else left;
                    const y = if (!horizontal) i else if (r.edge == .bottom) bottom - 1 else top;
                    if (native) {
                        grid.addBorder(x, y, edge, stroke);
                        if (r.shared) {
                            if (horizontal and y > clip.y.snap()) grid.addBorder(x, y - 1, Segment.bottom, stroke);
                            if (!horizontal and x > clip.x.snap()) grid.addBorder(x - 1, y, Segment.right, stroke);
                        }
                    } else if (!r.preserve_text) {
                        grid.putCodepoint(x, y, if (horizontal) '─' else '│', 1, .{ .bg = if (r.highlighted) color else background, .fg = if (r.highlighted) background else color });
                    } else if (r.highlighted) grid.fg[grid.index(x, y)] = background;
                    if (r.highlighted) highlight(grid, x -| @as(usize, @intFromBool(native and r.shared and !horizontal)), y -| @as(usize, @intFromBool(native and r.shared and horizontal)), color);
                }
                if (!native and r.shared) {
                    if (horizontal) {
                        if (left > clip.x.snap()) join(grid, left - 1, top, .right);
                        if (right < clip.right().snap()) join(grid, right, top, .left);
                    } else {
                        if (top > clip.y.snap()) join(grid, left, top - 1, .down);
                        if (bottom < clip.bottom().snap()) join(grid, left, bottom, .up);
                    }
                }
            },
            .tint => |t| grid.tintRect(bounds, t.color, t.alpha, .{ .bg = cell.packColor(t.background), .fg = cell.packColor(t.foreground) }),
            .underline, .dim => for (top..bottom) |y| {
                for (left..right) |x| {
                    const at = grid.index(x, y);
                    if (self == .underline) {
                        grid.attrs[at] |= cell.Attr.underline;
                        grid.fg[at] = cell.packColor(self.underline);
                        grid.underline_fg[at] = 0;
                    } else {
                        if (grid.fg[at] != 0) grid.fg[at] = darken(grid.fg[at]) else grid.attrs[at] |= cell.Attr.dim;
                        if (grid.bg[at] != 0) grid.bg[at] = darken(grid.bg[at]);
                    }
                }
            },
        }
    }
};
fn connectorCenterMask(cp: u21) u12 {
    return switch (cp) {
        '\u{2502}', '\u{2503}' => Segment.vertical,
        '\u{2500}' => Segment.horizontal,
        '\u{253C}' => Segment.vertical | Segment.horizontal,
        '\u{2524}' => Segment.vertical | Segment.h_left,
        '\u{251C}' => Segment.vertical | Segment.h_right,
        '\u{256F}' => Segment.v_top | Segment.h_left,
        '\u{2570}' => Segment.v_top | Segment.h_right,
        '\u{256E}' => Segment.v_bottom | Segment.h_left,
        '\u{256D}' => Segment.v_bottom | Segment.h_right,
        '\u{2575}' => Segment.v_top,
        '\u{2577}' => Segment.v_bottom,
        '\u{2574}' => Segment.h_left,
        '\u{2576}' => Segment.h_right,
        else => 0,
    };
}

fn darken(value: u32) u32 {
    const c = cell.unpackColor(value);
    return cell.packColor(.{ .r = c.r / 2, .g = c.g / 2, .b = c.b / 2 });
}
fn join(cells: *Grid, x: usize, y: usize, stem: enum { up, right, down, left }) void {
    if (x >= cells.cols or y >= cells.rows) return;
    const at = cells.index(x, y);
    const junction: u32 = switch (cells.cluster[at]) {
        '─' => switch (stem) {
            .up => '┴',
            .down => '┬',
            else => return,
        },
        '│' => switch (stem) {
            .left => '┤',
            .right => '├',
            else => return,
        },
        '┬' => if (stem == .up) '┼' else return,
        '┴' => if (stem == .down) '┼' else return,
        '├' => if (stem == .left) '┼' else return,
        '┤' => if (stem == .right) '┼' else return,
        else => return,
    };
    cells.cluster[at] = junction;
}

fn highlight(cells: *Grid, x: usize, y: usize, color: u32) void {
    const at = cells.index(x, y);
    cells.bg[at] = color;
    // ANSI output writes a wide glyph with one style for both cells.
    if (x + 1 < cells.cols and cells.widthAt(x, y) == 2) {
        cells.bg[at + 1] = color;
    } else if (x > 0 and cells.widthAt(x - 1, y) == 2) {
        cells.bg[at - 1] = color;
    }
}
