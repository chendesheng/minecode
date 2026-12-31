//! Shared box-tree paint traversal parameterized over a comptime `Sink`.
//!
//! Owns the single authoritative paint walk for both TUI (`CellPainter`) and
//! GUI (`DisplayListRecorder`): visibility & hover-chain inheritance,
//! `display: contents` paint deltas, `overflow` clipping, `opacity`,
//! `text-overflow: ellipsis` band splitting, stacking / z-index child order,
//! `<hr>`, list markers, `<spinner>`, replaced `<img>`, and text fragments.
//!
//! Because `Sink` is specialized at comptime, the TUI cell path incurs zero
//! virtual calls and zero intermediate command allocations.

const std = @import("std");
const box = @import("../layout/box.zig");
const dom = @import("../dom/dom.zig");
const style_mod = @import("../style/style.zig");
const text_engine = @import("../text/engine.zig");

const LayoutBox = box.LayoutBox;
const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;

pub fn paintTree(
    comptime Sink: type,
    sink: *Sink,
    tree: *const box.BoxTree,
    doc: *const dom.Document,
) !void {
    sink.beginTree(doc);
    const viewport = if (doc.viewport.mode == .gui)
        Rect{ .w = doc.viewport.width, .h = doc.viewport.height }
    else
        Rect{ .w = Unit.fromUsize(doc.cols), .h = Unit.fromUsize(doc.rows) };
    try paintBox(
        Sink,
        sink,
        tree,
        doc,
        tree.root,
        sink.initialStyle(),
        .visible,
        null,
        doc.hover_target != null,
        viewport,
    );
}

pub fn paintSubtreeElement(
    comptime Sink: type,
    sink: *Sink,
    tree: *const box.BoxTree,
    node: *dom.Node,
    viewport: Rect,
) !void {
    const element = tree.find(node) orelse return;
    const doc = node.ownerDocument();
    const parent = ancestorPaint(Sink, sink, tree, doc, element.parent, viewport);
    try paintBox(
        Sink,
        sink,
        tree,
        doc,
        element,
        parent.style,
        parent.visibility,
        parent.hover_visibility,
        parent.in_hover_chain,
        parent.clip,
    );
}

pub fn ChildPaint(comptime StyleState: type) type {
    return struct {
        style: StyleState,
        visibility: style_mod.Visibility = .visible,
        hover_visibility: ?style_mod.Visibility = null,
        hover: ?style_mod.HoverStyle = null,
        in_hover_chain: bool = false,
        clip: Rect,
    };
}

pub fn ancestorPaint(
    comptime Sink: type,
    sink: *const Sink,
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    ancestor: ?*const LayoutBox,
    viewport: Rect,
) ChildPaint(Sink.StyleState) {
    const current = ancestor orelse return .{
        .style = sink.initialStyle(),
        .in_hover_chain = doc.hover_target != null,
        .clip = viewport,
    };
    const parent = ancestorPaint(Sink, sink, tree, doc, current.parent, viewport);
    return childPaint(Sink, sink, tree, current, parent.style, parent.hover_visibility, parent.in_hover_chain, parent.clip);
}

pub fn childPaint(
    comptime Sink: type,
    sink: *const Sink,
    tree: *const box.BoxTree,
    current: *const LayoutBox,
    inherited: Sink.StyleState,
    hover_visibility: ?style_mod.Visibility,
    in_hover_chain: bool,
    clip: Rect,
) ChildPaint(Sink.StyleState) {
    const elem = current.asElementConst();
    const computed = &elem.style;
    const kind = current.kind();
    const anonymous = kind == .anonymous_inline or kind == .anonymous_flex_item;
    var base = if (current.bits.has_paint_delta)
        sink.mergeTextDelta(inherited, tree.paintDeltaFor(current))
    else
        inherited;
    if (!anonymous) base = sink.mergeBoxStyle(base, computed);
    if (kind == .element) {
        if (current.owner) |owner| if (owner.rareData()) |rare| if (rare.decoration) |decoration| {
            if (decoration == .text_effects) {
                base = sink.applyTextEffects(base, decoration.text_effects.blink, decoration.text_effects.overline);
            }
        };
    }
    var child_in_hover = in_hover_chain;
    var hover: ?style_mod.HoverStyle = null;
    if (in_hover_chain and kind == .element) {
        if (current.owner) |owner| {
            child_in_hover = owner.isHovered();
            if (child_in_hover and owner.bits.has_hover_style) {
                hover = owner.hoverStyle();
            }
        }
    }
    const own = if (hover) |value| sink.mergeHover(base, value) else base;
    const child_hover_visibility = if (hover) |value| value.visibility orelse hover_visibility else hover_visibility;
    const visibility = child_hover_visibility orelse computed.visibility;
    return .{
        .style = own,
        .hover = hover,
        .in_hover_chain = child_in_hover,
        .visibility = visibility,
        .hover_visibility = child_hover_visibility,
        .clip = switch (computed.overflow) {
            .visible => clip,
            .hidden, .clip => Rect.intersect(clip, elem.padding_rect),
        },
    };
}

