//! Style declarations and computed styles for the terminal UI tree.
//!
//! `Style` is an authored declaration: every field is optional, and an unset
//! field means "not specified". `ComputedStyle` is the resolved value a box
//! uses: non-inherited properties fall back to their initial value, inherited
//! properties come from the parent's computed value.
//!
//! Paint properties intentionally stay declarations in `ComputedStyle`; the
//! painter inherits them down the live box chain so hover overlays compose.
//! Class styles live in the document's array-backed stylesheet (`css.zig`).

const std = @import("std");

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

/// A length in layout units (terminal cells).
pub const Dimension = union(enum) {
    auto,
    cells: f64,
    percent: f64,
};

pub const Edges = struct {
    top: f64 = 0,
    right: f64 = 0,
    bottom: f64 = 0,
    left: f64 = 0,

    pub fn all(value: f64) Edges {
        return .{ .top = value, .right = value, .bottom = value, .left = value };
    }

    pub fn horizontal(self: Edges) f64 {
        return self.left + self.right;
    }

    pub fn vertical(self: Edges) f64 {
        return self.top + self.bottom;
    }

    pub fn nonNegative(self: Edges) Edges {
        return .{
            .top = @max(0, self.top),
            .right = @max(0, self.right),
            .bottom = @max(0, self.bottom),
            .left = @max(0, self.left),
        };
    }
};

/// Per-side declaration for padding and border widths. Sides left unset keep
/// the value contributed by an earlier class (or the initial zero).
pub const EdgeDecl = struct {
    top: ?f64 = null,
    right: ?f64 = null,
    bottom: ?f64 = null,
    left: ?f64 = null,

    pub fn all(value: f64) EdgeDecl {
        return .{ .top = value, .right = value, .bottom = value, .left = value };
    }
};

/// Rounded is the terminal representation of a single stroke with rounded corners.
pub const BorderStyle = enum { none, single, rounded };

/// The mouse pointer shape requested by an element, matching the CSS `cursor`
/// names that kitty's OSC 22 protocol standardizes. `Style.pointer` is
/// inherited: `null` keeps the parent's computed shape, `.default` overrides
/// an inherited shape back to the terminal default. The terminal protocol and
/// encoding live in `pointer.zig`.
pub const Pointer = enum {
    default,
    alias,
    cell,
    copy,
    crosshair,
    e_resize,
    ew_resize,
    grab,
    grabbing,
    help,
    move,
    n_resize,
    ne_resize,
    nesw_resize,
    no_drop,
    not_allowed,
    ns_resize,
    nw_resize,
    nwse_resize,
    pointer,
    progress,
    s_resize,
    se_resize,
    sw_resize,
    text,
    vertical_text,
    w_resize,
    wait,
    zoom_in,
    zoom_out,
};

pub const Position = enum { static, relative, absolute, fixed };
pub const Display = enum { block, inline_, inline_block, flex, inline_flex, contents, none };
pub const Overflow = enum { visible, hidden, clip };
/// CSS text-overflow affects only the painting of horizontally overflowing inline content.
pub const TextOverflow = enum { clip, ellipsis };
pub const TextAlign = enum { left, center, right };
pub const Visibility = enum { visible, hidden };

/// CSS `white-space` values, a subset supported by the terminal text engine.
/// `normal` is the initial value and wraps; the preserving values keep their
/// own spaces, the collapsing values fold ASCII whitespace runs to one space.
pub const WhiteSpace = enum { normal, nowrap, pre, pre_wrap, pre_line, break_spaces };

/// CSS `word-break`. `keep_all` suppresses soft wrapping for the text it
/// styles; `break_all` and `break_word` allow breaking inside a word.
pub const WordBreak = enum { normal, break_all, keep_all, break_word };

/// CSS `overflow-wrap`: whether an otherwise unbreakable word may be broken to
/// avoid overflowing its line.
pub const OverflowWrap = enum { normal, break_word, anywhere };

