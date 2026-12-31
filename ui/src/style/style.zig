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

pub const LayoutUnit = @import("layout_unit.zig").LayoutUnit;

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub fn eql(a_col: Color, b_col: Color) bool {
        return a_col.r == b_col.r and a_col.g == b_col.g and a_col.b == b_col.b and a_col.a == b_col.a;
    }
};

/// Caret shapes shared across terminal (DECSCUSR) and native GUI backends.
pub const CursorShape = enum { block, underline, bar };

pub const BackendMode = enum { tui, gui };
pub const Axis = enum { horizontal, vertical };
pub const LengthUnit = enum(u1) { cells = 0, px = 1 };

/// Nominal CSS pixel size of one terminal cell when resolving `.px` in TUI mode.
pub const default_tui_cell_width_px: f32 = 8.0;
pub const default_tui_cell_height_px: f32 = 16.0;

/// Viewport dimensions and coordinate scale shared by layout, hit testing and
/// cascade resolution. In TUI mode 1.0 LayoutUnit = 1 cell; in GUI mode 1.0
/// LayoutUnit = 1 logical CSS pixel (point).
pub const ViewportMetrics = struct {
    width: LayoutUnit = LayoutUnit.fromUsize(80),
    height: LayoutUnit = LayoutUnit.fromUsize(24),
    scale_factor: f32 = 1.0,
    cell_width: LayoutUnit = LayoutUnit.one,
    cell_height: LayoutUnit = LayoutUnit.one,
    mode: BackendMode = .tui,

    pub fn tui(cols: usize, rows: usize) ViewportMetrics {
        return .{
            .width = LayoutUnit.fromUsize(@max(cols, 1)),
            .height = LayoutUnit.fromUsize(@max(rows, 1)),
            .scale_factor = 1.0,
            .cell_width = LayoutUnit.one,
            .cell_height = LayoutUnit.one,
            .mode = .tui,
        };
    }

    pub fn gui(width_px: f32, height_px: f32, scale_factor: f32, cell_w_px: f32, cell_h_px: f32) ViewportMetrics {
        return .{
            .width = LayoutUnit.fromFloat(@max(width_px, 1.0)),
            .height = LayoutUnit.fromFloat(@max(height_px, 1.0)),
            .scale_factor = if (scale_factor > 0) scale_factor else 1.0,
            .cell_width = LayoutUnit.fromFloat(@max(cell_w_px, 1.0)),
            .cell_height = LayoutUnit.fromFloat(@max(cell_h_px, 1.0)),
            .mode = .gui,
        };
    }

    pub inline fn cellAxis(self: ViewportMetrics, axis: Axis) LayoutUnit {
        return switch (axis) {
            .horizontal => self.cell_width,
            .vertical => self.cell_height,
        };
    }

    pub inline fn resolveScalar(self: ViewportMetrics, value: f32, unit: LengthUnit, axis: Axis) LayoutUnit {
        return switch (self.mode) {
            .tui => switch (unit) {
                .cells => LayoutUnit.fromFloat(value),
                .px => LayoutUnit.fromFloat(value / (if (axis == .horizontal) default_tui_cell_width_px else default_tui_cell_height_px)),
            },
            .gui => switch (unit) {
                .px => LayoutUnit.fromFloat(value),
                .cells => LayoutUnit.fromFloat(value).mul(self.cellAxis(axis)),
            },
        };
    }

    /// Resolves a border width scalar. In TUI mode borders occupy terminal
    /// cells; in GUI mode borders always resolve in CSS logical pixels so
    /// cell-authored `border = all(1)` renders as a crisp 1px CSS border and
    /// explicit pixel borders (`allPx(4)`, `allPx(8)`) preserve exact thickness.
    pub inline fn resolveBorderScalar(self: ViewportMetrics, value: f32, unit: LengthUnit, axis: Axis) LayoutUnit {
        return switch (self.mode) {
            .tui => self.resolveScalar(value, unit, axis),
            .gui => LayoutUnit.fromFloat(value),
        };
    }

    pub inline fn resolveLengthUnit(self: ViewportMetrics, value: LayoutUnit, unit: LengthUnit, axis: Axis) LayoutUnit {
        return switch (self.mode) {
            .tui => switch (unit) {
                .cells => value,
                .px => value.div(LayoutUnit.fromFloat(if (axis == .horizontal) default_tui_cell_width_px else default_tui_cell_height_px)),
            },
            .gui => switch (unit) {
                .px => value,
                .cells => value.mul(self.cellAxis(axis)),
            },
        };
    }

    pub inline fn resolveDimension(self: ViewportMetrics, dim: ComputedDimension, base: ?LayoutUnit, axis: Axis) ?LayoutUnit {
        return switch (dim) {
            .auto => null,
            .cells => |value| self.resolveLengthUnit(value, .cells, axis),
            .px => |value| self.resolveLengthUnit(value, .px, axis),
            .percent => |percent| if (base) |b| b.mulFloat(@as(f64, percent) / 100.0) else null,
        };
    }
};

/// Interned font family identifier into `Document.font_families`.
pub const FontFamilyId = enum(u16) {
    system_ui = 0,
    monospace = 1,
    _,
};

/// CSS numeric font weight (100..900).
pub const FontWeight = enum(u16) {
    thin = 100,
    extra_light = 200,
    light = 300,
    normal = 400,
    medium = 500,
    semi_bold = 600,
    bold = 700,
    extra_bold = 800,
    black = 900,
    _,
};

pub const FontStyle = enum(u2) { normal = 0, italic = 1, oblique = 2 };

pub const LineHeight = union(enum) {
    normal,
    multiplier: f32,
    px: f32,
};

pub const CornerRadii = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,

    pub fn all(radius: f32) CornerRadii {
        return .{ .top_left = radius, .top_right = radius, .bottom_right = radius, .bottom_left = radius };
    }

    pub fn isZero(self: CornerRadii) bool {
        return self.top_left == 0 and self.top_right == 0 and self.bottom_right == 0 and self.bottom_left == 0;
    }
};

pub const CornerRadiiDecl = struct {
    top_left: ?f32 = null,
    top_right: ?f32 = null,
    bottom_right: ?f32 = null,
    bottom_left: ?f32 = null,

    pub fn all(radius: f32) CornerRadiiDecl {
        return .{ .top_left = radius, .top_right = radius, .bottom_right = radius, .bottom_left = radius };
    }
};

/// Basic CSS `box-shadow` (outer drop shadow rendered analytically in GUI mode).
pub const BoxShadow = struct {
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    blur_radius: f32 = 0,
    spread_radius: f32 = 0,
    color: Color = .{ .r = 0, .g = 0, .b = 0, .a = 96 },
};

/// Compact 8-byte representation of `BoxShadow` used inside `StoredStyle` and
/// `ComputedStyle` to keep layout/style payloads within cache budgets.
pub const PackedShadow = extern struct {
    offset_x: i8 = 0,
    offset_y: i8 = 0,
    blur_radius: u8 = 0,
    spread_radius: i8 = 0,
    color: PackedColor = .{ .r = 0, .g = 0, .b = 0, .a = 0 },

    pub fn fromShadow(sh: BoxShadow) PackedShadow {
        return .{
            .offset_x = @intFromFloat(std.math.clamp(@round(sh.offset_x), -127.0, 127.0)),
            .offset_y = @intFromFloat(std.math.clamp(@round(sh.offset_y), -127.0, 127.0)),
            .blur_radius = @intFromFloat(std.math.clamp(@round(sh.blur_radius), 0.0, 255.0)),
            .spread_radius = @intFromFloat(std.math.clamp(@round(sh.spread_radius), -127.0, 127.0)),
            .color = PackedColor.fromColor(sh.color),
        };
    }

    pub fn toShadow(self: PackedShadow) BoxShadow {
        return .{
            .offset_x = @floatFromInt(self.offset_x),
            .offset_y = @floatFromInt(self.offset_y),
            .blur_radius = @floatFromInt(self.blur_radius),
            .spread_radius = @floatFromInt(self.spread_radius),
            .color = self.color.toColor(),
        };
    }

    pub inline fn isVisible(self: PackedShadow) bool {
        return self.color.a != 0;
    }
};

/// A length in layout units (terminal cells, logical pixels, or percentage).
pub const Dimension = union(enum) {
    auto,
    cells: f32,
    px: f32,
    percent: f32,
};

/// Resolved length carried by `ComputedStyle`. Cell and pixel values are
/// quantized once during cascade resolution instead of re-converting floats in
/// the layout solver.
pub const ComputedDimension = union(enum) {
    auto,
    cells: LayoutUnit,
    px: LayoutUnit,
    percent: f32,

    pub fn fromDecl(decl: Dimension) ComputedDimension {
        return switch (decl) {
            .auto => .auto,
            .cells => |value| .{ .cells = LayoutUnit.fromFloat(value) },
            .px => |value| .{ .px = LayoutUnit.fromFloat(value) },
            .percent => |value| .{ .percent = value },
        };
    }
};