fn paintBox(
    comptime Sink: type,
    sink: *Sink,
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    current: *const LayoutBox,
    inherited: Sink.StyleState,
    inherited_visibility: style_mod.Visibility,
    hover_visibility: ?style_mod.Visibility,
    in_hover_chain: bool,
    clip: Rect,
) anyerror!void {
    if (clip.isEmpty()) return;
    const ellipses: []const box.LineEllipsis = if (current.bits.has_line_ellipses)
        tree.line_ellipses.get(current) orelse &.{}
    else
        &.{};
    if (ellipses.len == 0) {
        return paintBoxContent(Sink, sink, tree, doc, current, inherited, inherited_visibility, hover_visibility, in_hover_chain, clip);
    }

    var y = clip.y;
    for (ellipses) |line| {
        const bottom = line.y.add(line.height);
        if (bottom.raw <= clip.y.raw) continue;
        if (line.y.raw >= clip.bottom().raw) break;
        if (line.y.raw > y.raw) {
            const ordinary = Rect.intersect(clip, .{ .x = clip.x, .y = y, .w = clip.w, .h = line.y.sub(y) });
            try paintBoxContent(Sink, sink, tree, doc, current, inherited, inherited_visibility, hover_visibility, in_hover_chain, ordinary);
        }
        const band = Rect.intersect(clip, .{
            .x = clip.x,
            .y = line.y,
            .w = line.x.sub(clip.x).max(Unit.zero),
            .h = line.height,
        });
        try paintBoxContent(Sink, sink, tree, doc, current, inherited, inherited_visibility, hover_visibility, in_hover_chain, band);
        if (line.marker and (hover_visibility orelse inherited_visibility) == .visible) {
            const marker_clip = Rect.intersect(clip, .{ .x = line.x, .y = line.text_y, .w = Unit.one, .h = line.height });
            if (!marker_clip.isEmpty()) try sink.paintEllipsis(doc, line, inherited, marker_clip);
        }
        y = y.max(bottom);
    }
    if (y.raw < clip.bottom().raw) {
        const ordinary = Rect.intersect(clip, .{ .x = clip.x, .y = y, .w = clip.w, .h = clip.bottom().sub(y) });
        try paintBoxContent(Sink, sink, tree, doc, current, inherited, inherited_visibility, hover_visibility, in_hover_chain, ordinary);
    }
}