/// The inherited text properties resolved for a box. `ComputedStyle` keeps the
/// optional overrides; a layout box stores the result so text and nested
/// inline boxes inherit the nearest declaration.
pub const TextStyle = struct {
    white_space: WhiteSpace = .normal,
    word_break: WordBreak = .normal,
    overflow_wrap: OverflowWrap = .normal,
    text_align: TextAlign = .left,

    pub fn fromComputed(computed: ComputedStyle) TextStyle {
        return .{
            .white_space = computed.white_space,
            .word_break = computed.word_break,
            .overflow_wrap = computed.overflow_wrap,
            .text_align = computed.text_align,
        };
    }

    pub fn resolveFlow(parent: TextStyle, flow: TextFlow) TextStyle {
        return .{
            .white_space = flow.white_space orelse parent.white_space,
            .word_break = flow.word_break orelse parent.word_break,
            .overflow_wrap = flow.overflow_wrap orelse parent.overflow_wrap,
            .text_align = parent.text_align,
        };
    }

    pub fn preservesSpaces(self: TextStyle) bool {
        return switch (self.white_space) {
            .pre, .pre_wrap, .break_spaces => true,
            else => false,
        };
    }

    pub fn preservesNewlines(self: TextStyle) bool {
        return switch (self.white_space) {
            .pre, .pre_wrap, .pre_line, .break_spaces => true,
            else => false,
        };
    }

    pub fn suppressesWrap(self: TextStyle) bool {
        return self.white_space == .nowrap or
            self.white_space == .pre or
            self.word_break == .keep_all;
    }
};

/// A margin edge is either a fixed cell length or `auto`; auto margins absorb
/// free space in a flex line (css-flexbox-1 §8.1) and center a definite-width
/// block horizontally.
pub const MarginEdge = union(enum) {
    cells: f64,
    auto,

    /// The numeric value, with `auto` resolved to zero. Callers that care
    /// about auto margins check `isAuto` first.
    pub fn resolve(self: MarginEdge) f64 {
        return switch (self) {
            .cells => |value| value,
            .auto => 0,
        };
    }

    pub fn isAuto(self: MarginEdge) bool {
        return self == .auto;
    }
};

/// Space outside the border box. Unlike `Edges`, each side can be `auto`.
pub const Margin = struct {
    top: MarginEdge = .{ .cells = 0 },
    right: MarginEdge = .{ .cells = 0 },
    bottom: MarginEdge = .{ .cells = 0 },
    left: MarginEdge = .{ .cells = 0 },

    pub fn all(value: f64) Margin {
        return .{
            .top = .{ .cells = value },
            .right = .{ .cells = value },
            .bottom = .{ .cells = value },
            .left = .{ .cells = value },
        };
    }

    /// Numeric horizontal margins, with auto counted as zero.
    pub fn horizontal(self: Margin) f64 {
        return self.left.resolve() + self.right.resolve();
    }

    /// Numeric vertical margins, with auto counted as zero.
    pub fn vertical(self: Margin) f64 {
        return self.top.resolve() + self.bottom.resolve();
    }

    pub fn hasAuto(self: Margin) bool {
        return self.top.isAuto() or self.right.isAuto() or
            self.bottom.isAuto() or self.left.isAuto();
    }
};

/// Per-side margin declaration for class merging.
pub const MarginDecl = struct {
    top: ?MarginEdge = null,
    right: ?MarginEdge = null,
    bottom: ?MarginEdge = null,
    left: ?MarginEdge = null,

    pub fn all(value: f64) MarginDecl {
        return .{
            .top = .{ .cells = value },
            .right = .{ .cells = value },
            .bottom = .{ .cells = value },
            .left = .{ .cells = value },
        };
    }
};

/// Row and column gaps between flex lines and flex items, in cells.
pub const Gap = struct {
    row: f64 = 0,
    column: f64 = 0,

    pub fn all(value: f64) Gap {
        return .{ .row = value, .column = value };
    }
};

/// Per-axis gap declaration for class merging.
pub const GapDecl = struct {
    row: ?f64 = null,
    column: ?f64 = null,

    pub fn all(value: f64) GapDecl {
        return .{ .row = value, .column = value };
    }
};

pub const FlexDirection = enum { row, row_reverse, column, column_reverse };
pub const FlexWrap = enum { nowrap, wrap, wrap_reverse };
pub const JustifyContent = enum {
    flex_start,
    center,
    flex_end,
    space_between,
    space_around,
    space_evenly,
};
pub const AlignItems = enum { stretch, flex_start, center, flex_end, baseline };
pub const AlignSelf = enum { auto, stretch, flex_start, center, flex_end, baseline };
pub const AlignContent = enum {
    stretch,
    flex_start,
    center,
    flex_end,
    space_between,
    space_around,
    space_evenly,
};

