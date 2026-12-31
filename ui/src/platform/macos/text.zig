//! macOS CoreText `TextEngine` implementation bridged to `coretext_bridge.m`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../../dom/dom.zig");
const style_mod = @import("../../style/style.zig");
const text_engine = @import("../../text/engine.zig");
const types = @import("../types.zig");
const utf8_utf16 = @import("utf8_utf16.zig");

const Unit = style_mod.LayoutUnit;

pub const UiMacText = opaque {};

pub const UiMacLineMetrics = extern struct {
    ascent: f32,
    descent: f32,
    leading: f32,
    line_height: f32,
};

pub const UiMacShapedGlyph = extern struct {
    glyph_id: u16,
    is_color: u16,
    font_id: u32,
    x_offset: f32,
    y_offset: f32,
    x_advance: f32,
    utf16_offset: u32,
};

pub const UiMacRasterizedGlyph = extern struct {
    width: u32,
    height: u32,
    bearing_x: i32,
    bearing_y: i32,
    is_color: u8,
    pixels: ?[*]u8,
};

extern "c" fn ui_mac_text_create() ?*UiMacText;
extern "c" fn ui_mac_text_destroy(text: *UiMacText) void;
extern "c" fn ui_mac_text_resolve_font(
    text: *UiMacText,
    family_kind: u8,
    family_name: ?[*:0]const u8,
    size_pt: f32,
    weight: u16,
    italic: bool,
) u32;
extern "c" fn ui_mac_text_font_metrics(text: *UiMacText, font_id: u32) UiMacLineMetrics;
extern "c" fn ui_mac_text_measure(text: *UiMacText, font_id: u32, utf16: [*]const u16, len: usize) f32;
extern "c" fn ui_mac_text_shape(
    text: *UiMacText,
    font_id: u32,
    utf16: [*]const u16,
    len: usize,
    out_glyphs: ?[*]UiMacShapedGlyph,
    max_glyphs: u32,
    out_width: ?*f32,
) u32;
extern "c" fn ui_mac_text_caret_offset(
    text: *UiMacText,
    font_id: u32,
    utf16: [*]const u16,
    len: usize,
    utf16_idx: u32,
) f32;
extern "c" fn ui_mac_text_hit_test(
    text: *UiMacText,
    font_id: u32,
    utf16: [*]const u16,
    len: usize,
    local_x: f32,
) u32;
extern "c" fn ui_mac_text_rasterize_glyph(
    text: *UiMacText,
    font_id: u32,
    glyph_id: u16,
    scale: f32,
    out_glyph: *UiMacRasterizedGlyph,
) bool;
extern "c" fn ui_mac_free(ptr: ?*anyopaque) void;

const FontCacheKey = struct {
    family: u16,
    size_bits: u32,
    weight: u16,
    italic: bool,
};

const CachedFont = struct {
    font_id: u32,
    raw_metrics: UiMacLineMetrics,
};

