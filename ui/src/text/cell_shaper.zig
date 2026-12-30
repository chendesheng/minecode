//! Monospace terminal cell `TextEngine` implementation.
//!
//! Wraps `Document.measure_width` and `text_width` UAX #29 cluster widths to
//! satisfy the shared `TextEngine` contract with zero per-run allocations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const style_mod = @import("../style/style.zig");
const text_width = @import("../text_width.zig");

const Unit = style_mod.LayoutUnit;

pub const MeasureWidthFn = *const fn (u21) u2;

pub fn defaultMeasureWidth(cp: u21) u2 {
    return text_width.codepoint(cp);
}

pub const CellShaper = struct {
    measure_width: MeasureWidthFn = defaultMeasureWidth,

    pub fn textEngine(self: *CellShaper) engine.TextEngine {
        return .{
            .context = self,
            .font_metrics = fontMetrics,
            .measure_span = measureSpan,
            .shape_fragment = shapeFragment,
            .caret_offset_for_byte = caretOffsetForByte,
            .byte_index_for_x = byteIndexForX,
            .is_cell_based = true,
        };
    }

    fn fromCtx(context: *anyopaque) *const CellShaper {
        return @ptrCast(@alignCast(context));
    }

    fn fontMetrics(_: *anyopaque, _: engine.FontDesc) engine.LineMetrics {
        return engine.LineMetrics.cell;
    }

    fn measureSpan(context: *anyopaque, _: engine.FontDesc, utf8: []const u8) Unit {
        const self = fromCtx(context);
        return Unit.fromUsize(measureCells(self.measure_width, utf8));
    }

    fn shapeFragment(context: *anyopaque, _: Allocator, font: engine.FontDesc, utf8: []const u8) Allocator.Error!engine.ShapedRun {
        return .{
            .glyphs = &.{},
            .metrics = engine.LineMetrics.cell,
            .width = measureSpan(context, font, utf8),
            .font = font,
            .byte_start = 0,
            .byte_end = utf8.len,
        };
    }

    fn caretOffsetForByte(context: *anyopaque, _: engine.FontDesc, utf8: []const u8, byte_index: usize) Unit {
        const self = fromCtx(context);
        const clamped = @min(byte_index, utf8.len);
        return Unit.fromUsize(measureCells(self.measure_width, utf8[0..clamped]));
    }

    fn byteIndexForX(context: *anyopaque, _: engine.FontDesc, utf8: []const u8, local_x: Unit) usize {
        const self = fromCtx(context);
        if (local_x.raw <= 0 or utf8.len == 0) return 0;
        if (self.measure_width == defaultMeasureWidth) {
            var iter = text_width.iterator(utf8);
            defer iter.deinit();
            var x = Unit.zero;
            var byte_offset: usize = 0;
            while (iter.next()) |cluster| {
                const w = Unit.fromUsize(cluster.columns);
                const mid = x.add(w.divInt(2));
                if (local_x.raw < mid.raw) return byte_offset;
                x = x.add(w);
                byte_offset += cluster.bytes.len;
            }
            return utf8.len;
        }
        var x = Unit.zero;
        var offset: usize = 0;
        while (offset < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[offset]) catch 1;
            const end = @min(offset + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[offset..end]) catch utf8[offset];
            const w = Unit.fromUsize(self.measure_width(cp));
            const mid = x.add(w.divInt(2));
            if (local_x.raw < mid.raw) return offset;
            x = x.add(w);
            offset = end;
        }
        return utf8.len;
    }

    pub fn measureCells(measure_width: MeasureWidthFn, utf8: []const u8) usize {
        if (utf8.len == 0) return 0;
        if (measure_width == defaultMeasureWidth) {
            return text_width.text(utf8);
        }
        var total: usize = 0;
        var offset: usize = 0;
        while (offset < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[offset]) catch 1;
            const end = @min(offset + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[offset..end]) catch utf8[offset];
            total += measure_width(cp);
            offset = end;
        }
        return total;
    }
};
