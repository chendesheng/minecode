//! Backend-neutral text metrics, shaping, and caret hit-testing contract.
//!
//! Layout (`layout.zig`, `text_layout.zig`, `table.zig`) and selection
//! (`dom/selection.zig`) query this interface instead of assuming monospace
//! terminal cells. The TUI backend supplies `CellShaper` (`cell_shaper.zig`)
//! with `is_cell_based = true` so whole-cell fast paths remain allocation-free;
//! GUI backends supply native shapers (CoreText on macOS, HarfBuzz on Linux,
//! DirectWrite on Windows, or the deterministic headless shaper in tests).

const std = @import("std");
const Allocator = std.mem.Allocator;
const style_mod = @import("../style/style.zig");

const Unit = style_mod.LayoutUnit;

pub const no_shaped_run: u32 = std.math.maxInt(u32);

/// Resolved typography key passed to a `TextEngine`.
pub const FontDesc = struct {
    family: style_mod.FontFamilyId = .system_ui,
    size_px: f32 = 13.0,
    weight: style_mod.FontWeight = .normal,
    italic: bool = false,
    line_height: style_mod.LineHeight = .normal,

    pub fn fromComputed(computed: *const style_mod.ComputedStyle) FontDesc {
        const is_bold = computed.bold() orelse false;
        const is_italic = computed.italic() orelse false;
        const weight = if (is_bold and @intFromEnum(computed.font_weight) < @intFromEnum(style_mod.FontWeight.bold))
            style_mod.FontWeight.bold
        else
            computed.font_weight;
        return .{
            .family = computed.font_family,
            .size_px = computed.font_size,
            .weight = weight,
            .italic = is_italic or computed.font_style != .normal,
            .line_height = computed.line_height,
        };
    }

    pub fn eql(a: FontDesc, b: FontDesc) bool {
        return a.family == b.family and
            a.size_px == b.size_px and
            a.weight == b.weight and
            a.italic == b.italic and
            std.meta.eql(a.line_height, b.line_height);
    }
};

/// Vertical typographic metrics in logical layout units.
pub const LineMetrics = struct {
    ascent: Unit = Unit.one,
    descent: Unit = Unit.zero,
    leading: Unit = Unit.zero,
    line_height: Unit = Unit.one,

    pub const cell: LineMetrics = .{
        .ascent = Unit.one,
        .descent = Unit.zero,
        .leading = Unit.zero,
        .line_height = Unit.one,
    };
};

/// One positioned glyph in a shaped GUI text run (24 bytes).
pub const PositionedGlyph = struct {
    glyph_id: u16,
    flags: packed struct(u16) {
        is_color: bool = false,
        _pad: u15 = 0,
    } = .{},
    font_id: u32,
    x_offset: f32,
    y_offset: f32,
    x_advance: f32,
    utf8_offset: u32,
};

/// Result of shaping one inline text fragment into positioned glyphs.
/// TUI shapers leave `glyphs` empty and avoid heap allocations.
pub const ShapedRun = struct {
    glyphs: []const PositionedGlyph = &.{},
    metrics: LineMetrics = LineMetrics.cell,
    width: Unit = Unit.zero,
    font: FontDesc = .{},
    byte_start: usize = 0,
    byte_end: usize = 0,
};

/// Per-fragment vertical metrics and shaped-run link stored in a sparse
/// `BoxTree` side-table so `TextFragment` stays 32 bytes for TUI scenes.
pub const FragmentShape = struct {
    height: Unit = Unit.one,
    baseline: Unit = Unit.one,
    shaped_run: u32 = no_shaped_run,
};

/// Backend-provided text shaping and measurement vtable.
pub const TextEngine = struct {
    context: *anyopaque,
    font_metrics: *const fn (context: *anyopaque, font: FontDesc) LineMetrics,
    measure_span: *const fn (context: *anyopaque, font: FontDesc, utf8: []const u8) Unit,
    shape_fragment: *const fn (context: *anyopaque, allocator: Allocator, font: FontDesc, utf8: []const u8) Allocator.Error!ShapedRun,
    caret_offset_for_byte: *const fn (context: *anyopaque, font: FontDesc, utf8: []const u8, byte_index: usize) Unit,
    byte_index_for_x: *const fn (context: *anyopaque, font: FontDesc, utf8: []const u8, local_x: Unit) usize,
    /// True when the engine measures in whole terminal cells (1x1 line height).
    /// Enables `text_layout.zig`'s zero-allocation TUI fast paths.
    is_cell_based: bool = false,

    pub inline fn fontMetrics(self: TextEngine, font: FontDesc) LineMetrics {
        return self.font_metrics(self.context, font);
    }

    pub inline fn measureSpan(self: TextEngine, font: FontDesc, utf8: []const u8) Unit {
        return self.measure_span(self.context, font, utf8);
    }

    pub inline fn shapeFragment(self: TextEngine, allocator: Allocator, font: FontDesc, utf8: []const u8) Allocator.Error!ShapedRun {
        return self.shape_fragment(self.context, allocator, font, utf8);
    }

    pub inline fn caretOffsetForByte(self: TextEngine, font: FontDesc, utf8: []const u8, byte_index: usize) Unit {
        return self.caret_offset_for_byte(self.context, font, utf8, byte_index);
    }

    pub inline fn byteIndexForX(self: TextEngine, font: FontDesc, utf8: []const u8, local_x: Unit) usize {
        return self.byte_index_for_x(self.context, font, utf8, local_x);
    }
};
