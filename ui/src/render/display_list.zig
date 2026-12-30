//! Backend-neutral 2D Display List IR and recorder sink for GUI/GPU rendering
//! and headless testing.
//!
//! `paint_tree.zig` walks `BoxTree` and drives `DisplayListRecorder` (GUI) or
//! `CellPainter` (TUI) through the same comptime painter interface. GPU
//! backends (Metal on macOS, Vulkan on Linux, Direct3D on Windows) consume the
//! flat command buffer recorded here in strict submission order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("../layout/box.zig");
const dom = @import("../dom/dom.zig");
const image_loader = @import("../image/loader.zig");
const spinner_mod = @import("../spinner.zig");
const style_mod = @import("../style/style.zig");
const text_engine = @import("../text/engine.zig");

const Color = style_mod.Color;
const CornerRadii = style_mod.CornerRadii;
const Edges = style_mod.Edges;
const LayoutBox = box.LayoutBox;
const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;

pub const Command = union(enum) {
    push_clip: struct {
        rect: Rect,
        corner_radii: CornerRadii = .{},
    },
    pop_clip,
    push_opacity: f32,
    pop_opacity,
    fill_rect: struct {
        rect: Rect,
        color: Color,
        corner_radii: CornerRadii = .{},
        diagonal: bool = false,
    },
    stroke_border: struct {
        rect: Rect,
        widths: Edges,
        color: Color,
        style: style_mod.BorderStyle,
        corner_radii: CornerRadii = .{},
    },
    draw_rule: struct {
        rect: Rect,
        color: Color,
    },
    draw_text: struct {
        x: Unit,
        y: Unit,
        width: Unit,
        height: Unit,
        baseline: Unit,
        text: []const u8,
        shaped_run: u32 = text_engine.no_shaped_run,
        font: text_engine.FontDesc = .{},
        color: Color,
        background: ?Color = null,
        bold: bool = false,
        italic: bool = false,
        underline: bool = false,
        underline_style: style_mod.UnderlineStyle = .single,
        underline_color: ?Color = null,
        strikethrough: bool = false,
        dim: bool = false,
    },
    draw_image: struct {
        dest: Rect,
        image_id: u32 = 0,
        entry: ?*const image_loader.Entry = null,
        corner_radii: CornerRadii = .{},
        opacity: f32 = 1.0,
    },
    draw_spinner: struct {
        rect: Rect,
        frame: u8,
        variant: spinner_mod.SpinnerVariant,
        color: Color,
    },
    draw_caret: struct {
        rect: Rect,
        color: Color,
        shape: style_mod.CursorShape,
    },
};

pub const CommandKind = std.meta.Tag(Command);

/// Flat, reusable command buffer recorded during a GUI paint pass.
pub const DisplayList = struct {
    allocator: Allocator,
    commands: std.ArrayList(Command) = .empty,
    viewport: Rect = .{},
    /// Default text color used when an element does not declare one.
    default_foreground: Color = .{ .r = 226, .g = 226, .b = 238 },

    pub fn init(allocator: Allocator) DisplayList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DisplayList) void {
        self.commands.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *DisplayList) void {
        self.commands.clearRetainingCapacity();
    }

    pub fn append(self: *DisplayList, cmd: Command) !void {
        try self.commands.append(self.allocator, cmd);
    }

    pub fn items(self: *const DisplayList) []const Command {
        return self.commands.items;
    }

    pub fn countKind(self: *const DisplayList, kind: CommandKind) usize {
        var count: usize = 0;
        for (self.commands.items) |cmd| {
            if (std.meta.activeTag(cmd) == kind) count += 1;
        }
        return count;
    }
};

/// Inherited paint state threaded down the box tree for GUI display-list recording.
pub const GuiPaintStyle = struct {
    fg: ?Color = null,
    bg: ?Color = null,
    underline_color: ?Color = null,
    font: text_engine.FontDesc = .{},
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    underline_style: style_mod.UnderlineStyle = .single,
    strikethrough: bool = false,
    dim: bool = false,
    reverse: bool = false,

    pub fn resolvedFg(self: GuiPaintStyle, default_fg: Color) Color {
        if (self.reverse) return self.bg orelse Color{ .r = 0, .g = 0, .b = 0 };
        return self.fg orelse default_fg;
    }

    pub fn resolvedBg(self: GuiPaintStyle, default_fg: Color) ?Color {
        if (self.reverse) return self.fg orelse default_fg;
        return self.bg;
    }
};