/// Terminal text-decoration underline shapes (ECMA-48 SGR 4 subparameters).
/// `single` is the fallback every terminal understands; `curly` approximates
/// the browser's wavy squiggle. The value is stored in the cell attribute
/// field, so keep the numeric order stable.
pub const UnderlineStyle = enum(u3) {
    single = 0,
    double = 1,
    curly = 2,
    dotted = 3,
    dashed = 4,
};

/// 8-bit group mask indicating which property groups of a `Style` contain
/// non-null declarations, allowing cascade resolution to skip untouched groups.
pub const StyleMask = packed struct(u8) {
    position: bool = false,
    size: bool = false,
    edges: bool = false,
    display: bool = false,
    text_flow: bool = false,
    flex: bool = false,
    paint: bool = false,
    other: bool = false,

    pub fn isEmpty(self: StyleMask) bool {
        return @as(u8, @bitCast(self)) == 0;
    }
};

/// An authored style declaration. Unset fields are not specified; class
/// declarations merge in order, then the inline `Element` declaration wins.
pub const UserSelect = enum { none, text };

pub const Style = struct {
    position: ?Position = null,
    top: ?Dimension = null,
    right: ?Dimension = null,
    bottom: ?Dimension = null,
    left: ?Dimension = null,

    width: ?Dimension = null,
    height: ?Dimension = null,
    min_width: ?Dimension = null,
    max_width: ?Dimension = null,

    margin: ?MarginDecl = null,
    padding: ?EdgeDecl = null,
    border: ?EdgeDecl = null,
    border_style: ?BorderStyle = null,
    border_color: ?Color = null,

    display: ?Display = null,
    overflow: ?Overflow = null,
    text_overflow: ?TextOverflow = null,
    text_align: ?TextAlign = null,
    visibility: ?Visibility = null,

    white_space: ?WhiteSpace = null,
    word_break: ?WordBreak = null,
    overflow_wrap: ?OverflowWrap = null,

    flex_direction: ?FlexDirection = null,
    flex_wrap: ?FlexWrap = null,
    justify_content: ?JustifyContent = null,
    align_items: ?AlignItems = null,
    align_self: ?AlignSelf = null,
    align_content: ?AlignContent = null,
    flex_grow: ?f64 = null,
    flex_shrink: ?f64 = null,
    flex_basis: ?Dimension = null,
    order: ?i32 = null,
    gap: ?GapDecl = null,

    color: ?Color = null,
    background: ?Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    underline_style: ?UnderlineStyle = null,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,
    pointer: ?Pointer = null,
    user_select: ?UserSelect = null,

    z_index: ?i32 = null,
    translate_x: ?f64 = null,
    translate_y: ?f64 = null,

    /// Merge `over` on top of `base`: later non-null declarations win, and
    /// per-side box declarations merge side by side.
    pub fn merge(base: Style, over: Style) Style {
        var result = base;
        const info = @typeInfo(Style).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (comptime isPartialStruct(FieldType)) {
                @field(result, name) = mergePartialStruct(
                    @field(base, name),
                    @field(over, name),
                );
            } else if (@field(over, name)) |value| {
                @field(result, name) = value;
            }
        }
        return result;
    }

    pub fn mergeAll(styles: []const Style) Style {
        var result = Style{};
        for (styles) |style| result = merge(result, style);
        return result;
    }

    /// Applies non-null fields from this declaration directly onto `result`,
    /// merging box declarations side by side without intermediate `Style` copies.
    pub fn applyTo(self: *const Style, result: *ComputedStyle) void {
        if (self.margin) |decl| {
            if (decl.top) |v| result.margin.top = v;
            if (decl.right) |v| result.margin.right = v;
            if (decl.bottom) |v| result.margin.bottom = v;
            if (decl.left) |v| result.margin.left = v;
        }
        if (self.padding) |decl| {
            if (decl.top) |v| result.padding.top = v;
            if (decl.right) |v| result.padding.right = v;
            if (decl.bottom) |v| result.padding.bottom = v;
            if (decl.left) |v| result.padding.left = v;
        }
        if (self.border) |decl| {
            if (decl.top) |v| result.border.top = v;
            if (decl.right) |v| result.border.right = v;
            if (decl.bottom) |v| result.border.bottom = v;
            if (decl.left) |v| result.border.left = v;
        }
        if (self.gap) |decl| {
            if (decl.row) |v| result.gap.row = v;
            if (decl.column) |v| result.gap.column = v;
        }

        const info = @typeInfo(ComputedStyle).@"struct";
        inline for (info.field_names) |name| {
            if (comptime isBoxField(name)) continue;
            if (@field(self, name)) |value| {
                @field(result, name) = value;
            }
        }
    }

    /// Computes which property groups in this `Style` have at least one non-null field.
    pub fn computeMask(self: *const Style) StyleMask {
        @setEvalBranchQuota(10_000);
        var mask = StyleMask{};
        const info = @typeInfo(Style).@"struct";
        inline for (info.field_names) |name| {
            if (@field(self, name) != null) {
                @field(mask, @tagName(fieldGroupName(name))) = true;
            }
        }
        return mask;
    }

    /// Applies only the property groups marked in `mask` onto `result`.
    pub fn applyToMasked(self: *const Style, mask: StyleMask, result: *ComputedStyle) void {
        if (mask.isEmpty()) return;
        if (mask.position) {
            if (self.position) |v| result.position = v;
            if (self.top) |v| result.top = v;
            if (self.right) |v| result.right = v;
            if (self.bottom) |v| result.bottom = v;
            if (self.left) |v| result.left = v;
        }
        if (mask.size) {
            if (self.width) |v| result.width = v;
            if (self.height) |v| result.height = v;
            if (self.min_width) |v| result.min_width = v;
            if (self.max_width) |v| result.max_width = v;
        }
        if (mask.edges) {
            if (self.margin) |decl| {
                if (decl.top) |v| result.margin.top = v;
                if (decl.right) |v| result.margin.right = v;
                if (decl.bottom) |v| result.margin.bottom = v;
                if (decl.left) |v| result.margin.left = v;
            }
            if (self.padding) |decl| {
                if (decl.top) |v| result.padding.top = v;
                if (decl.right) |v| result.padding.right = v;
                if (decl.bottom) |v| result.padding.bottom = v;
                if (decl.left) |v| result.padding.left = v;
            }
            if (self.border) |decl| {
                if (decl.top) |v| result.border.top = v;
                if (decl.right) |v| result.border.right = v;
                if (decl.bottom) |v| result.border.bottom = v;
                if (decl.left) |v| result.border.left = v;
            }
            if (self.border_style) |v| result.border_style = v;
            if (self.border_color) |v| result.border_color = v;
        }
        if (mask.display) {
            if (self.display) |v| result.display = v;
            if (self.overflow) |v| result.overflow = v;
            if (self.text_overflow) |v| result.text_overflow = v;
            if (self.text_align) |v| result.text_align = v;
            if (self.visibility) |v| result.visibility = v;
        }
        if (mask.text_flow) {
            if (self.white_space) |v| result.white_space = v;
            if (self.word_break) |v| result.word_break = v;
            if (self.overflow_wrap) |v| result.overflow_wrap = v;
        }
        if (mask.flex) {
            if (self.flex_direction) |v| result.flex_direction = v;
            if (self.flex_wrap) |v| result.flex_wrap = v;
            if (self.justify_content) |v| result.justify_content = v;
            if (self.align_items) |v| result.align_items = v;
            if (self.align_self) |v| result.align_self = v;
            if (self.align_content) |v| result.align_content = v;
            if (self.flex_grow) |v| result.flex_grow = v;
            if (self.flex_shrink) |v| result.flex_shrink = v;
            if (self.flex_basis) |v| result.flex_basis = v;
            if (self.order) |v| result.order = v;
            if (self.gap) |decl| {
                if (decl.row) |v| result.gap.row = v;
                if (decl.column) |v| result.gap.column = v;
            }
        }
        if (mask.paint) {
            if (self.color) |v| result.color = v;
            if (self.background) |v| result.background = v;
            if (self.bold) |v| result.bold = v;
            if (self.italic) |v| result.italic = v;
            if (self.underline) |v| result.underline = v;
            if (self.underline_style) |v| result.underline_style = v;
            if (self.strikethrough) |v| result.strikethrough = v;
            if (self.dim) |v| result.dim = v;
            if (self.reverse) |v| result.reverse = v;
        }
        if (mask.other) {
            if (self.pointer) |v| result.pointer = v;
            if (self.user_select) |v| result.user_select = v;
            if (self.z_index) |v| result.z_index = v;
            if (self.translate_x) |v| result.translate_x = v;
            if (self.translate_y) |v| result.translate_y = v;
        }
    }

    fn fieldGroupName(comptime name: []const u8) std.meta.FieldEnum(StyleMask) {
        if (comptime inList(name, &.{ "position", "top", "right", "bottom", "left" })) return .position;
        if (comptime inList(name, &.{ "width", "height", "min_width", "max_width" })) return .size;
        if (comptime inList(name, &.{ "margin", "padding", "border", "border_style", "border_color" })) return .edges;
        if (comptime inList(name, &.{ "display", "overflow", "text_overflow", "text_align", "visibility" })) return .display;
        if (comptime inList(name, &.{ "white_space", "word_break", "overflow_wrap" })) return .text_flow;
        if (comptime inList(name, &.{ "flex_direction", "flex_wrap", "justify_content", "align_items", "align_self", "align_content", "flex_grow", "flex_shrink", "flex_basis", "order", "gap" })) return .flex;
        if (comptime inList(name, &.{ "color", "background", "bold", "italic", "underline", "underline_style", "strikethrough", "dim", "reverse" })) return .paint;
        if (comptime inList(name, &.{ "pointer", "user_select", "z_index", "translate_x", "translate_y" })) return .other;
        @compileError("unmapped Style field: " ++ name);
    }

    fn inList(comptime target: []const u8, comptime list: []const []const u8) bool {
        for (list) |item| {
            if (std.mem.eql(u8, target, item)) return true;
        }
        return false;
    }

    /// Resolve this declaration against the parent computed style. Inherited
    /// fields fall back to the parent, everything else to the initial value.
    pub fn resolve(self: Style, parent: ComputedStyle, default_display: Display) ComputedStyle {
        var result = ComputedStyle.initialFromParent(&parent, default_display);
        self.applyTo(&result);
        return result;
    }
};