pub const Edges = struct {
    top: LayoutUnit = LayoutUnit.zero,
    right: LayoutUnit = LayoutUnit.zero,
    bottom: LayoutUnit = LayoutUnit.zero,
    left: LayoutUnit = LayoutUnit.zero,

    pub fn all(value: f64) Edges {
        const unit = LayoutUnit.fromFloat(value);
        return .{ .top = unit, .right = unit, .bottom = unit, .left = unit };
    }

    pub fn horizontal(self: Edges) LayoutUnit {
        return self.left.add(self.right);
    }

    pub fn vertical(self: Edges) LayoutUnit {
        return self.top.add(self.bottom);
    }

    pub fn nonNegative(self: Edges) Edges {
        return .{
            .top = self.top.max(LayoutUnit.zero),
            .right = self.right.max(LayoutUnit.zero),
            .bottom = self.bottom.max(LayoutUnit.zero),
            .left = self.left.max(LayoutUnit.zero),
        };
    }
};

/// Per-side declaration for padding and border widths. Sides left unset keep
/// the value contributed by an earlier class (or the initial zero). `unit`
/// defaults to `.cells` when null.
pub const EdgeDecl = struct {
    top: ?f32 = null,
    right: ?f32 = null,
    bottom: ?f32 = null,
    left: ?f32 = null,
    unit: ?LengthUnit = null,

    pub fn all(value: f64) EdgeDecl {
        return .{ .top = @floatCast(value), .right = @floatCast(value), .bottom = @floatCast(value), .left = @floatCast(value) };
    }

    pub fn allPx(value: f64) EdgeDecl {
        return .{ .top = @floatCast(value), .right = @floatCast(value), .bottom = @floatCast(value), .left = @floatCast(value), .unit = .px };
    }
};

/// Rounded is the terminal representation of a single stroke with rounded corners.
pub const BorderStyle = enum { none, single, rounded, solid, double, dashed, dotted };

/// Inherited CSS pointer-events for HTML boxes. SVG shape tests are
/// outside the terminal renderer.
pub const PointerEvents = enum { auto, none };

/// The mouse pointer shape requested by an element, matching the CSS `cursor`
/// names that kitty's OSC 22 protocol standardizes. `Style.pointer` is
/// inherited: `null` keeps the parent's computed shape, `.default` overrides
/// an inherited shape back to the terminal default. The terminal protocol and
/// encoding live in `pointer.zig`.
pub const Pointer = enum(u5) {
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
pub const Display = enum { block, list_item, table, table_row_group, table_row, table_cell, inline_, inline_block, flex, inline_flex, contents, none };
pub const Overflow = enum { visible, hidden, clip };
/// CSS text-overflow affects only the painting of horizontally overflowing inline content.
pub const TextOverflow = enum { clip, ellipsis };
pub const TextAlign = enum(u2) { left, center, right };
pub const Visibility = enum(u1) { visible, hidden };

/// CSS `white-space` values, a subset supported by the terminal text engine.
/// `normal` is the initial value and wraps; the preserving values keep their
/// own spaces, the collapsing values fold ASCII whitespace runs to one space.
pub const WhiteSpace = enum(u3) { normal, nowrap, pre, pre_wrap, pre_line, break_spaces };

/// CSS `word-break`. `keep_all` suppresses soft wrapping for the text it
/// styles; `break_all` and `break_word` allow breaking inside a word.
pub const WordBreak = enum(u2) { normal, break_all, keep_all, break_word };

/// CSS `overflow-wrap`: whether an otherwise unbreakable word may be broken to
/// avoid overflowing its line.
pub const OverflowWrap = enum(u2) { normal, break_word, anywhere };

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

/// A margin edge is either a fixed cell/pixel length or `auto`; auto margins
/// absorb free space in a flex line (css-flexbox-1 §8.1) and center a
/// definite-width block horizontally.
pub const MarginEdge = union(enum) {
    cells: f32,
    px: f32,
    auto,

    /// The numeric value, with `auto` resolved to zero. Callers that care
    /// about auto margins check `isAuto` first.
    pub fn resolve(self: MarginEdge) f64 {
        return switch (self) {
            .cells => |value| value,
            .px => |value| value,
            .auto => 0,
        };
    }

    pub fn isAuto(self: MarginEdge) bool {
        return self == .auto;
    }
};

/// Resolved margin edge retains the auto marker until layout distributes free space.
pub const ComputedMarginEdge = union(enum) {
    cells: LayoutUnit,
    px: LayoutUnit,
    auto,

    pub fn fromDecl(decl: MarginEdge) ComputedMarginEdge {
        return switch (decl) {
            .auto => .auto,
            .cells => |value| .{ .cells = LayoutUnit.fromFloat(value) },
            .px => |value| .{ .px = LayoutUnit.fromFloat(value) },
        };
    }

    pub fn unit(self: ComputedMarginEdge) LayoutUnit {
        return switch (self) {
            .auto => LayoutUnit.zero,
            .cells => |value| value,
            .px => |value| value,
        };
    }

    pub fn resolve(self: ComputedMarginEdge) f64 {
        return switch (self) {
            .auto => 0,
            .cells => |value| value.toFloat(),
            .px => |value| value.toFloat(),
        };
    }

    pub fn isAuto(self: ComputedMarginEdge) bool {
        return self == .auto;
    }
};

/// Space outside the border box. Unlike `Edges`, each side can be `auto`.
pub const Margin = struct {
    pub const Side = enum { top, right, bottom, left };

    pub const AutoMask = packed struct(u8) {
        top: bool = false,
        right: bool = false,
        bottom: bool = false,
        left: bool = false,
        _pad: u4 = 0,
    };

    top: LayoutUnit = LayoutUnit.zero,
    right: LayoutUnit = LayoutUnit.zero,
    bottom: LayoutUnit = LayoutUnit.zero,
    left: LayoutUnit = LayoutUnit.zero,
    auto: AutoMask = .{},

    pub fn all(value: f64) Margin {
        const unit = LayoutUnit.fromFloat(value);
        return .{
            .top = unit,
            .right = unit,
            .bottom = unit,
            .left = unit,
        };
    }

    pub inline fn setEdge(self: *Margin, comptime side: Side, value: ComputedMarginEdge) void {
        switch (value) {
            .auto => {
                @field(self, @tagName(side)) = LayoutUnit.zero;
                @field(self.auto, @tagName(side)) = true;
            },
            .cells => |v| {
                @field(self, @tagName(side)) = v;
                @field(self.auto, @tagName(side)) = false;
            },
            .px => |v| {
                @field(self, @tagName(side)) = v;
                @field(self.auto, @tagName(side)) = false;
            },
        }
    }

    pub inline fn setDecl(self: *Margin, comptime side: Side, decl: MarginEdge) void {
        self.setEdge(side, ComputedMarginEdge.fromDecl(decl));
    }

    pub inline fn setDeclWithMetrics(self: *Margin, comptime side: Side, decl: MarginEdge, metrics: ViewportMetrics) void {
        const axis: Axis = switch (side) {
            .left, .right => .horizontal,
            .top, .bottom => .vertical,
        };
        switch (decl) {
            .auto => self.setEdge(side, .auto),
            .cells => |v| self.setEdge(side, .{ .cells = metrics.resolveScalar(v, .cells, axis) }),
            .px => |v| self.setEdge(side, .{ .px = metrics.resolveScalar(v, .px, axis) }),
        }
    }

    pub inline fn edge(self: Margin, comptime side: Side) ComputedMarginEdge {
        if (@field(self.auto, @tagName(side))) return .auto;
        return .{ .cells = @field(self, @tagName(side)) };
    }

    /// Numeric horizontal margins, with auto counted as zero.
    pub fn horizontal(self: Margin) f64 {
        const l: f64 = if (self.auto.left) 0 else self.left.toFloat();
        const r: f64 = if (self.auto.right) 0 else self.right.toFloat();
        return l + r;
    }

    /// Numeric vertical margins, with auto counted as zero.
    pub fn vertical(self: Margin) f64 {
        const t: f64 = if (self.auto.top) 0 else self.top.toFloat();
        const b: f64 = if (self.auto.bottom) 0 else self.bottom.toFloat();
        return t + b;
    }

    pub fn hasAuto(self: Margin) bool {
        return @as(u8, @bitCast(self.auto)) != 0;
    }
};

pub const DimSlot = enum(u4) {
    top = 0,
    right = 1,
    bottom = 2,
    left = 3,
    width = 4,
    height = 5,
    min_width = 6,
    max_width = 7,
    flex_basis = 8,
};

pub const CompactDimensions = struct {
    pub const Tag = enum(u2) { auto = 0, cells = 1, percent = 2, px = 3 };
    pub const Tags = packed struct(u32) {
        top: Tag = .auto,
        right: Tag = .auto,
        bottom: Tag = .auto,
        left: Tag = .auto,
        width: Tag = .auto,
        height: Tag = .auto,
        min_width: Tag = .auto,
        max_width: Tag = .auto,
        flex_basis: Tag = .auto,
        _pad: u14 = 0,
    };

    vals: [9]u32 = @splat(0),
    tags: Tags = .{},

    pub inline fn get(self: CompactDimensions, comptime slot: DimSlot) ComputedDimension {
        const idx = @intFromEnum(slot);
        return switch (@field(self.tags, @tagName(slot))) {
            .auto => .auto,
            .cells => .{ .cells = .{ .raw = @bitCast(self.vals[idx]) } },
            .px => .{ .px = .{ .raw = @bitCast(self.vals[idx]) } },
            .percent => .{ .percent = @bitCast(self.vals[idx]) },
        };
    }

    pub inline fn set(self: *CompactDimensions, comptime slot: DimSlot, value: ComputedDimension) void {
        const idx = @intFromEnum(slot);
        switch (value) {
            .auto => {
                @field(self.tags, @tagName(slot)) = .auto;
                self.vals[idx] = 0;
            },
            .cells => |v| {
                @field(self.tags, @tagName(slot)) = .cells;
                self.vals[idx] = @bitCast(v.raw);
            },
            .px => |v| {
                @field(self.tags, @tagName(slot)) = .px;
                self.vals[idx] = @bitCast(v.raw);
            },
            .percent => |v| {
                @field(self.tags, @tagName(slot)) = .percent;
                self.vals[idx] = @bitCast(v);
            },
        }
    }

    pub inline fn isAuto(self: CompactDimensions, comptime slot: DimSlot) bool {
        return @field(self.tags, @tagName(slot)) == .auto;
    }

    pub inline fn isPercent(self: CompactDimensions, comptime slot: DimSlot) bool {
        return @field(self.tags, @tagName(slot)) == .percent;
    }

    pub inline fn isCells(self: CompactDimensions, comptime slot: DimSlot) bool {
        return @field(self.tags, @tagName(slot)) == .cells;
    }

    pub inline fn isPx(self: CompactDimensions, comptime slot: DimSlot) bool {
        return @field(self.tags, @tagName(slot)) == .px;
    }

    pub inline fn isLength(self: CompactDimensions, comptime slot: DimSlot) bool {
        const tag = @field(self.tags, @tagName(slot));
        return tag == .cells or tag == .px;
    }

    pub inline fn cellsVal(self: CompactDimensions, comptime slot: DimSlot) LayoutUnit {
        return .{ .raw = @bitCast(self.vals[@intFromEnum(slot)]) };
    }

    pub inline fn resolveLength(self: CompactDimensions, comptime slot: DimSlot, axis: Axis, metrics: ViewportMetrics) ?LayoutUnit {
        const idx = @intFromEnum(slot);
        return switch (@field(self.tags, @tagName(slot))) {
            .cells => metrics.resolveLengthUnit(.{ .raw = @bitCast(self.vals[idx]) }, .cells, axis),
            .px => metrics.resolveLengthUnit(.{ .raw = @bitCast(self.vals[idx]) }, .px, axis),
            .auto, .percent => null,
        };
    }
};

pub const PaintFlags = packed struct(u16) {
    bold: u2 = 0,
    italic: u2 = 0,
    underline: u2 = 0,
    strikethrough: u2 = 0,
    dim: u2 = 0,
    reverse: u2 = 0,
    underline_style: u3 = 0,
    background_pattern: BackgroundPattern = .none,

    pub inline fn isEmpty(self: PaintFlags) bool {
        return @as(u16, @bitCast(self)) == 0;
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
            .top = .{ .cells = @floatCast(value) },
            .right = .{ .cells = @floatCast(value) },
            .bottom = .{ .cells = @floatCast(value) },
            .left = .{ .cells = @floatCast(value) },
        };
    }

    pub fn allPx(value: f64) MarginDecl {
        return .{
            .top = .{ .px = @floatCast(value) },
            .right = .{ .px = @floatCast(value) },
            .bottom = .{ .px = @floatCast(value) },
            .left = .{ .px = @floatCast(value) },
        };
    }
};