/// `paint_tree` sink that records `DisplayList` commands for GUI backends.
pub const DisplayListRecorder = struct {
    pub const StyleState = GuiPaintStyle;

    list: *DisplayList,
    tree: *const box.BoxTree,

    pub fn init(list: *DisplayList, tree: *const box.BoxTree) DisplayListRecorder {
        return .{ .list = list, .tree = tree };
    }

    pub fn beginTree(self: *DisplayListRecorder, doc: *const dom.Document) void {
        self.list.clear();
        self.list.viewport = if (doc.viewport.mode == .gui)
            .{ .w = doc.viewport.width, .h = doc.viewport.height }
        else
            .{ .w = Unit.fromUsize(doc.cols), .h = Unit.fromUsize(doc.rows) };
    }

    pub fn initialStyle(_: *const DisplayListRecorder) StyleState {
        return .{};
    }

    pub fn mergeTextDelta(_: *const DisplayListRecorder, base: StyleState, delta: style_mod.PaintStyle) StyleState {
        var result = base;
        if (delta.color) |c| result.fg = c;
        if (delta.background) |c| result.bg = c;
        if (delta.underline_color) |c| result.underline_color = c;
        if (delta.bold) |on| result.bold = on;
        if (delta.italic) |on| result.italic = on;
        if (delta.underline) |on| {
            result.underline = on;
            if (on) result.underline_style = delta.underline_style else result.underline_color = null;
        }
        if (delta.strikethrough) |on| result.strikethrough = on;
        if (delta.dim) |on| result.dim = on;
        if (delta.reverse) |on| result.reverse = on;
        return result;
    }

    pub fn mergeBoxStyle(_: *const DisplayListRecorder, base: StyleState, computed: *const style_mod.ComputedStyle) StyleState {
        var result = base;
        result.font = text_engine.FontDesc.fromComputed(computed);
        if (computed.color) |c| result.fg = c;
        if (computed.background) |c| result.bg = c;
        if (!computed.paint_flags.isEmpty()) {
            if (computed.bold()) |on| result.bold = on;
            if (computed.italic()) |on| result.italic = on;
            if (computed.underline()) |on| {
                result.underline = on;
                if (on) {
                    result.underline_style = computed.underlineStyle() orelse .single;
                } else {
                    result.underline_color = null;
                }
            } else if (computed.underlineStyle()) |us| {
                if (result.underline) result.underline_style = us;
            }
            if (computed.strikethrough()) |on| result.strikethrough = on;
            if (computed.isDim()) |on| result.dim = on;
            if (computed.reverse()) |on| result.reverse = on;
        }
        return result;
    }

    pub fn mergeHover(_: *const DisplayListRecorder, base: StyleState, hover: style_mod.HoverStyle) StyleState {
        var result = base;
        if (hover.color) |c| result.fg = c;
        if (hover.background) |c| result.bg = c;
        if (hover.bold) |on| result.bold = on;
        if (hover.italic) |on| result.italic = on;
        if (hover.underline) |on| {
            result.underline = on;
            if (on) result.underline_style = hover.underline_style else result.underline_color = null;
        }
        if (hover.strikethrough) |on| result.strikethrough = on;
        if (hover.dim) |on| result.dim = on;
        if (hover.reverse) |on| result.reverse = on;
        return result;
    }

    pub fn applyTextEffects(_: *const DisplayListRecorder, base: StyleState, _: bool, _: bool) StyleState {
        return base;
    }

    pub fn pushClip(self: *DisplayListRecorder, rect: Rect, radii: CornerRadii) !void {
        try self.list.append(.{ .push_clip = .{ .rect = rect, .corner_radii = radii } });
    }

    pub fn popClip(self: *DisplayListRecorder) !void {
        try self.list.append(.pop_clip);
    }

    pub fn pushOpacity(self: *DisplayListRecorder, opacity: f32) !void {
        try self.list.append(.{ .push_opacity = opacity });
    }

    pub fn popOpacity(self: *DisplayListRecorder) !void {
        try self.list.append(.pop_opacity);
    }

    pub fn paintBoxChrome(
        self: *DisplayListRecorder,
        current: *const LayoutBox,
        elem: *const box.ElementLayoutBox,
        own: StyleState,
        hover: ?style_mod.HoverStyle,
        clip: Rect,
        paints_background: bool,
        has_border: bool,
    ) !void {
        const computed = &elem.style;
        const radii = resolvedRadii(computed);
        const border = if (has_border) style_mod.borderWidthsPtr(computed) else Edges{};
        const border_color = if (has_border)
            (if (hover) |h| h.border_color orelse computed.border_color else computed.border_color) orelse own.resolvedFg(self.list.default_foreground)
        else
            own.resolvedFg(self.list.default_foreground);
        const diagonal = computed.backgroundPattern() == .diagonal;

        if (elem.inline_fragments.len > 0) {
            for (elem.inline_fragments) |fragment| {
                const frag_rect = Rect{ .x = fragment.x, .y = fragment.y, .w = fragment.w, .h = fragment.h };
                if (paints_background) {
                    if (own.resolvedBg(self.list.default_foreground)) |bg| {
                        const clipped = Rect.intersect(frag_rect, clip);
                        if (!clipped.isEmpty()) {
                            try self.list.append(.{ .fill_rect = .{
                                .rect = clipped,
                                .color = bg,
                                .corner_radii = radii,
                                .diagonal = diagonal,
                            } });
                        }
                    }
                }
                if (has_border) {
                    try self.list.append(.{ .stroke_border = .{
                        .rect = frag_rect,
                        .widths = border,
                        .color = border_color,
                        .style = computed.border_style,
                        .corner_radii = radii,
                    } });
                }
            }
            return;
        }

        const rect = current.rect;
        if (paints_background) {
            if (own.resolvedBg(self.list.default_foreground)) |bg| {
                const clipped = Rect.intersect(rect, clip);
                if (!clipped.isEmpty()) {
                    try self.list.append(.{ .fill_rect = .{
                        .rect = clipped,
                        .color = bg,
                        .corner_radii = radii,
                        .diagonal = diagonal,
                    } });
                }
            }
        }
        if (has_border) {
            try self.list.append(.{ .stroke_border = .{
                .rect = rect,
                .widths = border,
                .color = border_color,
                .style = computed.border_style,
                .corner_radii = radii,
            } });
        }
    }

    pub fn paintDecoration(
        self: *DisplayListRecorder,
        decoration: dom.Decoration,
        rect: Rect,
        clip: Rect,
    ) !void {
        const clipped = Rect.intersect(rect, clip);
        if (clipped.isEmpty()) return;
        switch (decoration) {
            .highlight_background => |color| try self.list.append(.{ .fill_rect = .{ .rect = clipped, .color = color } }),
            .dim => try self.list.append(.{ .fill_rect = .{ .rect = clipped, .color = Color.rgba(0, 0, 0, 128) } }),
            .tint => |t| try self.list.append(.{ .fill_rect = .{ .rect = clipped, .color = Color.rgba(t.color.r, t.color.g, t.color.b, @intFromFloat(std.math.clamp(t.alpha, 0.0, 1.0) * 255.0)) } }),
            .focus => |color| try self.list.append(.{ .stroke_border = .{ .rect = rect, .widths = Edges.all(1), .color = color, .style = .single } }),
            .focus_ring => |r| try self.list.append(.{ .stroke_border = .{ .rect = rect, .widths = Edges.all(1), .color = r.color, .style = .single } }),
            .rounded_focus_ring => |color| try self.list.append(.{ .stroke_border = .{ .rect = rect, .widths = Edges.all(1), .color = color, .style = .rounded, .corner_radii = CornerRadii.all(4) } }),
            .rounded_frame => |f| try self.list.append(.{ .stroke_border = .{ .rect = rect, .widths = Edges.all(1), .color = f.color, .style = .rounded, .corner_radii = CornerRadii.all(4) } }),
            .outline => |o| try self.list.append(.{ .stroke_border = .{ .rect = rect, .widths = Edges.all(1), .color = o.color, .style = .single } }),
            .rule => |r| try self.list.append(.{ .draw_rule = .{ .rect = clipped, .color = r.color } }),
            .hairline => |h| try self.list.append(.{ .draw_rule = .{ .rect = clipped, .color = h.color } }),
            .indent_guide => |g| try self.list.append(.{ .draw_rule = .{ .rect = .{ .x = clipped.x, .y = clipped.y, .w = Unit.one, .h = clipped.h }, .color = g.color } }),
            .underline, .progress_underline => |color| try self.list.append(.{ .draw_rule = .{ .rect = .{ .x = clipped.x, .y = clipped.bottom().sub(Unit.one), .w = clipped.w, .h = Unit.one }, .color = color } }),
            .text_effects, .stroke, .graph_connector => {},
        }
    }

    pub fn paintHr(self: *DisplayListRecorder, elem: *const box.ElementLayoutBox, own: StyleState, clip: Rect) !void {
        const clipped = Rect.intersect(elem.content_rect, clip);
        if (clipped.isEmpty()) return;
        const color = elem.style.border_color orelse own.resolvedFg(self.list.default_foreground);
        try self.list.append(.{ .draw_rule = .{ .rect = clipped, .color = color } });
    }

    pub fn paintTextFragment(
        self: *DisplayListRecorder,
        doc: *const dom.Document,
        current: *const LayoutBox,
        fragment: box.TextFragment,
        shape: text_engine.FragmentShape,
        own: StyleState,
        keep_background: bool,
        clip: Rect,
        allow_selection: bool,
    ) !void {
        if (fragment.text.len == 0) return;
        const text_rect = Rect{ .x = fragment.x, .y = fragment.y, .w = fragment.width, .h = shape.height };
        if (Rect.intersect(text_rect, clip).isEmpty()) return;

        // Paint selection/flash background highlight behind text when present.
        if (allow_selection and doc.selected_text_rows != 0) {
            try self.emitSelectionOverlays(current, fragment, shape, clip);
        }

        try self.list.append(.{ .draw_text = .{
            .x = fragment.x,
            .y = fragment.y,
            .width = fragment.width,
            .height = shape.height,
            .baseline = shape.baseline,
            .text = fragment.text,
            .shaped_run = shape.shaped_run,
            .font = own.font,
            .color = own.resolvedFg(self.list.default_foreground),
            .background = if (keep_background) null else own.resolvedBg(self.list.default_foreground),
            .bold = own.bold,
            .italic = own.italic,
            .underline = own.underline,
            .underline_style = own.underline_style,
            .underline_color = own.underline_color,
            .strikethrough = own.strikethrough,
            .dim = own.dim,
        } });
    }

    fn emitSelectionOverlays(
        self: *DisplayListRecorder,
        current: *const LayoutBox,
        fragment: box.TextFragment,
        shape: text_engine.FragmentShape,
        clip: Rect,
    ) !void {
        var owner = current.owner;
        const selectable = if (owner) |node| node.computedUserSelect() != .none else false;
        while (owner) |node| : (owner = node.parent) {
            const rare = node.rareData() orelse continue;
            if (node.isSelectableTextRow() and !selectable) return;
            if ((selectable and rare.text_selection != null) or rare.text_flash != null) {
                const rect = layoutRectForOwner(current, node);
                const inline_flow = if (rare.selectable_text_row) |info| info.inline_flow else false;
                const origin = if (inline_flow) fragment.x.sub(fragment.text_column) else rect.x;
                if (selectable) if (rare.text_selection) |sel| {
                    try self.emitOverlayRect(rect, origin, fragment.y, shape.height, clip, sel);
                };
                if (rare.text_flash) |flash| {
                    try self.emitOverlayRect(rect, origin, fragment.y, shape.height, clip, flash);
                }
                return;
            }
            if (node.isSelectableTextRow()) return;
        }
    }

    fn emitOverlayRect(
        self: *DisplayListRecorder,
        rect: Rect,
        origin: Unit,
        y: Unit,
        h: Unit,
        clip: Rect,
        overlay: @import("../dom/selection.zig").Paint,
    ) !void {
        const left = rect.x.max(origin.add(Unit.fromUsize(overlay.range.start)));
        const right = rect.right().min(origin.add(Unit.fromUsize(overlay.range.end)));
        if (right.raw <= left.raw) return;
        const sel_rect = Rect.intersect(clip, .{ .x = left, .y = y, .w = right.sub(left), .h = h });
        if (sel_rect.isEmpty()) return;
        try self.list.append(.{ .fill_rect = .{ .rect = sel_rect, .color = overlay.background } });
    }

    pub fn paintEllipsis(self: *DisplayListRecorder, _: *const dom.Document, line: box.LineEllipsis, inherited: StyleState, clip: Rect) !void {
        const rect = Rect{ .x = line.x, .y = line.text_y, .w = Unit.one, .h = line.height };
        if (Rect.intersect(rect, clip).isEmpty()) return;
        try self.list.append(.{ .draw_text = .{
            .x = line.x,
            .y = line.text_y,
            .width = Unit.one,
            .height = line.height,
            .baseline = line.height,
            .text = "…",
            .font = inherited.font,
            .color = inherited.resolvedFg(self.list.default_foreground),
            .bold = inherited.bold,
            .italic = inherited.italic,
        } });
    }

    pub fn paintSpinner(self: *DisplayListRecorder, _: *const dom.Document, owner: *const dom.Node, content_rect: Rect, own: StyleState, clip: Rect) !void {
        const clipped = Rect.intersect(content_rect, clip);
        if (clipped.isEmpty()) return;
        const state = owner.spinnerStateConst() orelse return;
        try self.list.append(.{ .draw_spinner = .{
            .rect = content_rect,
            .frame = @intCast(state.frame),
            .variant = state.variant,
            .color = own.resolvedFg(self.list.default_foreground),
        } });
    }

    pub fn paintImage(
        self: *DisplayListRecorder,
        _: *const dom.Document,
        _: *const LayoutBox,
        elem: *const box.ElementLayoutBox,
        box_img: box.BoxImage,
        _: StyleState,
        clip: Rect,
    ) !void {
        if (Rect.intersect(elem.content_rect, clip).isEmpty()) return;
        try self.list.append(.{ .draw_image = .{
            .dest = elem.content_rect,
            .image_id = box_img.image.image_id,
            .entry = box_img.entry,
            .corner_radii = resolvedRadii(&elem.style),
            .opacity = elem.style.opacity,
        } });
    }

    pub fn emitFocusedCaret(self: *DisplayListRecorder, doc: *const dom.Document) !void {
        if (doc.textInputState()) |state| {
            if (!state.caret_rect.isEmpty()) {
                const shape = if (doc.text_cursor) |tc| tc.shape else style_mod.CursorShape.bar;
                try self.list.append(.{ .draw_caret = .{
                    .rect = state.caret_rect,
                    .color = self.list.default_foreground,
                    .shape = shape,
                } });
                return;
            }
        }
        const cursor = doc.text_cursor orelse return;
        if (doc.focusedElement() != cursor.owner) return;
        const current = self.tree.find(cursor.owner) orelse return;
        const content = current.contentRect();
        const cell_w = doc.viewport.cell_width;
        const cell_h = doc.viewport.cell_height;
        const x = content.x.add(cell_w.mulUsize(cursor.column));
        const y = content.y.add(cell_h.mulUsize(cursor.row));
        const caret_w = switch (cursor.shape) {
            .bar => if (doc.viewport.mode == .gui) Unit.fromFloat(2.0) else Unit.one,
            .block, .underline => cell_w,
        };
        const caret_h = switch (cursor.shape) {
            .underline => if (doc.viewport.mode == .gui) Unit.fromFloat(2.0) else Unit.one,
            .bar, .block => cell_h,
        };
        const caret_y = if (cursor.shape == .underline) y.add(cell_h).sub(caret_h) else y;
        try self.list.append(.{ .draw_caret = .{
            .rect = .{ .x = x, .y = caret_y, .w = caret_w, .h = caret_h },
            .color = self.list.default_foreground,
            .shape = cursor.shape,
        } });
    }
};

fn resolvedRadii(computed: *const style_mod.ComputedStyle) CornerRadii {
    if (!computed.border_radius.isZero()) return computed.border_radius;
    if (computed.border_style == .rounded) return CornerRadii.all(4.0);
    return .{};
}

fn layoutRectForOwner(current: *const LayoutBox, node: *const dom.Node) Rect {
    var ancestor = current.parent;
    while (ancestor) |layout_box| : (ancestor = layout_box.parent) {
        if (layout_box.owner == node) return layout_box.rect;
    }
    return node.boundingRect();
}