/// The resolved style carried by a layout box. Layout, text-flow, pointer and
/// visibility properties are computed; paint properties stay declarations and
/// are resolved by the paint pass (so hover overlays keep working).
pub const ComputedStyle = struct {
    position: Position = .static,
    top: Dimension = .auto,
    right: Dimension = .auto,
    bottom: Dimension = .auto,
    left: Dimension = .auto,

    width: Dimension = .auto,
    height: Dimension = .auto,
    min_width: Dimension = .auto,
    max_width: Dimension = .auto,

    margin: Margin = .{},
    padding: Edges = .{},
    border: Edges = .{},
    border_style: BorderStyle = .single,
    border_color: ?Color = null,

    display: Display = .block,
    overflow: Overflow = .visible,
    text_overflow: TextOverflow = .clip,
    text_align: TextAlign = .left,
    visibility: Visibility = .visible,

    white_space: WhiteSpace = .normal,
    word_break: WordBreak = .normal,
    overflow_wrap: OverflowWrap = .normal,

    flex_direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .nowrap,
    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    flex_grow: f64 = 0,
    flex_shrink: f64 = 1,
    flex_basis: Dimension = .auto,
    order: i32 = 0,
    gap: Gap = .{},

    color: ?Color = null,
    background: ?Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    underline_style: ?UnderlineStyle = null,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,

    pointer: Pointer = .default,
    /// Terminal default: selection is opt-in. Unset descendants follow
    /// the parent used value; explicit none opts a subtree out.
    user_select: UserSelect = .none,

    z_index: i32 = 0,
    translate_x: f64 = 0,
    translate_y: f64 = 0,

    pub fn initial(display: Display) ComputedStyle {
        var result = ComputedStyle{};
        result.display = display;
        return result;
    }

    /// Initial computed style seeded with the parent's inherited properties.
    pub fn initialFromParent(parent: *const ComputedStyle, display: Display) ComputedStyle {
        var result = ComputedStyle{};
        result.display = display;
        result.text_align = parent.text_align;
        result.visibility = parent.visibility;
        result.white_space = parent.white_space;
        result.word_break = parent.word_break;
        result.overflow_wrap = parent.overflow_wrap;
        result.pointer = parent.pointer;
        result.user_select = parent.user_select;
        return result;
    }
};