pub const Text = struct {
    allocator: Allocator,
    handle: *UiMacText,
    doc: ?*const dom.Document = null,
    font_cache: std.AutoHashMapUnmanaged(FontCacheKey, CachedFont) = .empty,

    pub fn init(allocator: Allocator) !Text {
        const handle = ui_mac_text_create() orelse return error.CoreTextInitFailed;
        return .{
            .allocator = allocator,
            .handle = handle,
        };
    }

    pub fn deinit(self: *Text) void {
        self.font_cache.deinit(self.allocator);
        ui_mac_text_destroy(self.handle);
        self.* = undefined;
    }

    pub fn textEngine(self: *Text) text_engine.TextEngine {
        return .{
            .context = self,
            .font_metrics = fontMetricsCb,
            .measure_span = measureSpanCb,
            .shape_fragment = shapeFragmentCb,
            .caret_offset_for_byte = caretOffsetCb,
            .byte_index_for_x = byteIndexCb,
            .is_cell_based = false,
        };
    }

    pub const CellMetrics = struct { width: f32, height: f32 };

    pub fn monospaceCellMetrics(self: *Text, size_pt: f32) CellMetrics {
        return self.cellMetricsForFont(.{ .family = .monospace, .size_px = size_pt });
    }

    pub fn cellMetricsForFont(self: *Text, desc: text_engine.FontDesc) CellMetrics {
        const cached = self.resolveCached(desc);
        const m_u16 = [_]u16{'M'};
        const w = ui_mac_text_measure(self.handle, cached.font_id, &m_u16, 1);
        return .{
            .width = if (w > 1.0) w else desc.size_px * 0.6,
            .height = if (cached.raw_metrics.line_height > 1.0) cached.raw_metrics.line_height else @ceil(desc.size_px * 1.3),
        };
    }

    fn resolveCached(self: *Text, desc: text_engine.FontDesc) CachedFont {
        const key = FontCacheKey{
            .family = @intFromEnum(desc.family),
            .size_bits = @bitCast(desc.size_px),
            .weight = @intFromEnum(desc.weight),
            .italic = desc.italic,
        };
        if (self.font_cache.get(key)) |cached| return cached;
        var family_buf: [128]u8 = undefined;
        var family_z: ?[*:0]const u8 = null;
        const family_kind: u8 = switch (desc.family) {
            .system_ui => 0,
            .monospace => 1,
            _ => blk: {
                if (self.doc) |doc| {
                    if (doc.fontFamilyName(desc.family)) |name| {
                        if (name.len > 0 and name.len < family_buf.len) {
                            @memcpy(family_buf[0..name.len], name);
                            family_buf[name.len] = 0;
                            family_z = family_buf[0..name.len :0];
                            break :blk 2;
                        }
                    }
                }
                break :blk 1;
            },
        };
        const font_id = ui_mac_text_resolve_font(
            self.handle,
            family_kind,
            family_z,
            desc.size_px,
            @intFromEnum(desc.weight),
            desc.italic,
        );
        const raw_metrics = ui_mac_text_font_metrics(self.handle, font_id);
        const entry = CachedFont{ .font_id = font_id, .raw_metrics = raw_metrics };
        self.font_cache.put(self.allocator, key, entry) catch {};
        return entry;
    }

    fn computeLineMetrics(self: *Text, desc: text_engine.FontDesc) text_engine.LineMetrics {
        const cached = self.resolveCached(desc);
        const raw = cached.raw_metrics;
        const lh_px: f32 = switch (desc.line_height) {
            .normal => raw.line_height,
            .multiplier => |mult| @max(desc.size_px * mult, 1.0),
            .px => |p| @max(p, 1.0),
        };
        return .{
            .ascent = Unit.fromFloat(raw.ascent),
            .descent = Unit.fromFloat(raw.descent),
            .leading = Unit.fromFloat(@max(lh_px - raw.ascent - raw.descent, 0.0)),
            .line_height = Unit.fromFloat(lh_px),
        };
    }

    fn fromCtx(context: *anyopaque) *Text {
        return @ptrCast(@alignCast(context));
    }

    fn fontMetricsCb(context: *anyopaque, font: text_engine.FontDesc) text_engine.LineMetrics {
        return fromCtx(context).computeLineMetrics(font);
    }

    fn measureSpanCb(context: *anyopaque, font: text_engine.FontDesc, utf8: []const u8) Unit {
        if (utf8.len == 0) return Unit.zero;
        const self = fromCtx(context);
        const cached = self.resolveCached(font);

        var stack_buf: [256]u16 = undefined;
        if (utf8.len <= stack_buf.len and isAscii(utf8)) {
            for (utf8, 0..) |b, i| stack_buf[i] = b;
            const w = ui_mac_text_measure(self.handle, cached.font_id, &stack_buf, utf8.len);
            return Unit.fromFloat(w);
        }
        const utf16 = utf8_utf16.utf8ToUtf16(self.allocator, utf8) catch return Unit.fromUsize(utf8.len);
        defer self.allocator.free(utf16);
        const w = ui_mac_text_measure(self.handle, cached.font_id, utf16.ptr, utf16.len);
        return Unit.fromFloat(w);
    }

    pub fn shapeRun(self: *Text, allocator: Allocator, font: text_engine.FontDesc, utf8: []const u8) Allocator.Error!text_engine.ShapedRun {
        const metrics = self.computeLineMetrics(font);
        if (utf8.len == 0) {
            return .{ .glyphs = &.{}, .metrics = metrics, .width = Unit.zero, .font = font, .byte_start = 0, .byte_end = 0 };
        }
        const cached = self.resolveCached(font);
        const utf16 = try utf8_utf16.utf8ToUtf16(self.allocator, utf8);
        defer self.allocator.free(utf16);

        var width_px: f32 = 0;
        var stack_raw: [128]UiMacShapedGlyph = undefined;
        const count = ui_mac_text_shape(self.handle, cached.font_id, utf16.ptr, utf16.len, &stack_raw, stack_raw.len, &width_px);
        if (count == 0) {
            return .{ .glyphs = &.{}, .metrics = metrics, .width = Unit.fromFloat(width_px), .font = font, .byte_start = 0, .byte_end = utf8.len };
        }

        const raw_slice: []UiMacShapedGlyph = if (count <= stack_raw.len)
            stack_raw[0..count]
        else blk: {
            const heap = try self.allocator.alloc(UiMacShapedGlyph, count);
            _ = ui_mac_text_shape(self.handle, cached.font_id, utf16.ptr, utf16.len, heap.ptr, count, &width_px);
            break :blk heap;
        };
        defer if (count > stack_raw.len) self.allocator.free(raw_slice);

        const out = try allocator.alloc(text_engine.PositionedGlyph, count);
        for (raw_slice, 0..) |g, i| {
            out[i] = .{
                .glyph_id = g.glyph_id,
                .flags = .{ .is_color = g.is_color != 0 },
                .font_id = g.font_id,
                .x_offset = g.x_offset,
                .y_offset = g.y_offset,
                .x_advance = g.x_advance,
                .utf8_offset = @intCast(utf8_utf16.utf16OffsetToUtf8(utf8, g.utf16_offset)),
            };
        }
        return .{
            .glyphs = out,
            .metrics = metrics,
            .width = Unit.fromFloat(width_px),
            .font = font,
            .byte_start = 0,
            .byte_end = utf8.len,
        };
    }

    fn shapeFragmentCb(context: *anyopaque, allocator: Allocator, font: text_engine.FontDesc, utf8: []const u8) Allocator.Error!text_engine.ShapedRun {
        return fromCtx(context).shapeRun(allocator, font, utf8);
    }

    fn caretOffsetCb(context: *anyopaque, font: text_engine.FontDesc, utf8: []const u8, byte_index: usize) Unit {
        if (utf8.len == 0 or byte_index == 0) return Unit.zero;
        const self = fromCtx(context);
        const cached = self.resolveCached(font);
        const utf16 = utf8_utf16.utf8ToUtf16(self.allocator, utf8) catch return Unit.zero;
        defer self.allocator.free(utf16);
        const u16_idx: u32 = @intCast(utf8_utf16.utf8OffsetToUtf16(utf8, byte_index));
        const px = ui_mac_text_caret_offset(self.handle, cached.font_id, utf16.ptr, utf16.len, u16_idx);
        return Unit.fromFloat(px);
    }

    fn byteIndexCb(context: *anyopaque, font: text_engine.FontDesc, utf8: []const u8, local_x: Unit) usize {
        if (utf8.len == 0 or local_x.raw <= 0) return 0;
        const self = fromCtx(context);
        const cached = self.resolveCached(font);
        const utf16 = utf8_utf16.utf8ToUtf16(self.allocator, utf8) catch return 0;
        defer self.allocator.free(utf16);
        const u16_idx = ui_mac_text_hit_test(self.handle, cached.font_id, utf16.ptr, utf16.len, @floatCast(local_x.toFloat()));
        return utf8_utf16.utf16OffsetToUtf8(utf8, u16_idx);
    }

    pub fn rasterizeGlyph(self: *Text, allocator: Allocator, font_id: u32, glyph_id: u16, scale: f32) !types.RasterizedGlyph {
        var raw = std.mem.zeroes(UiMacRasterizedGlyph);
        if (!ui_mac_text_rasterize_glyph(self.handle, font_id, glyph_id, scale, &raw)) {
            return error.GlyphRasterizeFailed;
        }
        defer if (raw.pixels) |ptr| ui_mac_free(ptr);

        if (raw.width == 0 or raw.height == 0 or raw.pixels == null) {
            return .{
                .width = 0,
                .height = 0,
                .bearing_x = 0,
                .bearing_y = 0,
                .is_color = raw.is_color != 0,
                .pixels = try allocator.alloc(u8, 0),
            };
        }
        const bpp: usize = if (raw.is_color != 0) 4 else 1;
        const byte_len = @as(usize, raw.width) * @as(usize, raw.height) * bpp;
        const copy = try allocator.alloc(u8, byte_len);
        @memcpy(copy, raw.pixels.?[0..byte_len]);
        return .{
            .width = raw.width,
            .height = raw.height,
            .bearing_x = raw.bearing_x,
            .bearing_y = raw.bearing_y,
            .is_color = raw.is_color != 0,
            .pixels = copy,
        };
    }
};

fn isAscii(bytes: []const u8) bool {
    for (bytes) |b| if (b >= 0x80) return false;
    return true;
}