/// Row and column gaps between flex lines and flex items, in layout units.
pub const Gap = struct {
    row: LayoutUnit = LayoutUnit.zero,
    column: LayoutUnit = LayoutUnit.zero,

    pub fn all(value: f64) Gap {
        return .{ .row = LayoutUnit.fromFloat(value), .column = LayoutUnit.fromFloat(value) };
    }
};

/// Per-axis gap declaration for class merging.
pub const GapDecl = struct {
    row: ?f32 = null,
    column: ?f32 = null,
    unit: ?LengthUnit = null,

    pub fn all(value: f64) GapDecl {
        return .{ .row = @floatCast(value), .column = @floatCast(value) };
    }

    pub fn allPx(value: f64) GapDecl {
        return .{ .row = @floatCast(value), .column = @floatCast(value), .unit = .px };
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

    pub fn isPaintOnly(self: StyleMask) bool {
        return @as(u8, @bitCast(self)) == @as(u8, @bitCast(StyleMask{ .paint = true }));
    }
};

pub const PackedColor = packed struct(u32) {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub inline fn fromColor(color: Color) PackedColor {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
    }

    pub inline fn toColor(self: PackedColor) Color {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = self.a };
    }
};

inline fn encodeOptBool(v: ?bool) u2 {
    if (v) |b| return if (b) 2 else 1;
    return 0;
}

inline fn decodeOptBool(raw: u2) ?bool {
    return switch (raw) {
        0 => null,
        1 => false,
        2 => true,
        else => unreachable,
    };
}

inline fn encodeOptEnum(comptime Int: type, v: anytype) Int {
    if (v) |e| return @as(Int, @intFromEnum(e)) + 1;
    return 0;
}

inline fn decodeOptEnum(comptime E: type, raw: anytype) ?E {
    if (raw == 0) return null;
    return @enumFromInt(raw - 1);
}

/// Compact 12-byte paint-only declaration stored inline inside `Element.payload`
/// when an element has no classes, or in `Document.paint_decl_pool` otherwise.
pub const CompactPaint = extern struct {
    color: u32 = 0,
    background: u32 = 0,
    flags: u32 = 0,

    pub const Flags = packed struct(u32) {
        has_color: bool = false,
        has_background: bool = false,
        bold: u2 = 0,
        italic: u2 = 0,
        underline: u2 = 0,
        strikethrough: u2 = 0,
        dim: u2 = 0,
        reverse: u2 = 0,
        underline_style: u3 = 0,
        background_pattern: u2 = 0,
        _pad: u13 = 0,
    };

    pub fn fromStyle(style: Style) CompactPaint {
        const flags = Flags{
            .has_color = style.color != null,
            .has_background = style.background != null,
            .bold = encodeOptBool(style.bold),
            .italic = encodeOptBool(style.italic),
            .underline = encodeOptBool(style.underline),
            .strikethrough = encodeOptBool(style.strikethrough),
            .dim = encodeOptBool(style.dim),
            .reverse = encodeOptBool(style.reverse),
            .underline_style = encodeOptEnum(u3, style.underline_style),
            .background_pattern = encodeOptEnum(u2, style.background_pattern),
        };
        return .{
            .color = if (style.color) |c| @bitCast(PackedColor.fromColor(c)) else 0,
            .background = if (style.background) |c| @bitCast(PackedColor.fromColor(c)) else 0,
            .flags = @bitCast(flags),
        };
    }

    pub fn toStyle(self: CompactPaint) Style {
        const flags: Flags = @bitCast(self.flags);
        return .{
            .color = if (flags.has_color) @as(PackedColor, @bitCast(self.color)).toColor() else null,
            .background = if (flags.has_background) @as(PackedColor, @bitCast(self.background)).toColor() else null,
            .background_pattern = decodeOptEnum(BackgroundPattern, flags.background_pattern),
            .bold = decodeOptBool(flags.bold),
            .italic = decodeOptBool(flags.italic),
            .underline = decodeOptBool(flags.underline),
            .underline_style = decodeOptEnum(UnderlineStyle, flags.underline_style),
            .strikethrough = decodeOptBool(flags.strikethrough),
            .dim = decodeOptBool(flags.dim),
            .reverse = decodeOptBool(flags.reverse),
        };
    }

    pub fn applyTo(self: CompactPaint, result: *ComputedStyle) void {
        if (self.flags == 0) return;
        const flags: Flags = @bitCast(self.flags);
        if (flags.has_color) result.color = @as(PackedColor, @bitCast(self.color)).toColor();
        if (flags.has_background) result.background = @as(PackedColor, @bitCast(self.background)).toColor();
        if (decodeOptEnum(BackgroundPattern, flags.background_pattern)) |v| result.paint_flags.background_pattern = v;
        if (flags.bold != 0) result.paint_flags.bold = flags.bold;
        if (flags.italic != 0) result.paint_flags.italic = flags.italic;
        if (flags.underline != 0) result.paint_flags.underline = flags.underline;
        if (flags.underline_style != 0) result.paint_flags.underline_style = flags.underline_style;
        if (flags.strikethrough != 0) result.paint_flags.strikethrough = flags.strikethrough;
        if (flags.dim != 0) result.paint_flags.dim = flags.dim;
        if (flags.reverse != 0) result.paint_flags.reverse = flags.reverse;
    }
};