fn isBoxField(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "margin") or
        std.mem.eql(u8, name, "padding") or
        std.mem.eql(u8, name, "border") or
        std.mem.eql(u8, name, "gap");
}

fn isPartialStruct(comptime T: type) bool {
    const info = @typeInfo(T);
    switch (info) {
        .optional => |opt| {
            switch (@typeInfo(opt.child)) {
                .@"struct" => |inner| {
                    for (inner.field_types) |FieldType| {
                        if (@typeInfo(FieldType) != .optional) return false;
                    }
                    return true;
                },
                else => return false,
            }
        },
        else => return false,
    }
}

fn mergePartialStruct(base: anytype, over: @TypeOf(base)) @TypeOf(base) {
    if (over == null) return base;
    if (base == null) return over;
    const Inner = @typeInfo(@TypeOf(base)).optional.child;
    var result = base.?;
    const info = @typeInfo(Inner).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        _ = FieldType;
        if (@field(over.?, name)) |value| {
            @field(result, name) = value;
        }
    }
    return result;
}

/// The paint-only subset of `Style`: what a text run/span contributes to the
/// cell style. `null` booleans are unspecified and inherit from the parent.
pub const PaintStyle = struct {
    color: ?Color = null,
    background: ?Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    underline_style: UnderlineStyle = .single,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,

    pub fn eql(a: PaintStyle, b: PaintStyle) bool {
        return std.meta.eql(a, b);
    }
};