fn paintBoxContent(
    comptime Sink: type,
    sink: *Sink,
    tree: *const box.BoxTree,
    doc: *const dom.Document,
    current: *const LayoutBox,
    inherited: Sink.StyleState,
    inherited_visibility: style_mod.Visibility,
    hover_visibility: ?style_mod.Visibility,
    in_hover_chain: bool,
    clip: Rect,
) !void {
    if (clip.isEmpty()) return;

    switch (current.kind()) {
        .text => {
            if ((hover_visibility orelse inherited_visibility) == .hidden) return;
            const text_box = current.asTextConst();
            var own = if (current.bits.has_paint_delta)
                sink.mergeTextDelta(inherited, tree.paintDeltaFor(current))
            else
                inherited;
            var keep_background = true;
            if (text_box.paint_ref) |paint_ref| {
                if (hasPaintDelta(paint_ref)) own = sink.mergeTextDelta(own, paint_ref.*);
                keep_background = paint_ref.background == null;
            }
            if (!current.bits.has_text_layout) {
                const default_shape = text_engine.FragmentShape{
                    .height = if (current.rect.h.raw > 0) current.rect.h else Unit.one,
                    .baseline = if (current.rect.h.raw > 0) current.rect.h else Unit.one,
                };
                try sink.paintTextFragment(doc, current, .{
                    .text = text_box.text,
                    .x = current.rect.x,
                    .y = current.rect.y,
                    .width = current.rect.w,
                }, default_shape, own, keep_background, clip, true);
            } else {
                const shapes = tree.fragmentShapesFor(current);
                for (text_box.text_fragments, 0..) |fragment, i| {
                    const shape = if (i < shapes.len) shapes[i] else text_engine.FragmentShape{};
                    try sink.paintTextFragment(doc, current, fragment, shape, own, keep_background, clip, true);
                }
            }
        },
        .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
            const elem = current.asElementConst();
            const computed = &elem.style;
            if (computed.display == .none or computed.display == .contents) return;

            const rect = current.rect;
            if (tree.overflow_bounds_valid) {
                if (Rect.intersect(tree.subtreeRect(current), clip).isEmpty()) return;
            } else if (computed.overflow != .visible and elem.inline_fragments.len == 0 and !current.isReplaced() and Rect.intersect(rect, clip).isEmpty()) {
                return;
            }

            const pushed_opacity = computed.opacity < 1.0;
            if (pushed_opacity) try sink.pushOpacity(computed.opacity);
            defer if (pushed_opacity) sink.popOpacity() catch {};

            const state = childPaint(Sink, sink, tree, current, inherited, hover_visibility, in_hover_chain, clip);
            const own = state.style;
            const hover = state.hover;
            const visibility = state.visibility;
            const visible = visibility == .visible;

            if (visible) {
                const paints_background = computed.background != null or (computed.reverse() orelse false) or
                    (hover != null and (hover.?.background != null or (hover.?.reverse orelse false)));
                const has_border = computed.border_style != .none and (if (tree.cell_borders)
                    current.bits.has_cell_border
                else
                    (computed.border.left.raw > 0 or computed.border.right.raw > 0 or computed.border.top.raw > 0 or computed.border.bottom.raw > 0));
                try sink.paintBoxChrome(current, elem, own, hover, clip, paints_background, has_border);
            }

            if (visible and current.kind() == .element) {
                if (current.owner) |owner| if (owner.rareData()) |rare| if (rare.decoration) |decoration| {
                    try sink.paintDecoration(decoration, rect, clip);
                };
            }

            const child_clip = state.clip;
            const clips_children = computed.overflow != .visible;
            if (clips_children) try sink.pushClip(child_clip, computed.border_radius);
            defer if (clips_children) sink.popClip() catch {};

            if (visible and !child_clip.isEmpty()) {
                if (current.owner) |owner| if (owner.isTag(.hr) and elem.content_rect.w.raw > 0) {
                    try sink.paintHr(elem, own, child_clip);
                };
                if (current.bits.has_decoration_fragments) {
                    var dec_style = own;
                    if (computed.border_color) |color| {
                        dec_style = sink.mergeTextDelta(dec_style, .{ .color = color });
                    }
                    const dec_shape = decorationFragmentShape(doc, computed);
                    const allow_sel = !tableRuleOwner(current.owner);
                    for (tree.decorationFragmentsFor(current)) |fragment| {
                        try sink.paintTextFragment(doc, current, fragment, dec_shape, dec_style, true, child_clip, allow_sel);
                    }
                }
            }

            if (visible and current.bits.has_list_marker and !child_clip.isEmpty()) if (tree.list_markers.get(current)) |marker| {
                const marker_shape = decorationFragmentShape(doc, computed);
                try sink.paintTextFragment(doc, current, .{
                    .text = marker.text,
                    .x = elem.content_rect.x.sub(marker.width),
                    .y = elem.content_rect.y.add(marker.line_offset),
                    .width = marker.width,
                }, marker_shape, own, true, child_clip, true);
            };

            if (current.owner) |owner| if (owner.isCheckbox()) {
                if (@hasDecl(Sink, "paintCheckbox")) {
                    if (visible and !child_clip.isEmpty()) {
                        if (try sink.paintCheckbox(doc, owner, elem.content_rect, own, child_clip)) return;
                    }
                }
            };

            if (current.owner) |owner| if (owner.isSpinner()) {
                if (visible and !child_clip.isEmpty()) {
                    try sink.paintSpinner(doc, owner, elem.content_rect, own, child_clip);
                }
                return;
            };

            if (current.bits.has_image) if (tree.imageFor(current)) |box_img| {
                if (visible) {
                    try sink.paintImage(doc, current, elem, box_img, own, clip);
                }
                return;
            };

            if (!child_clip.isEmpty()) {
                if (tree.paintOrderOverride(current)) |ordered| {
                    for (ordered) |child| {
                        try paintBox(Sink, sink, tree, doc, child, own, visibility, state.hover_visibility, state.in_hover_chain, child_clip);
                    }
                } else {
                    var child = elem.first_child;
                    while (child) |c| : (child = c.next) {
                        try paintBox(Sink, sink, tree, doc, c, own, visibility, state.hover_visibility, state.in_hover_chain, child_clip);
                    }
                }
            }
        },
    }
}

pub fn hasPaintDelta(paint: *const style_mod.PaintStyle) bool {
    return paint.color != null or paint.background != null or paint.underline_color != null or
        paint.bold != null or paint.italic != null or paint.underline != null or
        paint.strikethrough != null or paint.dim != null or paint.reverse != null;
}

pub fn tableRuleOwner(owner: ?*dom.Node) bool {
    const node = owner orelse return false;
    if (node.isTag(.table) or node.isTag(.hr)) return true;
    return node.isTag(.tr) and node.tableRow() != null;
}

fn decorationFragmentShape(doc: *const dom.Document, computed: *const style_mod.ComputedStyle) text_engine.FragmentShape {
    if (doc.viewport.mode != .gui) return .{};
    if (doc.customTextEngine()) |eng| {
        const lm = eng.fontMetrics(text_engine.FontDesc.fromComputed(computed));
        return .{ .height = lm.line_height, .baseline = lm.ascent };
    }
    return .{ .height = doc.viewport.cell_height, .baseline = doc.viewport.cell_height };
}