/// Compact packed representation of a full `Style` declaration, used in
/// `Document.style_pool` and `css.StyleTable` instead of the unpacked
/// authoring struct.
pub const StoredStyle = struct {
    const DimTag = enum(u3) { unset = 0, auto = 1, cells = 2, percent = 3, px = 4 };
    const MarginTag = enum(u2) { unset = 0, auto = 1, cells = 2, px = 3 };
    const LineHeightTag = enum(u2) { unset = 0, normal = 1, multiplier = 2, px = 3 };

    const DimTags = packed struct(u32) {
        top: DimTag = .unset,
        right: DimTag = .unset,
        bottom: DimTag = .unset,
        left: DimTag = .unset,
        width: DimTag = .unset,
        height: DimTag = .unset,
        min_width: DimTag = .unset,
        max_width: DimTag = .unset,
        flex_basis: DimTag = .unset,
        _pad: u5 = 0,
    };

    const Tags = packed struct(u64) {
        margin_top: MarginTag = .unset,
        margin_right: MarginTag = .unset,
        margin_bottom: MarginTag = .unset,
        margin_left: MarginTag = .unset,
        has_margin: bool = false,
        has_padding: bool = false,
        has_border: bool = false,
        has_gap: bool = false,
        pad_top: bool = false,
        pad_right: bool = false,
        pad_bottom: bool = false,
        pad_left: bool = false,
        pad_unit: u2 = 0,
        bdr_top: bool = false,
        bdr_right: bool = false,
        bdr_bottom: bool = false,
        bdr_left: bool = false,
        bdr_unit: u2 = 0,
        gap_row: bool = false,
        gap_col: bool = false,
        gap_unit: u2 = 0,
        has_flex_grow: bool = false,
        has_flex_shrink: bool = false,
        has_order: bool = false,
        has_z_index: bool = false,
        has_translate_x: bool = false,
        has_translate_y: bool = false,
        has_color: bool = false,
        has_background: bool = false,
        has_border_color: bool = false,
        bold: u2 = 0,
        italic: u2 = 0,
        underline: u2 = 0,
        strikethrough: u2 = 0,
        dim: u2 = 0,
        reverse: u2 = 0,
        visibility: u2 = 0,
        background_pattern: u2 = 0,
        text_overflow: u2 = 0,
        has_font_family: bool = false,
        has_font_size: bool = false,
        has_font_weight: bool = false,
        has_opacity: bool = false,
        has_border_radius: bool = false,
        rad_tl: bool = false,
        rad_tr: bool = false,
        rad_br: bool = false,
        rad_bl: bool = false,
    };

    const Enums = packed struct(u64) {
        position: u3 = 0,
        border_style: u3 = 0,
        display: u4 = 0,
        overflow: u2 = 0,
        text_align: u2 = 0,
        white_space: u3 = 0,
        word_break: u3 = 0,
        overflow_wrap: u2 = 0,
        flex_direction: u3 = 0,
        flex_wrap: u2 = 0,
        justify_content: u3 = 0,
        align_items: u3 = 0,
        align_self: u3 = 0,
        align_content: u3 = 0,
        underline_style: u3 = 0,
        pointer: u5 = 0,
        pointer_events: u2 = 0,
        user_select: u2 = 0,
        font_style: u2 = 0,
        line_height: LineHeightTag = .unset,
        has_box_shadow: bool = false,
        _pad: u8 = 0,
    };

    // Dimension payloads: [top, right, bottom, left, width, height, min_width, max_width, flex_basis]
    dims: [9]f32 = @splat(0),
    margin: [4]f32 = @splat(0),
    padding: [4]f32 = @splat(0),
    border: [4]f32 = @splat(0),
    border_radius: [4]f32 = @splat(0),
    gap: [2]f32 = @splat(0),
    flex_grow: f32 = 0,
    flex_shrink: f32 = 0,
    order: i32 = 0,
    z_index: i32 = 0,
    translate_x: f32 = 0,
    translate_y: f32 = 0,
    font_size: f32 = 0,
    line_height_val: f32 = 0,
    opacity: f32 = 1.0,
    font_family: u16 = 0,
    font_weight: u16 = 400,
    color: PackedColor = .{},
    background: PackedColor = .{},
    border_color: PackedColor = .{},
    box_shadow: PackedShadow = .{},
    dim_tags: DimTags = .{},
    tags: Tags = .{},
    enums: Enums = .{},

    inline fn packDim(d: ?Dimension, out_val: *f32) DimTag {
        const value = d orelse return .unset;
        return switch (value) {
            .auto => .auto,
            .cells => |v| blk: {
                out_val.* = v;
                break :blk .cells;
            },
            .px => |v| blk: {
                out_val.* = v;
                break :blk .px;
            },
            .percent => |v| blk: {
                out_val.* = v;
                break :blk .percent;
            },
        };
    }

    inline fn unpackDim(tag: DimTag, val: f32) ?Dimension {
        return switch (tag) {
            .unset => null,
            .auto => .auto,
            .cells => .{ .cells = val },
            .px => .{ .px = val },
            .percent => .{ .percent = val },
        };
    }

    inline fn applyDim(tag: DimTag, val: f32, dims: *CompactDimensions, comptime slot: DimSlot) void {
        switch (tag) {
            .unset => {},
            .auto => dims.set(slot, .auto),
            .cells => dims.set(slot, .{ .cells = LayoutUnit.fromFloat(val) }),
            .px => dims.set(slot, .{ .px = LayoutUnit.fromFloat(val) }),
            .percent => dims.set(slot, .{ .percent = val }),
        }
    }

    inline fn packMargin(m: ?MarginEdge, out_val: *f32) MarginTag {
        const value = m orelse return .unset;
        return switch (value) {
            .auto => .auto,
            .cells => |v| blk: {
                out_val.* = v;
                break :blk .cells;
            },
            .px => |v| blk: {
                out_val.* = v;
                break :blk .px;
            },
        };
    }

    inline fn unpackMargin(tag: MarginTag, val: f32) ?MarginEdge {
        return switch (tag) {
            .unset => null,
            .auto => .auto,
            .cells => .{ .cells = val },
            .px => .{ .px = val },
        };
    }

    inline fn applyMargin(tag: MarginTag, val: f32, margin: *Margin, comptime side: Margin.Side, metrics: ViewportMetrics) void {
        const axis: Axis = switch (side) {
            .left, .right => .horizontal,
            .top, .bottom => .vertical,
        };
        switch (tag) {
            .unset => {},
            .auto => margin.setEdge(side, .auto),
            .cells => margin.setEdge(side, .{ .cells = metrics.resolveScalar(val, .cells, axis) }),
            .px => margin.setEdge(side, .{ .px = metrics.resolveScalar(val, .px, axis) }),
        }
    }

    pub fn fromStyle(style: Style) StoredStyle {
        var s = StoredStyle{};
        s.dim_tags.top = packDim(style.top, &s.dims[0]);
        s.dim_tags.right = packDim(style.right, &s.dims[1]);
        s.dim_tags.bottom = packDim(style.bottom, &s.dims[2]);
        s.dim_tags.left = packDim(style.left, &s.dims[3]);
        s.dim_tags.width = packDim(style.width, &s.dims[4]);
        s.dim_tags.height = packDim(style.height, &s.dims[5]);
        s.dim_tags.min_width = packDim(style.min_width, &s.dims[6]);
        s.dim_tags.max_width = packDim(style.max_width, &s.dims[7]);
        s.dim_tags.flex_basis = packDim(style.flex_basis, &s.dims[8]);

        if (style.margin) |m| {
            s.tags.has_margin = true;
            s.tags.margin_top = packMargin(m.top, &s.margin[0]);
            s.tags.margin_right = packMargin(m.right, &s.margin[1]);
            s.tags.margin_bottom = packMargin(m.bottom, &s.margin[2]);
            s.tags.margin_left = packMargin(m.left, &s.margin[3]);
        }
        if (style.padding) |p| {
            s.tags.has_padding = true;
            if (p.top) |v| { s.tags.pad_top = true; s.padding[0] = v; }
            if (p.right) |v| { s.tags.pad_right = true; s.padding[1] = v; }
            if (p.bottom) |v| { s.tags.pad_bottom = true; s.padding[2] = v; }
            if (p.left) |v| { s.tags.pad_left = true; s.padding[3] = v; }
            s.tags.pad_unit = encodeOptEnum(u2, p.unit);
        }
        if (style.border) |b| {
            s.tags.has_border = true;
            if (b.top) |v| { s.tags.bdr_top = true; s.border[0] = v; }
            if (b.right) |v| { s.tags.bdr_right = true; s.border[1] = v; }
            if (b.bottom) |v| { s.tags.bdr_bottom = true; s.border[2] = v; }
            if (b.left) |v| { s.tags.bdr_left = true; s.border[3] = v; }
            s.tags.bdr_unit = encodeOptEnum(u2, b.unit);
        }
        if (style.border_radius) |r| {
            s.tags.has_border_radius = true;
            if (r.top_left) |v| { s.tags.rad_tl = true; s.border_radius[0] = v; }
            if (r.top_right) |v| { s.tags.rad_tr = true; s.border_radius[1] = v; }
            if (r.bottom_right) |v| { s.tags.rad_br = true; s.border_radius[2] = v; }
            if (r.bottom_left) |v| { s.tags.rad_bl = true; s.border_radius[3] = v; }
        }
        if (style.gap) |g| {
            s.tags.has_gap = true;
            if (g.row) |v| { s.tags.gap_row = true; s.gap[0] = v; }
            if (g.column) |v| { s.tags.gap_col = true; s.gap[1] = v; }
            s.tags.gap_unit = encodeOptEnum(u2, g.unit);
        }

        if (style.flex_grow) |v| { s.tags.has_flex_grow = true; s.flex_grow = v; }
        if (style.flex_shrink) |v| { s.tags.has_flex_shrink = true; s.flex_shrink = v; }
        if (style.order) |v| { s.tags.has_order = true; s.order = v; }
        if (style.z_index) |v| { s.tags.has_z_index = true; s.z_index = v; }
        if (style.translate_x) |v| { s.tags.has_translate_x = true; s.translate_x = v; }
        if (style.translate_y) |v| { s.tags.has_translate_y = true; s.translate_y = v; }
        if (style.font_family) |v| { s.tags.has_font_family = true; s.font_family = @intFromEnum(v); }
        if (style.font_size) |v| { s.tags.has_font_size = true; s.font_size = v; }
        if (style.font_weight) |v| { s.tags.has_font_weight = true; s.font_weight = @intFromEnum(v); }
        if (style.opacity) |v| { s.tags.has_opacity = true; s.opacity = v; }

        if (style.color) |c| { s.tags.has_color = true; s.color = PackedColor.fromColor(c); }
        if (style.background) |c| { s.tags.has_background = true; s.background = PackedColor.fromColor(c); }
        if (style.border_color) |c| { s.tags.has_border_color = true; s.border_color = PackedColor.fromColor(c); }
        if (style.box_shadow) |sh| s.box_shadow = PackedShadow.fromShadow(sh);

        s.tags.bold = encodeOptBool(style.bold);
        s.tags.italic = encodeOptBool(style.italic);
        s.tags.underline = encodeOptBool(style.underline);
        s.tags.strikethrough = encodeOptBool(style.strikethrough);
        s.tags.dim = encodeOptBool(style.dim);
        s.tags.reverse = encodeOptBool(style.reverse);
        s.tags.visibility = encodeOptEnum(u2, style.visibility);
        s.tags.background_pattern = encodeOptEnum(u2, style.background_pattern);
        s.tags.text_overflow = encodeOptEnum(u2, style.text_overflow);

        var lh_tag: LineHeightTag = .unset;
        if (style.line_height) |lh| switch (lh) {
            .normal => lh_tag = .normal,
            .multiplier => |v| { lh_tag = .multiplier; s.line_height_val = v; },
            .px => |v| { lh_tag = .px; s.line_height_val = v; },
        };

        s.enums = .{
            .position = encodeOptEnum(u3, style.position),
            .border_style = encodeOptEnum(u3, style.border_style),
            .display = encodeOptEnum(u4, style.display),
            .overflow = encodeOptEnum(u2, style.overflow),
            .text_align = encodeOptEnum(u2, style.text_align),
            .white_space = encodeOptEnum(u3, style.white_space),
            .word_break = encodeOptEnum(u3, style.word_break),
            .overflow_wrap = encodeOptEnum(u2, style.overflow_wrap),
            .flex_direction = encodeOptEnum(u3, style.flex_direction),
            .flex_wrap = encodeOptEnum(u2, style.flex_wrap),
            .justify_content = encodeOptEnum(u3, style.justify_content),
            .align_items = encodeOptEnum(u3, style.align_items),
            .align_self = encodeOptEnum(u3, style.align_self),
            .align_content = encodeOptEnum(u3, style.align_content),
            .underline_style = encodeOptEnum(u3, style.underline_style),
            .pointer = encodeOptEnum(u5, style.pointer),
            .pointer_events = encodeOptEnum(u2, style.pointer_events),
            .user_select = encodeOptEnum(u2, style.user_select),
            .font_style = encodeOptEnum(u2, style.font_style),
            .line_height = lh_tag,
            .has_box_shadow = style.box_shadow != null,
        };
        return s;
    }

    pub fn toStyle(self: *const StoredStyle) Style {
        return .{
            .position = decodeOptEnum(Position, self.enums.position),
            .top = unpackDim(self.dim_tags.top, self.dims[0]),
            .right = unpackDim(self.dim_tags.right, self.dims[1]),
            .bottom = unpackDim(self.dim_tags.bottom, self.dims[2]),
            .left = unpackDim(self.dim_tags.left, self.dims[3]),
            .width = unpackDim(self.dim_tags.width, self.dims[4]),
            .height = unpackDim(self.dim_tags.height, self.dims[5]),
            .min_width = unpackDim(self.dim_tags.min_width, self.dims[6]),
            .max_width = unpackDim(self.dim_tags.max_width, self.dims[7]),
            .margin = if (self.tags.has_margin) .{
                .top = unpackMargin(self.tags.margin_top, self.margin[0]),
                .right = unpackMargin(self.tags.margin_right, self.margin[1]),
                .bottom = unpackMargin(self.tags.margin_bottom, self.margin[2]),
                .left = unpackMargin(self.tags.margin_left, self.margin[3]),
            } else null,
            .padding = if (self.tags.has_padding) .{
                .top = if (self.tags.pad_top) self.padding[0] else null,
                .right = if (self.tags.pad_right) self.padding[1] else null,
                .bottom = if (self.tags.pad_bottom) self.padding[2] else null,
                .left = if (self.tags.pad_left) self.padding[3] else null,
                .unit = decodeOptEnum(LengthUnit, self.tags.pad_unit),
            } else null,
            .border = if (self.tags.has_border) .{
                .top = if (self.tags.bdr_top) self.border[0] else null,
                .right = if (self.tags.bdr_right) self.border[1] else null,
                .bottom = if (self.tags.bdr_bottom) self.border[2] else null,
                .left = if (self.tags.bdr_left) self.border[3] else null,
                .unit = decodeOptEnum(LengthUnit, self.tags.bdr_unit),
            } else null,
            .border_style = decodeOptEnum(BorderStyle, self.enums.border_style),
            .border_color = if (self.tags.has_border_color) self.border_color.toColor() else null,
            .border_radius = if (self.tags.has_border_radius) .{
                .top_left = if (self.tags.rad_tl) self.border_radius[0] else null,
                .top_right = if (self.tags.rad_tr) self.border_radius[1] else null,
                .bottom_right = if (self.tags.rad_br) self.border_radius[2] else null,
                .bottom_left = if (self.tags.rad_bl) self.border_radius[3] else null,
            } else null,
            .display = decodeOptEnum(Display, self.enums.display),
            .overflow = decodeOptEnum(Overflow, self.enums.overflow),
            .text_overflow = decodeOptEnum(TextOverflow, self.tags.text_overflow),
            .text_align = decodeOptEnum(TextAlign, self.enums.text_align),
            .visibility = decodeOptEnum(Visibility, self.tags.visibility),
            .white_space = decodeOptEnum(WhiteSpace, self.enums.white_space),
            .word_break = decodeOptEnum(WordBreak, self.enums.word_break),
            .overflow_wrap = decodeOptEnum(OverflowWrap, self.enums.overflow_wrap),
            .font_family = if (self.tags.has_font_family) @enumFromInt(self.font_family) else null,
            .font_size = if (self.tags.has_font_size) self.font_size else null,
            .font_weight = if (self.tags.has_font_weight) @enumFromInt(self.font_weight) else null,
            .font_style = decodeOptEnum(FontStyle, self.enums.font_style),
            .line_height = switch (self.enums.line_height) {
                .unset => null,
                .normal => .normal,
                .multiplier => .{ .multiplier = self.line_height_val },
                .px => .{ .px = self.line_height_val },
            },
            .flex_direction = decodeOptEnum(FlexDirection, self.enums.flex_direction),
            .flex_wrap = decodeOptEnum(FlexWrap, self.enums.flex_wrap),
            .justify_content = decodeOptEnum(JustifyContent, self.enums.justify_content),
            .align_items = decodeOptEnum(AlignItems, self.enums.align_items),
            .align_self = decodeOptEnum(AlignSelf, self.enums.align_self),
            .align_content = decodeOptEnum(AlignContent, self.enums.align_content),
            .flex_grow = if (self.tags.has_flex_grow) self.flex_grow else null,
            .flex_shrink = if (self.tags.has_flex_shrink) self.flex_shrink else null,
            .flex_basis = unpackDim(self.dim_tags.flex_basis, self.dims[8]),
            .order = if (self.tags.has_order) self.order else null,
            .gap = if (self.tags.has_gap) .{
                .row = if (self.tags.gap_row) self.gap[0] else null,
                .column = if (self.tags.gap_col) self.gap[1] else null,
                .unit = decodeOptEnum(LengthUnit, self.tags.gap_unit),
            } else null,
            .color = if (self.tags.has_color) self.color.toColor() else null,
            .background = if (self.tags.has_background) self.background.toColor() else null,
            .background_pattern = decodeOptEnum(BackgroundPattern, self.tags.background_pattern),
            .bold = decodeOptBool(self.tags.bold),
            .italic = decodeOptBool(self.tags.italic),
            .underline = decodeOptBool(self.tags.underline),
            .underline_style = decodeOptEnum(UnderlineStyle, self.enums.underline_style),
            .strikethrough = decodeOptBool(self.tags.strikethrough),
            .dim = decodeOptBool(self.tags.dim),
            .reverse = decodeOptBool(self.tags.reverse),
            .pointer = decodeOptEnum(Pointer, self.enums.pointer),
            .pointer_events = decodeOptEnum(PointerEvents, self.enums.pointer_events),
            .user_select = decodeOptEnum(UserSelect, self.enums.user_select),
            .z_index = if (self.tags.has_z_index) self.z_index else null,
            .translate_x = if (self.tags.has_translate_x) self.translate_x else null,
            .translate_y = if (self.tags.has_translate_y) self.translate_y else null,
            .opacity = if (self.tags.has_opacity) self.opacity else null,
            .box_shadow = if (self.enums.has_box_shadow) self.box_shadow.toShadow() else null,
        };
    }

    pub inline fn declaredDisplay(self: *const StoredStyle) ?Display {
        return decodeOptEnum(Display, self.enums.display);
    }

    pub inline fn declaredVisibility(self: *const StoredStyle) ?Visibility {
        return decodeOptEnum(Visibility, self.tags.visibility);
    }

    pub inline fn declaredUserSelect(self: *const StoredStyle) ?UserSelect {
        return decodeOptEnum(UserSelect, self.enums.user_select);
    }

    pub fn applyToMasked(self: *const StoredStyle, mask: StyleMask, result: *ComputedStyle) void {
        self.applyToMaskedWithMetrics(mask, result, .{});
    }

    pub fn applyToMaskedWithMetrics(self: *const StoredStyle, mask: StyleMask, result: *ComputedStyle, metrics: ViewportMetrics) void {
        if (mask.isEmpty()) return;
        if (mask.position) {
            if (decodeOptEnum(Position, self.enums.position)) |v| result.position = v;
            applyDim(self.dim_tags.top, self.dims[0], &result.dims, .top);
            applyDim(self.dim_tags.right, self.dims[1], &result.dims, .right);
            applyDim(self.dim_tags.bottom, self.dims[2], &result.dims, .bottom);
            applyDim(self.dim_tags.left, self.dims[3], &result.dims, .left);
        }
        if (mask.size) {
            applyDim(self.dim_tags.width, self.dims[4], &result.dims, .width);
            applyDim(self.dim_tags.height, self.dims[5], &result.dims, .height);
            applyDim(self.dim_tags.min_width, self.dims[6], &result.dims, .min_width);
            applyDim(self.dim_tags.max_width, self.dims[7], &result.dims, .max_width);
        }
        if (mask.edges) {
            if (self.tags.has_margin) {
                applyMargin(self.tags.margin_top, self.margin[0], &result.margin, .top, metrics);
                applyMargin(self.tags.margin_right, self.margin[1], &result.margin, .right, metrics);
                applyMargin(self.tags.margin_bottom, self.margin[2], &result.margin, .bottom, metrics);
                applyMargin(self.tags.margin_left, self.margin[3], &result.margin, .left, metrics);
            }
            if (self.tags.has_padding) {
                const unit = decodeOptEnum(LengthUnit, self.tags.pad_unit) orelse .cells;
                if (self.tags.pad_top) result.padding.top = metrics.resolveScalar(self.padding[0], unit, .vertical);
                if (self.tags.pad_right) result.padding.right = metrics.resolveScalar(self.padding[1], unit, .horizontal);
                if (self.tags.pad_bottom) result.padding.bottom = metrics.resolveScalar(self.padding[2], unit, .vertical);
                if (self.tags.pad_left) result.padding.left = metrics.resolveScalar(self.padding[3], unit, .horizontal);
            }
            if (self.tags.has_border) {
                const unit = decodeOptEnum(LengthUnit, self.tags.bdr_unit) orelse .cells;
                if (self.tags.bdr_top) result.border.top = metrics.resolveBorderScalar(self.border[0], unit, .vertical);
                if (self.tags.bdr_right) result.border.right = metrics.resolveBorderScalar(self.border[1], unit, .horizontal);
                if (self.tags.bdr_bottom) result.border.bottom = metrics.resolveBorderScalar(self.border[2], unit, .vertical);
                if (self.tags.bdr_left) result.border.left = metrics.resolveBorderScalar(self.border[3], unit, .horizontal);
            }
            if (decodeOptEnum(BorderStyle, self.enums.border_style)) |v| result.border_style = v;
            if (self.tags.has_border_color) result.border_color = self.border_color.toColor();
            if (self.tags.has_border_radius) {
                if (self.tags.rad_tl) result.border_radius.top_left = self.border_radius[0];
                if (self.tags.rad_tr) result.border_radius.top_right = self.border_radius[1];
                if (self.tags.rad_br) result.border_radius.bottom_right = self.border_radius[2];
                if (self.tags.rad_bl) result.border_radius.bottom_left = self.border_radius[3];
            }
        }
        if (mask.display) {
            if (decodeOptEnum(Display, self.enums.display)) |v| result.display = v;
            if (decodeOptEnum(Overflow, self.enums.overflow)) |v| result.overflow = v;
            if (decodeOptEnum(TextOverflow, self.tags.text_overflow)) |v| result.text_overflow = v;
            if (decodeOptEnum(TextAlign, self.enums.text_align)) |v| result.text_align = v;
            if (decodeOptEnum(Visibility, self.tags.visibility)) |v| result.visibility = v;
        }
        if (mask.text_flow) {
            if (decodeOptEnum(WhiteSpace, self.enums.white_space)) |v| result.white_space = v;
            if (decodeOptEnum(WordBreak, self.enums.word_break)) |v| result.word_break = v;
            if (decodeOptEnum(OverflowWrap, self.enums.overflow_wrap)) |v| result.overflow_wrap = v;
            if (self.tags.has_font_family) result.font_family = @enumFromInt(self.font_family);
            if (self.tags.has_font_size) result.font_size = self.font_size;
            if (self.tags.has_font_weight) result.font_weight = @enumFromInt(self.font_weight);
            if (decodeOptEnum(FontStyle, self.enums.font_style)) |v| result.font_style = v;
            switch (self.enums.line_height) {
                .unset => {},
                .normal => result.line_height = .normal,
                .multiplier => result.line_height = .{ .multiplier = self.line_height_val },
                .px => result.line_height = .{ .px = self.line_height_val },
            }
        }
        if (mask.flex) {
            if (decodeOptEnum(FlexDirection, self.enums.flex_direction)) |v| result.flex_direction = v;
            if (decodeOptEnum(FlexWrap, self.enums.flex_wrap)) |v| result.flex_wrap = v;
            if (decodeOptEnum(JustifyContent, self.enums.justify_content)) |v| result.justify_content = v;
            if (decodeOptEnum(AlignItems, self.enums.align_items)) |v| result.align_items = v;
            if (decodeOptEnum(AlignSelf, self.enums.align_self)) |v| result.align_self = v;
            if (decodeOptEnum(AlignContent, self.enums.align_content)) |v| result.align_content = v;
            if (self.tags.has_flex_grow) result.flex_grow = self.flex_grow;
            if (self.tags.has_flex_shrink) result.flex_shrink = self.flex_shrink;
            applyDim(self.dim_tags.flex_basis, self.dims[8], &result.dims, .flex_basis);
            if (self.tags.has_order) result.order = self.order;
            if (self.tags.has_gap) {
                const unit = decodeOptEnum(LengthUnit, self.tags.gap_unit) orelse .cells;
                if (self.tags.gap_row) result.gap.row = metrics.resolveScalar(self.gap[0], unit, .vertical);
                if (self.tags.gap_col) result.gap.column = metrics.resolveScalar(self.gap[1], unit, .horizontal);
            }
        }
        if (mask.paint) {
            if (self.tags.has_color) result.color = self.color.toColor();
            if (self.tags.has_background) result.background = self.background.toColor();
            if (decodeOptEnum(BackgroundPattern, self.tags.background_pattern)) |v| result.paint_flags.background_pattern = v;
            if (self.tags.bold != 0) result.paint_flags.bold = self.tags.bold;
            if (self.tags.italic != 0) result.paint_flags.italic = self.tags.italic;
            if (self.tags.underline != 0) result.paint_flags.underline = self.tags.underline;
            if (self.enums.underline_style != 0) result.paint_flags.underline_style = self.enums.underline_style;
            if (self.tags.strikethrough != 0) result.paint_flags.strikethrough = self.tags.strikethrough;
            if (self.tags.dim != 0) result.paint_flags.dim = self.tags.dim;
            if (self.tags.reverse != 0) result.paint_flags.reverse = self.tags.reverse;
        }
        if (mask.other) {
            if (decodeOptEnum(Pointer, self.enums.pointer)) |v| result.pointer = v;
            if (decodeOptEnum(PointerEvents, self.enums.pointer_events)) |v| result.pointer_events = v;
            if (decodeOptEnum(UserSelect, self.enums.user_select)) |v| result.user_select = v;
            if (self.tags.has_z_index) result.z_index = self.z_index;
            if (self.tags.has_translate_x) result.translate_x = metrics.resolveScalar(self.translate_x, .cells, .horizontal);
            if (self.tags.has_translate_y) result.translate_y = metrics.resolveScalar(self.translate_y, .cells, .vertical);
            if (self.tags.has_opacity) result.opacity = self.opacity;
            if (self.enums.has_box_shadow) result.box_shadow = self.box_shadow;
        }
    }
};