/// Paint-only overrides applied while an element is in the hover chain
/// (`Element.hover_style`). Every field is optional so a declaration is a
/// delta: `null` keeps the element's own value, while `false` clears a
/// boolean attribute. No property here affects layout: hover is applied by the
/// painter and never dirties or re-runs layout.
pub const HoverStyle = struct {
    color: ?Color = null,
    background: ?Color = null,
    border_color: ?Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    underline_style: UnderlineStyle = .single,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,
    /// Paint visibility for this element and its descendants while it is
    /// hovered. Unlike the other paint deltas this deliberately beats a
    /// descendant's own `visibility` declaration, so it can express upstream
    /// rules such as `.parent:hover .child { opacity: 1 }`: the child keeps
    /// its layout and hit box but only paints during hover. `null` keeps the
    /// computed value. This is still paint-only; layout and hit testing never
    /// depend on it.
    visibility: ?Visibility = null,
};

/// Text-flow overrides carried by a text node. They resolve against the parent
/// box's `TextStyle`.
pub const TextFlow = struct {
    white_space: ?WhiteSpace = null,
    word_break: ?WordBreak = null,
    overflow_wrap: ?OverflowWrap = null,
};

pub fn paintStyleOf(style: Style) PaintStyle {
    return .{
        .color = style.color,
        .background = style.background,
        .bold = style.bold,
        .italic = style.italic,
        .underline = style.underline,
        .underline_style = style.underline_style orelse .single,
        .strikethrough = style.strikethrough,
        .dim = style.dim,
        .reverse = style.reverse,
    };
}

pub fn textFlowOf(style: Style) TextFlow {
    return .{
        .white_space = style.white_space,
        .word_break = style.word_break,
        .overflow_wrap = style.overflow_wrap,
    };
}

/// Accumulate the inherited paint declarations of a style-only ancestor
/// (`display: contents`) into the paint delta of its box descendants.
pub fn paintInherit(base: PaintStyle, computed: ComputedStyle) PaintStyle {
    var result = base;
    if (computed.color) |color| result.color = color;
    if (computed.bold) |value| result.bold = value;
    if (computed.italic) |value| result.italic = value;
    if (computed.underline) |value| result.underline = value;
    if (computed.underline_style) |value| result.underline_style = value;
    if (computed.strikethrough) |value| result.strikethrough = value;
    if (computed.dim) |value| result.dim = value;
    if (computed.reverse) |value| result.reverse = value;
    return result;
}

pub fn borderWidths(style: ComputedStyle) Edges {
    return borderWidthsPtr(&style);
}

pub fn borderWidthsPtr(style: *const ComputedStyle) Edges {
    if (style.border_style == .none) return .{};
    return style.border.nonNegative();
}

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,

    pub fn right(self: Rect) f64 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f64 {
        return self.y + self.h;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn inset(self: Rect, edges: Edges) Rect {
        return .{
            .x = self.x + edges.left,
            .y = self.y + edges.top,
            .w = @max(0, self.w - edges.left - edges.right),
            .h = @max(0, self.h - edges.top - edges.bottom),
        };
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.right(), b.right());
        const y1 = @min(a.bottom(), b.bottom());
        return .{
            .x = x0,
            .y = y0,
            .w = @max(0, x1 - x0),
            .h = @max(0, y1 - y0),
        };
    }
};