/// An authored style declaration. Unset fields are not specified; class
/// declarations merge in order, then the inline `Element` declaration wins.
pub const UserSelect = enum { none, text };
/// A non-inherited, single-cell tile painted in the element's current color.
pub const BackgroundPattern = enum(u1) { none, diagonal };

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
    border_radius: ?CornerRadiiDecl = null,

    display: ?Display = null,
    overflow: ?Overflow = null,
    text_overflow: ?TextOverflow = null,
    text_align: ?TextAlign = null,
    visibility: ?Visibility = null,

    white_space: ?WhiteSpace = null,
    word_break: ?WordBreak = null,
    overflow_wrap: ?OverflowWrap = null,

    font_family: ?FontFamilyId = null,
    font_size: ?f32 = null,
    font_weight: ?FontWeight = null,
    font_style: ?FontStyle = null,
    line_height: ?LineHeight = null,

    flex_direction: ?FlexDirection = null,
    flex_wrap: ?FlexWrap = null,
    justify_content: ?JustifyContent = null,
    align_items: ?AlignItems = null,
    align_self: ?AlignSelf = null,
    align_content: ?AlignContent = null,
    flex_grow: ?f32 = null,
    flex_shrink: ?f32 = null,
    flex_basis: ?Dimension = null,
    order: ?i32 = null,
    gap: ?GapDecl = null,

    color: ?Color = null,
    background: ?Color = null,
    background_pattern: ?BackgroundPattern = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    underline_style: ?UnderlineStyle = null,
    strikethrough: ?bool = null,
    dim: ?bool = null,
    reverse: ?bool = null,
    pointer: ?Pointer = null,
    pointer_events: ?PointerEvents = null,
    user_select: ?UserSelect = null,

    z_index: ?i32 = null,
    translate_x: ?f32 = null,
    translate_y: ?f32 = null,
    opacity: ?f32 = null,
    box_shadow: ?BoxShadow = null,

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
        self.applyToMasked(@bitCast(@as(u8, 0xff)), result);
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
        self.applyToMaskedWithMetrics(mask, result, .{});
    }

    pub fn applyToMaskedWithMetrics(self: *const Style, mask: StyleMask, result: *ComputedStyle, metrics: ViewportMetrics) void {
        if (mask.isEmpty()) return;
        if (mask.position) {
            if (self.position) |v| result.position = v;
            if (self.top) |v| result.dims.set(.top, ComputedDimension.fromDecl(v));
            if (self.right) |v| result.dims.set(.right, ComputedDimension.fromDecl(v));
            if (self.bottom) |v| result.dims.set(.bottom, ComputedDimension.fromDecl(v));
            if (self.left) |v| result.dims.set(.left, ComputedDimension.fromDecl(v));
        }
        if (mask.size) {
            if (self.width) |v| result.dims.set(.width, ComputedDimension.fromDecl(v));
            if (self.height) |v| result.dims.set(.height, ComputedDimension.fromDecl(v));
            if (self.min_width) |v| result.dims.set(.min_width, ComputedDimension.fromDecl(v));
            if (self.max_width) |v| result.dims.set(.max_width, ComputedDimension.fromDecl(v));
        }
        if (mask.edges) {
            if (self.margin) |decl| {
                if (decl.top) |v| result.margin.setDeclWithMetrics(.top, v, metrics);
                if (decl.right) |v| result.margin.setDeclWithMetrics(.right, v, metrics);
                if (decl.bottom) |v| result.margin.setDeclWithMetrics(.bottom, v, metrics);
                if (decl.left) |v| result.margin.setDeclWithMetrics(.left, v, metrics);
            }
            if (self.padding) |decl| {
                const unit = decl.unit orelse .cells;
                if (decl.top) |v| result.padding.top = metrics.resolveScalar(v, unit, .vertical);
                if (decl.right) |v| result.padding.right = metrics.resolveScalar(v, unit, .horizontal);
                if (decl.bottom) |v| result.padding.bottom = metrics.resolveScalar(v, unit, .vertical);
                if (decl.left) |v| result.padding.left = metrics.resolveScalar(v, unit, .horizontal);
            }
            if (self.border) |decl| {
                const unit = decl.unit orelse .cells;
                if (decl.top) |v| result.border.top = metrics.resolveBorderScalar(v, unit, .vertical);
                if (decl.right) |v| result.border.right = metrics.resolveBorderScalar(v, unit, .horizontal);
                if (decl.bottom) |v| result.border.bottom = metrics.resolveBorderScalar(v, unit, .vertical);
                if (decl.left) |v| result.border.left = metrics.resolveBorderScalar(v, unit, .horizontal);
            }
            if (self.border_style) |v| result.border_style = v;
            if (self.border_color) |v| result.border_color = v;
            if (self.border_radius) |decl| {
                if (decl.top_left) |v| result.border_radius.top_left = v;
                if (decl.top_right) |v| result.border_radius.top_right = v;
                if (decl.bottom_right) |v| result.border_radius.bottom_right = v;
                if (decl.bottom_left) |v| result.border_radius.bottom_left = v;
            }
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
            if (self.font_family) |v| result.font_family = v;
            if (self.font_size) |v| result.font_size = v;
            if (self.font_weight) |v| result.font_weight = v;
            if (self.font_style) |v| result.font_style = v;
            if (self.line_height) |v| result.line_height = v;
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
            if (self.flex_basis) |v| result.dims.set(.flex_basis, ComputedDimension.fromDecl(v));
            if (self.order) |v| result.order = v;
            if (self.gap) |decl| {
                const unit = decl.unit orelse .cells;
                if (decl.row) |v| result.gap.row = metrics.resolveScalar(v, unit, .vertical);
                if (decl.column) |v| result.gap.column = metrics.resolveScalar(v, unit, .horizontal);
            }
        }
        if (mask.paint) {
            if (self.color) |v| result.color = v;
            if (self.background) |v| result.background = v;
            if (self.background_pattern) |v| result.paint_flags.background_pattern = v;
            if (self.bold) |v| result.setBold(v);
            if (self.italic) |v| result.setItalic(v);
            if (self.underline) |v| result.setUnderline(v);
            if (self.underline_style) |v| result.setUnderlineStyle(v);
            if (self.strikethrough) |v| result.setStrikethrough(v);
            if (self.dim) |v| result.setDimFlag(v);
            if (self.reverse) |v| result.setReverse(v);
        }
        if (mask.other) {
            if (self.pointer) |v| result.pointer = v;
            if (self.pointer_events) |v| result.pointer_events = v;
            if (self.user_select) |v| result.user_select = v;
            if (self.z_index) |v| result.z_index = v;
            if (self.translate_x) |v| result.translate_x = metrics.resolveScalar(v, .cells, .horizontal);
            if (self.translate_y) |v| result.translate_y = metrics.resolveScalar(v, .cells, .vertical);
            if (self.opacity) |v| result.opacity = v;
            if (self.box_shadow) |v| result.box_shadow = PackedShadow.fromShadow(v);
        }
    }

    fn fieldGroupName(comptime name: []const u8) std.meta.FieldEnum(StyleMask) {
        if (comptime inList(name, &.{ "position", "top", "right", "bottom", "left" })) return .position;
        if (comptime inList(name, &.{ "width", "height", "min_width", "max_width" })) return .size;
        if (comptime inList(name, &.{ "margin", "padding", "border", "border_style", "border_color", "border_radius" })) return .edges;
        if (comptime inList(name, &.{ "display", "overflow", "text_overflow", "text_align", "visibility" })) return .display;
        if (comptime inList(name, &.{ "white_space", "word_break", "overflow_wrap", "font_family", "font_size", "font_weight", "font_style", "line_height" })) return .text_flow;
        if (comptime inList(name, &.{ "flex_direction", "flex_wrap", "justify_content", "align_items", "align_self", "align_content", "flex_grow", "flex_shrink", "flex_basis", "order", "gap" })) return .flex;
        if (comptime inList(name, &.{ "color", "background", "background_pattern", "bold", "italic", "underline", "underline_style", "strikethrough", "dim", "reverse" })) return .paint;
        if (comptime inList(name, &.{ "pointer", "pointer_events", "user_select", "z_index", "translate_x", "translate_y", "opacity", "box_shadow" })) return .other;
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
    dims: CompactDimensions = .{},

    margin: Margin = .{},
    padding: Edges = .{},
    border: Edges = .{},
    border_style: BorderStyle = .single,
    border_color: ?Color = null,
    border_radius: CornerRadii = .{},

    display: Display = .block,
    overflow: Overflow = .visible,
    text_overflow: TextOverflow = .clip,
    text_align: TextAlign = .left,
    visibility: Visibility = .visible,

    white_space: WhiteSpace = .normal,
    word_break: WordBreak = .normal,
    overflow_wrap: OverflowWrap = .normal,

    font_family: FontFamilyId = .system_ui,
    font_size: f32 = 13.0,
    font_weight: FontWeight = .normal,
    font_style: FontStyle = .normal,
    line_height: LineHeight = .normal,

    flex_direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .nowrap,
    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    order: i32 = 0,
    gap: Gap = .{},

    color: ?Color = null,
    background: ?Color = null,
    paint_flags: PaintFlags = .{},

    pointer: Pointer = .default,
    pointer_events: PointerEvents = .auto,
    /// Terminal default: selection is opt-in. Unset descendants follow
    /// the parent used value; explicit none opts a subtree out.
    user_select: UserSelect = .none,

    z_index: i32 = 0,
    translate_x: LayoutUnit = LayoutUnit.zero,
    translate_y: LayoutUnit = LayoutUnit.zero,
    opacity: f32 = 1.0,
    box_shadow: PackedShadow = .{},

    pub inline fn boxShadow(self: ComputedStyle) ?BoxShadow {
        return if (self.box_shadow.isVisible()) self.box_shadow.toShadow() else null;
    }

    pub inline fn dim(self: ComputedStyle, comptime slot: DimSlot) ComputedDimension {
        return self.dims.get(slot);
    }

    pub inline fn setDim(self: *ComputedStyle, comptime slot: DimSlot, value: ComputedDimension) void {
        self.dims.set(slot, value);
    }

    pub inline fn top(self: ComputedStyle) ComputedDimension { return self.dims.get(.top); }
    pub inline fn right(self: ComputedStyle) ComputedDimension { return self.dims.get(.right); }
    pub inline fn bottom(self: ComputedStyle) ComputedDimension { return self.dims.get(.bottom); }
    pub inline fn left(self: ComputedStyle) ComputedDimension { return self.dims.get(.left); }
    pub inline fn width(self: ComputedStyle) ComputedDimension { return self.dims.get(.width); }
    pub inline fn height(self: ComputedStyle) ComputedDimension { return self.dims.get(.height); }
    pub inline fn minWidth(self: ComputedStyle) ComputedDimension { return self.dims.get(.min_width); }
    pub inline fn maxWidth(self: ComputedStyle) ComputedDimension { return self.dims.get(.max_width); }
    pub inline fn flexBasis(self: ComputedStyle) ComputedDimension { return self.dims.get(.flex_basis); }

    pub inline fn bold(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.bold); }
    pub inline fn italic(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.italic); }
    pub inline fn underline(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.underline); }
    pub inline fn underlineStyle(self: ComputedStyle) ?UnderlineStyle { return decodeOptEnum(UnderlineStyle, self.paint_flags.underline_style); }
    pub inline fn strikethrough(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.strikethrough); }
    pub inline fn isDim(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.dim); }
    pub inline fn reverse(self: ComputedStyle) ?bool { return decodeOptBool(self.paint_flags.reverse); }
    pub inline fn backgroundPattern(self: ComputedStyle) BackgroundPattern { return self.paint_flags.background_pattern; }

    pub inline fn setBold(self: *ComputedStyle, v: ?bool) void { self.paint_flags.bold = encodeOptBool(v); }
    pub inline fn setItalic(self: *ComputedStyle, v: ?bool) void { self.paint_flags.italic = encodeOptBool(v); }
    pub inline fn setUnderline(self: *ComputedStyle, v: ?bool) void { self.paint_flags.underline = encodeOptBool(v); }
    pub inline fn setUnderlineStyle(self: *ComputedStyle, v: ?UnderlineStyle) void { self.paint_flags.underline_style = encodeOptEnum(u3, v); }
    pub inline fn setStrikethrough(self: *ComputedStyle, v: ?bool) void { self.paint_flags.strikethrough = encodeOptBool(v); }
    pub inline fn setDimFlag(self: *ComputedStyle, v: ?bool) void { self.paint_flags.dim = encodeOptBool(v); }
    pub inline fn setReverse(self: *ComputedStyle, v: ?bool) void { self.paint_flags.reverse = encodeOptBool(v); }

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
        result.font_family = parent.font_family;
        result.font_size = parent.font_size;
        result.font_weight = parent.font_weight;
        result.font_style = parent.font_style;
        result.line_height = parent.line_height;
        result.pointer = parent.pointer;
        result.pointer_events = parent.pointer_events;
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
    /// Independent underline color (SGR 58); null lets the terminal use the
    /// cell foreground.
    underline_color: ?Color = null,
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
    if (!computed.paint_flags.isEmpty()) {
        if (computed.bold()) |value| result.bold = value;
        if (computed.italic()) |value| result.italic = value;
        if (computed.underline()) |value| result.underline = value;
        if (computed.underlineStyle()) |value| result.underline_style = value;
        if (computed.strikethrough()) |value| result.strikethrough = value;
        if (computed.isDim()) |value| result.dim = value;
        if (computed.reverse()) |value| result.reverse = value;
    }
    return result;
}

pub fn borderWidths(style: ComputedStyle) Edges {
    return borderWidthsPtr(&style);
}

pub fn borderWidthsPtr(style: *const ComputedStyle) Edges {
    if (style.border_style == .none) return .{};
    return style.border.nonNegative();
}

/// A rectangle in signed Q25.6 layout units.
pub const Rect = struct {
    x: LayoutUnit = LayoutUnit.zero,
    y: LayoutUnit = LayoutUnit.zero,
    w: LayoutUnit = LayoutUnit.zero,
    h: LayoutUnit = LayoutUnit.zero,

    /// Quantize edges rather than independent extents, preserving shared
    /// boundaries between neighboring boxes.
    pub fn fromFloats(x: f64, y: f64, w: f64, h: f64) Rect {
        const fixed_x = LayoutUnit.fromFloat(x);
        const fixed_y = LayoutUnit.fromFloat(y);
        return .{
            .x = fixed_x,
            .y = fixed_y,
            .w = LayoutUnit.fromFloat(x + w).sub(fixed_x),
            .h = LayoutUnit.fromFloat(y + h).sub(fixed_y),
        };
    }

    pub fn floatX(self: Rect) f64 {
        return self.x.toFloat();
    }
    pub fn floatY(self: Rect) f64 {
        return self.y.toFloat();
    }
    pub fn floatW(self: Rect) f64 {
        return self.w.toFloat();
    }
    pub fn floatH(self: Rect) f64 {
        return self.h.toFloat();
    }
    pub fn floatRight(self: Rect) f64 {
        return self.right().toFloat();
    }
    pub fn floatBottom(self: Rect) f64 {
        return self.bottom().toFloat();
    }

    pub fn right(self: Rect) LayoutUnit {
        return self.x.add(self.w);
    }

    pub fn bottom(self: Rect) LayoutUnit {
        return self.y.add(self.h);
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w.raw <= 0 or self.h.raw <= 0;
    }

    pub fn inset(self: Rect, edges: Edges) Rect {
        const left = edges.left;
        const right_edge = edges.right;
        const top = edges.top;
        const bottom_edge = edges.bottom;
        return .{
            .x = self.x.add(left),
            .y = self.y.add(top),
            .w = self.w.sub(left).sub(right_edge).max(LayoutUnit.zero),
            .h = self.h.sub(top).sub(bottom_edge).max(LayoutUnit.zero),
        };
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x = a.x.max(b.x);
        const y = a.y.max(b.y);
        return .{
            .x = x,
            .y = y,
            .w = a.right().min(b.right()).sub(x).max(LayoutUnit.zero),
            .h = a.bottom().min(b.bottom()).sub(y).max(LayoutUnit.zero),
        };
    }

    pub fn unite(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        const x = a.x.min(b.x);
        const y = a.y.min(b.y);
        return .{
            .x = x,
            .y = y,
            .w = a.right().max(b.right()).sub(x),
            .h = a.bottom().max(b.bottom()).sub(y),
        };
    }
};
